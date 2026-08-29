defmodule OapiCodemode.Proxy do
  @moduledoc """
  The validating, credential-injecting request pipeline:
  match -> policy -> resolve -> validate -> credentials -> execute -> normalize.

  Policy comes before the store read, deliberately: matching and the
  read-only check both read the registry's cached index, so a request this
  tool is not allowed to make is refused without touching the spec store.

  Requests come from the sandbox as JSON-shaped maps (string keys). Errors
  return `%{phase: atom, message: String.t()}` — phase-tagged so tool-layer
  error messages can say what failed without leaking internals.

  Error messages crossing back to the sandbox are fixed strings wherever the
  underlying detail could embed a credential (transport failures, resolver
  reasons). The detail goes to `Logger` instead.

  A 401 from the upstream gets one reactive refresh: if the host's resolver
  implements `c:OapiCodemode.Credentials.unauthorized/4`, the identical
  request is re-sent once with whatever credential it hands back.
  """

  require Logger

  alias OapiCodemode.{ApiConfig, Credentials, Resolve}
  alias OapiCodemode.Ingest.Normalize
  alias OapiCodemode.Proxy.{Matcher, Query, Validator}
  alias OapiCodemode.Registry.Entry

  @response_header_whitelist ~w(content-type x-request-id retry-after)
  @response_header_prefixes ~w(x-ratelimit-)

  @type request_opts :: %{required(String.t()) => term()}
  @type ctx :: %{
          resolver: module(),
          context: map(),
          policy: :read_only | :all,
          req_options: keyword()
        }

  @spec request(%Entry{}, String.t(), request_opts(), ctx()) ::
          {:ok, %{status: integer(), headers: %{String.t() => String.t()}, body: term()}}
          | {:error, %{phase: atom(), message: String.t()}}
  def request(%Entry{} = entry, api_name, opts, ctx) do
    method = opts |> Map.get("method", "GET") |> to_string()
    path = Map.get(opts, "path", "")
    query = Map.get(opts, "query") || %{}
    body = Map.get(opts, "body")

    meta = %{api: api_name, operation: nil, method: String.downcase(method)}
    start = System.monotonic_time()
    :telemetry.execute([:oapi_codemode, :request, :start], %{}, meta)

    # M2: the matched operation is threaded out of the pipeline separately so
    # the *error* event can name it too — a failing operation is exactly the
    # one an operator needs to see on a dashboard. The index entry names it,
    # so every phase from the match onwards is covered, the store read
    # included.
    case match_index(entry, method, path) do
      {:error, err} ->
        emit_error(start, meta, err)
        {:error, err}

      {:ok, summary, path_params} ->
        meta = %{meta | operation: summary.id}

        case after_match(entry, api_name, summary, path_params, query, body, opts, ctx, meta) do
          {:ok, resp, retried?} ->
            emit(
              start,
              [:oapi_codemode, :request, :stop],
              meta |> Map.put(:status, resp.status) |> Map.put(:retried, retried?)
            )

            {:ok, resp}

          {:error, err} ->
            emit_error(start, meta, err)
            {:error, err}
        end
    end
  end

  # I2: the two policy checks come first, before the operation is read. Both
  # only need the index entry — the method is on it, and the passthrough
  # allowlist is config — so a request this tool is not allowed to make costs
  # zero store reads. Everything after the resolve is unchanged, and so is the
  # order of the checks among themselves: a header policy error still beats a
  # validation error.
  defp after_match(entry, api_name, summary, path_params, query, body, opts, ctx, meta) do
    with :ok <- policy(ctx.policy, summary.method),
         {:ok, extra_headers} <- passthrough_headers(entry.config, opts),
         {:ok, op} <- resolve(entry, summary),
         :ok <- validate(entry.config, op, query, body, path_params),
         {:ok, auth, cred} <- credentials(entry, api_name, op, ctx),
         :ok <- reserved_query(query, auth),
         :ok <- reserved_auth_headers(extra_headers, auth) do
      call = %{
        config: entry.config,
        op: op,
        path_params: path_params,
        query: query,
        body: body,
        opts: opts,
        extra_headers: extra_headers,
        # api_name + scheme + request_info, kept for a reactive refresh on 401.
        cred: cred,
        meta: meta
      }

      execute(call, auth, ctx)
    end
  end

  # ele: allowlisted per-call header passthrough (idempotency keys). Names
  # match case-insensitively and forward downcased. Anything not allowlisted
  # is an explicit policy error, never a silent drop — a dropped header is
  # an invisible failure (the model believes its idempotency key arrived).
  # Headers the library or the credential layer owns are reserved even when
  # a host allowlists them (C2 sibling).
  @reserved_headers ~w(authorization proxy-authorization cookie content-type
                       content-length host transfer-encoding connection)

  @doc false
  def reserved_header?(name), do: name in @reserved_headers

  defp passthrough_headers(config, opts) do
    case Map.get(opts, "headers") do
      nil ->
        {:ok, []}

      headers when is_map(headers) ->
        # Configuring auto_idempotency_header IS the opt-in for that name —
        # explicit supply must not additionally require passthrough_headers.
        take_allowed(
          headers,
          config.passthrough_headers ++ List.wrap(config.auto_idempotency_header)
        )

      _other ->
        {:error, %{phase: :policy, message: "headers must be an object of string values"}}
    end
  end

  defp take_allowed(headers, allowlist) do
    allowed = Enum.map(allowlist, &String.downcase/1)

    headers
    |> Enum.reduce_while({:ok, []}, fn {name, value}, {:ok, acc} ->
      lower = name |> to_string() |> String.downcase()

      cond do
        lower in @reserved_headers ->
          {:halt, policy_error("header #{inspect(lower)} is reserved and cannot be set")}

        lower not in allowed ->
          {:halt, policy_error(not_allowed_message(lower, allowed))}

        not is_binary(value) ->
          {:halt, policy_error("header #{inspect(lower)} value must be a string")}

        List.keymember?(acc, lower, 0) ->
          {:halt, policy_error("duplicate header #{inspect(lower)} (names are case-insensitive)")}

        true ->
          {:cont, {:ok, [{lower, value} | acc]}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp policy_error(message), do: {:error, %{phase: :policy, message: message}}

  defp not_allowed_message(name, []),
    do: "header #{inspect(name)} cannot be sent: this API allows no header passthrough"

  defp not_allowed_message(name, allowed),
    do:
      "header #{inspect(name)} is not in this API's passthrough allowlist " <>
        "(allowed: #{Enum.join(allowed, ", ")})"

  # C2 sibling for headers: a scheme-specific auth header (e.g. an apiKey
  # header) is reserved even if the host allowlisted its name.
  defp reserved_auth_headers([], _auth), do: :ok

  defp reserved_auth_headers(extra, auth) do
    auth_names = Enum.map(auth.headers, fn {name, _} -> String.downcase(name) end)

    case Enum.find(extra, fn {name, _} -> name in auth_names end) do
      nil ->
        :ok

      {name, _} ->
        {:error,
         %{phase: :policy, message: "header #{inspect(name)} is reserved for authentication"}}
    end
  end

  defp emit_error(start, meta, err),
    do: emit(start, [:oapi_codemode, :request, :error], Map.put(meta, :error, err.phase))

  defp emit(start, event, meta),
    do: :telemetry.execute(event, %{duration: System.monotonic_time() - start}, meta)

  # Matching reads the registry's cached index — id, method and segments are
  # all it needs — and only the operation it picked is read from the store,
  # with its `$ref`s resolved to what a request needs (parameters and body;
  # responses are `describe`'s business). One operation's schemas, not a
  # dereferenced document.
  defp match_index(entry, method, path) do
    case Matcher.match(entry.cache.summaries, method, path) do
      {:ok, summary, params} ->
        {:ok, summary, params}

      {:error, {:no_match, suggestions}} ->
        {:error,
         %{
           phase: :match,
           message:
             "no operation matches #{String.upcase(method)} #{path}. Nearest: " <>
               Enum.join(suggestions, ", ")
         }}
    end
  end

  # The index said this operation exists, so a store that cannot produce it
  # is our storage failing, not the model's request — a fixed message, with
  # the reason logged rather than returned (`Resolve` errors are the store's
  # own and may name internals).
  #
  # I4: what comes back is `Resolve`'s plain atom-keyed map, not an
  # `%Operation{}`. The two are different things — a stored operation holds
  # `$ref`s, a resolved one holds markers and, under `for: :request`, no
  # `responses` key at all — and struct!-ing the map would have defaulted
  # `:responses` to nil, which reads as "the document declared none" rather
  # than "we did not look". Everything downstream of here takes a map.
  defp resolve(entry, summary) do
    opts = [for: :request, max_bytes: entry.config.max_resolve_bytes]

    case Resolve.operation(entry.store, entry.ref, summary.id, opts) do
      {:ok, %{path: path} = resolved} when path == summary.path ->
        {:ok, resolved}

      # M7: the index and the operation row are two projections of one
      # document, and the matcher bound path params against the index's
      # template. A store that disagrees about the path would have us
      # substitute those bindings into a *different* template and send the
      # request somewhere the model never named. Refuse; the alternative is a
      # misdirected call with a credential attached.
      {:ok, resolved} ->
        Logger.error(
          "oapi_codemode: spec store is inconsistent for #{summary.id}: the index says " <>
            "#{summary.path}, the stored operation says #{inspect(resolved.path)}"
        )

        {:error,
         %{
           phase: :resolve,
           message: "operation #{summary.id} is inconsistent in the spec store"
         }}

      {:error, reason} ->
        Logger.error("oapi_codemode: resolving #{summary.id} failed: #{inspect(reason)}")

        {:error,
         %{phase: :resolve, message: "operation #{summary.id} could not be read from the spec"}}
    end
  end

  defp policy(:all, _method), do: :ok
  defp policy(:read_only, "get"), do: :ok
  defp policy(:read_only, "head"), do: :ok

  defp policy(:read_only, method),
    do:
      {:error,
       %{
         phase: :policy,
         message:
           "#{String.upcase(method)} requests are not allowed by this read-only tool. " <>
             "Use the mutations variant of the execute tool."
       }}

  defp validate(%ApiConfig{validate: :off}, _op, _query, _body, _path_params), do: :ok

  defp validate(%ApiConfig{validate: mode}, op, query, body, path_params) do
    case Validator.validate(op, %{query: query, body: body, path_params: path_params}) do
      :ok ->
        :ok

      {:error, message} when mode == :warn ->
        Logger.warning("oapi_codemode validation (warn mode): #{message}")
        :ok

      {:error, message} ->
        {:error, %{phase: :validate, message: message}}
    end
  end

  defp credentials(entry, api_name, op, ctx) do
    scheme = selected_scheme(entry, op)

    request = %{
      method: op.method,
      base_url: entry.config.base_url,
      host: URI.parse(entry.config.base_url).host,
      path: op.path
    }

    with {:ok, credential} <- ctx.resolver.resolve(api_name, scheme, request, ctx.context),
         {:ok, auth} <- Credentials.attach(scheme, credential) do
      # `supplied?` is a boolean, never the credential: a 401 only means
      # "stale credential" if one was actually attached.
      {:ok, auth,
       %{
         api_name: api_name,
         scheme: scheme,
         request: request,
         supplied?: credential != :none
       }}
    else
      {:error, message} when is_binary(message) ->
        {:error, %{phase: :credentials, message: message}}

      # C1(b): a host resolver's failure reason is free-form and routinely
      # embeds the token it failed on ({:expired, "tok-..."}). Log it, return
      # a fixed string.
      {:error, reason} ->
        Logger.error(
          "oapi_codemode credential resolution failed for #{inspect(api_name)}: #{inspect(reason)}"
        )

        {:error, %{phase: :credentials, message: "credential resolution failed"}}
    end
  end

  # C2: auth query params are injected after the LLM's. A colliding key from
  # the sandbox would either overwrite the credential or (with a permissive
  # upstream) echo it back in an error. Reject before the request is built.
  defp reserved_query(query, auth) do
    case Enum.find(Map.keys(auth.query), &Map.has_key?(query, &1)) do
      nil ->
        :ok

      name ->
        {:error,
         %{phase: :policy, message: "query parameter #{name} is reserved for authentication"}}
    end
  end

  defp selected_scheme(entry, op) do
    case entry.config.security_scheme do
      scheme when is_map(scheme) ->
        scheme

      name_or_nil ->
        schemes = entry.cache.security_schemes

        name =
          name_or_nil ||
            case op.security do
              [req | _] when is_map(req) and map_size(req) > 0 -> req |> Map.keys() |> hd()
              _ -> nil
            end

        if name, do: schemes[name], else: nil
    end
  end

  defp execute(call, auth, ctx) do
    with {:ok, query_string} <- build_query_string(call.op, call.query, auth),
         {:ok, req_body, content_type} <- encode_body(call.body, call.opts) do
      # Everything the wire request is made of EXCEPT the credential — a
      # refresh re-sends this plan byte-for-byte with new auth headers/query
      # (same body, same passthrough headers, so the auto idempotency key the
      # tool layer generated for attempt 1 is reused unchanged).
      plan = %{
        method: http_method(call.op.method),
        url: build_url(call.config.base_url, call.op, call.path_params),
        body: req_body,
        content_type: content_type,
        extra_headers: call.extra_headers,
        req_options: merge_req_options(call.config.req_options, ctx.req_options)
      }

      case send_attempt(plan, auth, query_string) do
        {:ok, %{status: 401} = resp} ->
          unauthorized(resp, call, plan, ctx)

        {:ok, resp} ->
          {:ok, normalize(resp, call.config), false}

        {:error, err} ->
          transport_error(err)
      end
    end
  end

  defp send_attempt(plan, auth, query_string) do
    full_url = if query_string == "", do: plan.url, else: plan.url <> "?" <> query_string

    headers =
      auth.headers ++
        if(plan.content_type, do: [{"content-type", plan.content_type}], else: []) ++
        plan.extra_headers

    req =
      Req.new(
        [
          method: plan.method,
          url: full_url,
          headers: headers,
          body: plan.body,
          retry: false,
          max_retries: 0,
          # I5: a 3xx comes back as data. Following it would re-send the
          # Authorization header to a host the *upstream* chose. A host
          # that wants redirects can pass `redirect: true` in req_options,
          # which is appended after this default and wins.
          redirect: false
        ] ++ plan.req_options
      )

    Req.request(req)
  end

  defp normalize(resp, config) do
    %{
      status: resp.status,
      headers: whitelist_headers(resp.headers, config),
      body: cap_body(resp.body, config.max_response_bytes)
    }
  end

  # C1(a): Mint's invalid-header errors quote the offending header VALUE —
  # i.e. the credential — in their message. Nothing but the exception's
  # module name may cross back.
  defp transport_error(err) do
    Logger.error("oapi_codemode upstream request failed: #{inspect(err)}")
    {:error, %{phase: :transport, message: "upstream request failed (#{error_name(err)})"}}
  end

  # Reactive credential refresh. Only 401 (403 is an authorization decision, not
  # a stale credential — retrying it just burns a second call), only once, and
  # only if the host implements the optional callback. Any misbehaviour of that
  # callback degrades to the ORIGINAL 401: an upstream answer the model can
  # reason about beats a synthesized transport error.
  defp unauthorized(resp, call, plan, ctx) do
    case refresh(call.cred, ctx) do
      # :none — no callback; :pass — the host declined; :failed — the callback
      # misbehaved (already logged).
      keep when keep in [:none, :pass, :failed] ->
        {:ok, normalize(resp, call.config), false}

      {:retry, credential} ->
        retry_once(resp, call, plan, credential)

      {:error, message} when is_binary(message) ->
        {:error, %{phase: :credentials, message: message}}

      # Same contract as resolve/4's C1(b): a free-form reason routinely
      # embeds the token it failed on. Log it, return a fixed string.
      {:error, reason} ->
        Logger.error(
          "oapi_codemode credential refresh failed for #{inspect(call.cred.api_name)}: " <>
            inspect(reason)
        )

        {:error, %{phase: :credentials, message: "credential refresh failed"}}
    end
  end

  defp retry_once(resp, call, plan, credential) do
    with {:ok, auth} <- Credentials.attach(call.cred.scheme, credential),
         {:ok, query_string} <- build_query_string(call.op, call.query, auth) do
      # The scheme decides which header/query names auth occupies, and the
      # scheme hasn't changed — the reserved-name checks from attempt 1 still
      # hold, so nothing but the values differs.
      :telemetry.execute(
        [:oapi_codemode, :request, :retry],
        %{},
        Map.put(call.meta, :status, 401)
      )

      case send_attempt(plan, auth, query_string) do
        {:ok, resp2} -> {:ok, normalize(resp2, call.config), true}
        {:error, err} -> transport_error(err)
      end
    else
      # attach/2 messages never echo the credential; a query-encode failure
      # here can only come from the scheme's own param name.
      {:error, reason} ->
        Logger.error(
          "oapi_codemode refreshed credential could not be attached for " <>
            "#{inspect(call.cred.api_name)}: #{inspect(reason)}"
        )

        {:ok, normalize(resp, call.config), false}
    end
  end

  # No credential was attached, so a 401 says nothing about credential
  # freshness — it's the upstream refusing an anonymous request. Refreshing
  # here would turn a call the resolver deliberately left unauthenticated into
  # an authenticated one.
  defp refresh(%{supplied?: false}, _ctx), do: :none

  defp refresh(cred, ctx) do
    resolver = ctx.resolver

    if Code.ensure_loaded?(resolver) and function_exported?(resolver, :unauthorized, 4) do
      call_refresh(resolver, cred, ctx)
    else
      :none
    end
  end

  defp call_refresh(resolver, cred, ctx) do
    case resolver.unauthorized(cred.api_name, cred.scheme, cred.request, ctx.context) do
      {:retry, credential} ->
        {:retry, credential}

      :pass ->
        :pass

      {:error, reason} ->
        {:error, reason}

      # Never inspect the value: an unexpected return from a credential
      # callback is exactly the shape most likely to be holding a raw secret.
      _other ->
        Logger.error(
          "oapi_codemode credential refresh for #{inspect(cred.api_name)} gave an " <>
            "unexpected return; passing the 401 through"
        )

        :failed
    end
  rescue
    # Only the exception's module name — its message may quote a credential.
    e ->
      Logger.error(
        "oapi_codemode credential refresh for #{inspect(cred.api_name)} raised " <>
          "#{inspect(e.__struct__)}; passing the 401 through"
      )

      :failed
  catch
    kind, _reason ->
      Logger.error(
        "oapi_codemode credential refresh for #{inspect(cred.api_name)} ended with " <>
          "#{kind}; passing the 401 through"
      )

      :failed
  end

  # I1: Req entry-merges `:headers` across a single options list (it's split
  # out and folded with Req.Fields.merge/2 per occurrence), but `:params`
  # goes through the generic options bucket, which is built with
  # `Map.new/1` — a keyword list with two `:params` entries collapses to
  # whichever one is LAST, wholesale. Concatenating config.req_options ++
  # ctx.req_options and handing the result straight to Req therefore let a
  # call-time `:params` silently erase a registration-time one. Merge
  # `:params` entry-wise ourselves (call-time wins on key collision) before
  # Req ever sees the combined list; every other key keeps the existing
  # override-by-concatenation-order semantics (call-time wins on conflict).
  defp merge_req_options(config_opts, call_opts) do
    case {Keyword.get(config_opts, :params), Keyword.get(call_opts, :params)} do
      {nil, _} ->
        config_opts ++ call_opts

      {_, nil} ->
        config_opts ++ call_opts

      {config_params, call_params} ->
        merged_params = Keyword.merge(config_params, call_params)

        Keyword.delete(config_opts, :params) ++
          Keyword.delete(call_opts, :params) ++ [params: merged_params]
    end
  end

  defp error_name(%mod{}), do: inspect(mod)
  defp error_name(_), do: "unknown"

  # I3: query params that can't be serialized (e.g. a nested map/list without
  # a style that knows how to flatten it) surface as a :validate-phase error
  # — this is a request-shape problem the caller can fix, not a transport
  # failure.
  defp build_query_string(op, query, auth) do
    pairs =
      op.parameters
      |> Enum.filter(&(&1["in"] == "query"))
      |> Enum.flat_map(fn p ->
        case Map.fetch(query, p["name"]) do
          {:ok, v} -> [{p["name"], v, p}]
          :error -> []
        end
      end)
      |> Kernel.++(extra_query(query, op))
      |> Kernel.++(Enum.map(auth.query, fn {k, v} -> {k, v, %{}} end))

    case Query.encode(pairs) do
      {:ok, qs} -> {:ok, qs}
      {:error, message} -> {:error, %{phase: :validate, message: message}}
    end
  end

  # M4: derived from the ingest side's method list so the two can't drift —
  # a method Normalize starts extracting but the proxy can't send would be a
  # FunctionClauseError at request time.
  @http_methods Map.new(Normalize.methods(), &{&1, String.to_atom(&1)})

  defp http_method(method), do: Map.fetch!(@http_methods, method)

  defp build_url(base_url, op, path_params) do
    path =
      Enum.map_join(op.segments, "/", fn
        # M9: RFC 3986 path-segment percent-encoding, not www-form encoding
        # — a space must become "%20" (not "+", which is meaningless in a
        # path) and any literal "/" in the value must become "%2F" so it
        # can't smuggle an extra path segment (traversal) into the URL.
        {:param, name} ->
          path_params |> Map.fetch!(name) |> to_string() |> URI.encode(&URI.char_unreserved?/1)

        seg ->
          seg
      end)

    String.trim_trailing(base_url, "/") <> "/" <> path
  end

  # Query keys the spec doesn't declare still pass through (validate mode
  # already had its say); serialize them form/explode-default.
  defp extra_query(query, op) do
    declared = op.parameters |> Enum.filter(&(&1["in"] == "query")) |> MapSet.new(& &1["name"])

    query
    |> Enum.reject(fn {k, _} -> MapSet.member?(declared, k) end)
    |> Enum.map(fn {k, v} -> {k, v, %{}} end)
  end

  defp encode_body(nil, _opts), do: {:ok, nil, nil}

  defp encode_body(body, %{"rawBody" => true} = opts) when is_binary(body),
    do: {:ok, body, opts["contentType"] || "application/octet-stream"}

  # I2: Req hands a raw body straight to the adapter as iodata. A map here
  # raises ArgumentError deep inside Mint; it's a request-shape mistake the
  # caller can fix, so name it.
  defp encode_body(_body, %{"rawBody" => true}),
    do: {:error, %{phase: :validate, message: "rawBody requires a string body"}}

  defp encode_body(body, opts),
    do: {:ok, Jason.encode!(body), opts["contentType"] || "application/json"}

  # I4: a map, matching the `Record<string, string>` the execute tool
  # declares. Repeated headers (set-cookie-ish) join with ", " per RFC 9110.
  defp whitelist_headers(headers, config) do
    extra = Enum.map(config.response_headers, &String.downcase/1)

    headers
    |> Enum.flat_map(fn {k, vs} -> Enum.map(List.wrap(vs), &{String.downcase(k), &1}) end)
    |> Enum.filter(fn {k, _} ->
      k in @response_header_whitelist or k in extra or
        Enum.any?(@response_header_prefixes, &String.starts_with?(k, &1))
    end)
    |> Enum.reduce(%{}, fn {k, v}, acc -> Map.update(acc, k, v, &(&1 <> ", " <> v)) end)
  end

  # I3: the cap is a BYTE cap (String.slice/3 counts graphemes, which let
  # ~2-4x the budget through for non-ASCII text), and a body that isn't
  # valid UTF-8 never flows onward as raw bytes — Jason.encode! would crash
  # on it once the tool layer wraps the result.
  defp cap_body(body, max_bytes) when is_binary(body) do
    cond do
      not String.valid?(body) ->
        binary_envelope(body, max_bytes)

      byte_size(body) > max_bytes ->
        truncate_bytes(body, max_bytes) <> truncation_marker(max_bytes)

      true ->
        body
    end
  end

  # Req already decoded JSON. If it's over budget, say so structurally —
  # replacing a map with a chopped, unparseable JSON string silently changes
  # the response's type out from under the sandbox.
  defp cap_body(body, max_bytes) do
    encoded = Jason.encode!(body)

    if byte_size(encoded) > max_bytes do
      %{
        "truncated" => true,
        "bytes" => byte_size(encoded),
        "preview" => truncate_bytes(encoded, max_bytes)
      }
    else
      body
    end
  end

  defp binary_envelope(body, max_bytes) do
    truncated? = byte_size(body) > max_bytes
    bytes = if truncated?, do: binary_part(body, 0, max_bytes), else: body

    %{
      "encoding" => "base64",
      "data" => Base.encode64(bytes),
      "note" => "response was not valid UTF-8",
      "truncated" => truncated?,
      "bytes" => byte_size(body)
    }
  end

  defp truncation_marker(max_bytes), do: "\n[truncated: response exceeded #{max_bytes} bytes]"

  # Cut at the byte budget, then walk back (at most 3 bytes) off any
  # half-written codepoint so the result is still a valid string.
  defp truncate_bytes(bin, max_bytes) do
    bin |> binary_part(0, max_bytes) |> trim_to_valid()
  end

  defp trim_to_valid(bin) do
    cond do
      String.valid?(bin) -> bin
      byte_size(bin) == 0 -> ""
      true -> bin |> binary_part(0, byte_size(bin) - 1) |> trim_to_valid()
    end
  end
end
