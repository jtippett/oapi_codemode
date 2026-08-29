defmodule OapiCodemode.Tools do
  @moduledoc """
  Emits the two codemode tools as data plus handlers. Transport-agnostic:
  hosts wrap these into their own tool layers (gentility's CloudLoop.Tool,
  ele's UserMCP.Tool, or a gen_mcp server).

  `definitions/1` opts:
    * `:registry` (required) — the Registry server
    * `:executor` (required) — module implementing OapiCodemode.Executor
    * `:resolver` (required) — module implementing OapiCodemode.Credentials
    * `:policy` — :read_only (default) or :all
    * `:max_result_tokens` — default 6000
    * `:max_calls` — max host calls per run, default 100; `:infinity`
      disables. In an execute run that is intercepted `request()` calls; in
      a search run, `specs.<api>.describe()` — one charge per id, so an
      array of five ids costs five. Calls beyond the limit return an
      error payload to the sandbox; only the first refusal is logged, so
      the call log stays bounded even under an executor whose timeout is
      compute-only (ele P1; see `Executor.SafeJS`)
    * `:timeout` — sandbox timeout ms, default 30_000
    * `:executor_opts` — extra keyword opts forwarded verbatim to the
      executor's `run/3`. For `Executor.SafeJS`:
      `[memory_limit: 128 * 1024 * 1024, wall_clock_ms: 60_000]` — the
      hard memory cap and the wall-clock ceiling its compute-only
      `:timeout` does not provide. For `Executor.ZapCode`:
      `[limits: %{max_memory: 256_000_000}]` — spec globals cost well over
      their JSON size in the value-typed VM, so search over multi-MB specs
      needs more than zapcode's 64MB default. `:timeout` above is merged in
      unless already present here.
    * `:search_tool_name` — default "search_apis". Set a distinct name when a
      host emits per-API-instance tools.
    * `:execute_tool_name` — default "execute_api_code". A host that wants a
      separate mutating tool alongside the read-only one calls `definitions/1`
      twice: once with the defaults (search + read-only execute), once with
      `policy: :all`, a distinct `:execute_tool_name` (e.g.
      `"execute_api_mutations"`), and `include_search: false` (search only
      needs to be offered once).
    * `:include_search` — default true. Set false to omit `search_apis` from
      the returned list (for the second call in the two-tool-variant pattern
      above).

  I2: `execute_api_code`/`execute_api_mutations` are two separate tools with
  two separate names precisely so a host's tool-approval layer (e.g. ele's
  auto-approve-reads-but-confirm-writes policy) can gate on the *name* alone
  without inspecting arguments.

  Handler contract: `handler.(args, host_ctx) -> {:ok, json_string} | {:error, message}`.
  `host_ctx` may carry `:context` (opaque identity for the credential
  resolver, never exposed to the sandbox), `:api_allowlist` (a list of
  registered API names this call may see and address — design §5 step 3,
  gentility's `net_allowed_urls` pattern; absent means all, `[]` means
  none; enforced at the request-dispatch boundary, with the sandbox
  globals filtered to match — but note the tool *descriptions* are built at
  `definitions/1` time and are not allowlist-aware, so a host scoping per
  call should emit per-scope definitions if the description must not name
  the full set), `:req_options` (extra Req
  options, e.g. Req.Test plugs), and `:annotate_call` (a
  `payload -> map()` function run host-side on each intercepted call's
  response payload; its result is merged into that call's log entry, base
  keys winning). The annotator exists because the call log deliberately
  carries no response body: it is how a host records a *host-observed*
  classification of a response — e.g. "this 403 was a step-up refusal, not
  an ordinary denial" — somewhere sandbox code cannot forge or suppress.
  Per-API model-visible values belong in `ApiConfig.sandbox_globals`
  instead.

  M6: the descriptions are a snapshot of registry state at the moment
  `definitions/1` is called. A host that registers or re-registers an API
  afterwards must call `definitions/1` again and re-emit the tools —
  otherwise the model is told about an API surface that is no longer the one
  it will reach (the handlers themselves re-read the registry per call, so
  they stay correct; only the descriptions go stale).
  """

  require Logger

  alias OapiCodemode.{Proxy, Registry, Resolve}
  alias OapiCodemode.Proxy.Matcher
  alias OapiCodemode.Tools.{Descriptions, Result}

  # Design §2, the `describe` budgets. Per invocation, a cap on how many ids
  # one round trip may name: batching is the point, but a batch of hundreds
  # is a model asking for the whole document back a slower way. Per run, a
  # ceiling on resolved bytes, which is what actually protects the context
  # window — `:max_calls` bounds the number of reads, not their size.
  @describe_max_ids 10
  @describe_max_bytes 512 * 1024

  # One spelling of the spent-budget refusal: the tool description quotes it
  # verbatim, so it is said once here.
  @budget_spent "describe budget exhausted"

  @code_schema %{
    "type" => "object",
    "properties" => %{
      "code" => %{"type" => "string", "description" => "JavaScript async arrow function"}
    },
    "required" => ["code"]
  }

  @doc """
  The budgets a search run's `specs.<api>.describe()` is held to: the most
  ids one call may name, and the resolved bytes one run may spend in total.

  Public so `OapiCodemode.Tools.Descriptions` can state the numbers the
  callback actually enforces instead of a second copy of them.
  """
  @spec describe_limits() :: %{max_ids: pos_integer(), max_bytes: pos_integer()}
  def describe_limits, do: %{max_ids: @describe_max_ids, max_bytes: @describe_max_bytes}

  @doc """
  Build the `search_apis` and `execute_api_code` tool definitions.

  See the moduledoc for the accepted `opts` and the handler contract.
  """
  @spec definitions(keyword()) :: [
          %{
            name: String.t(),
            description: String.t(),
            input_schema: map(),
            handler: (map(), map() -> {:ok, String.t()} | {:error, String.t()})
          }
        ]
  def definitions(opts) do
    entries = Registry.list(Keyword.fetch!(opts, :registry))
    policy = Keyword.get(opts, :policy, :read_only)
    search_tool_name = Keyword.get(opts, :search_tool_name, "search_apis")
    execute_tool_name = Keyword.get(opts, :execute_tool_name, "execute_api_code")
    include_search = Keyword.get(opts, :include_search, true)

    # M1: a collision would either register two tools under one name (the
    # host's tool layer overwrites one silently) or, in the two-tool-variant
    # pattern, point the execute description at a tool that's actually
    # itself — either way the model is misled about what to call. This is a
    # config mistake, not a runtime condition, so raise.
    if search_tool_name == execute_tool_name do
      raise ArgumentError,
            "search_tool_name and execute_tool_name must differ " <>
              "(both were #{inspect(search_tool_name)})"
    end

    max_calls = max_calls(opts)

    unless max_calls == :infinity or (is_integer(max_calls) and max_calls > 0) do
      raise ArgumentError,
            ":max_calls must be a positive integer or :infinity, got: #{inspect(max_calls)}"
    end

    search_tools =
      if include_search do
        [
          %{
            name: search_tool_name,
            description: Descriptions.search(entries),
            input_schema: @code_schema,
            handler: fn args, host_ctx -> search(args, host_ctx, opts) end
          }
        ]
      else
        []
      end

    # I2: the execute description names the search tool it expects the model
    # to have used first — a nonexistent one must never be named. If this
    # call emits the search tool, it's always named. If it doesn't, only
    # name it when the host explicitly says (via :search_tool_name) that one
    # exists elsewhere; otherwise the description drops the reference.
    description_search_name =
      cond do
        include_search -> search_tool_name
        Keyword.has_key?(opts, :search_tool_name) -> search_tool_name
        true -> nil
      end

    execute_tool = %{
      name: execute_tool_name,
      description: Descriptions.execute(entries, policy, description_search_name),
      input_schema: @code_schema,
      handler: fn args, host_ctx -> execute(args, host_ctx, opts) end
    }

    search_tools ++ [execute_tool]
  end

  defp search(%{"code" => code}, host_ctx, opts) when is_binary(code) do
    registry = Keyword.fetch!(opts, :registry)
    metas = registry |> Registry.sandbox_meta() |> allowed(host_ctx)
    names = Enum.map(metas, fn {name, _} -> name end)

    # Design §2: a search run is metered like an execute run — `describe`
    # charges the same ledger, so `:max_calls` bounds store reads here too.
    with_ledger(fn ledger ->
      env = %{
        globals: %{"__oapi_specs_json" => specs_json(metas)},
        callbacks: %{describe: describe_callback(registry, names, opts, ledger)}
      }

      case run_sandbox(opts, wrap_with_specs(code, names), env) do
        {:ok, %{value: value}} -> Result.encode(value, max_tokens(opts))
        {:error, reason} -> {:error, elem(normalize_error(reason), 0)}
      end
    end)
  end

  # M5: a model that emits the tool call with no arguments (or a typo'd key)
  # gets a message it can act on rather than a FunctionClauseError crossing
  # into the host's tool loop.
  defp search(_args, _host_ctx, _opts), do: {:error, "missing required argument: code"}

  # I3: the indexes reach the sandbox as one pre-encoded JSON string (cached
  # per registration) parsed guest-side — measured 3x cheaper than term
  # conversion for a large spec. Assembled by splicing the cached per-API
  # JSON; nothing is re-encoded here.
  defp specs_json(metas) do
    IO.iodata_to_binary([
      "{",
      Enum.map_intersperse(metas, ",", fn {name, meta} ->
        [Jason.encode!(name), ":", meta.index_json]
      end),
      "}"
    ])
  end

  # The model's arrow arrives untouched inside the wrapper; `await` passes
  # sync-arrow return values through unchanged. `specs` is a lexical const
  # the nested arrow closes over — no globalThis, which zapcode forbids in
  # its sandbox.
  #
  # Design §2's shape: `specs.<api>` is `{operations, describe}` — data and
  # the one host round trip that can enrich it, side by side. The parsed
  # index is spliced into a fresh object literal rather than having `describe`
  # assigned onto the array it parsed to, because a parsed value is not
  # necessarily writable (zapcode's VM refuses the assignment outright), and
  # `{operations: [...], describe: fn}` reads better in model-written JS than
  # a function hanging off an array anyway. Each entry closes over its own
  # JSON-encoded name — the same protection against an exotic API name as the
  # executors' `apis` literal.
  defp wrap_with_specs(code, names) do
    """
    async () => {
      const __oapi_index = JSON.parse(__oapi_specs_json);
      const specs = #{specs_literal(names)};
      return await (#{code})();
    }
    """
  end

  defp specs_literal([]), do: "{}"
  defp specs_literal(names), do: "{ " <> Enum.map_join(names, ", ", &spec_entry/1) <> " }"

  defp spec_entry(name) do
    key = Jason.encode!(name)

    "#{key}: { operations: __oapi_index[#{key}], " <>
      "describe: (ids) => host.describe(#{key}, ids) }"
  end

  # Design §5 step 3: optional per-call API allowlist from host context
  # (gentility's net_allowed_urls pattern). A malformed allowlist is a host
  # bug, not a model mistake — raise, like the M1 name-collision guard.
  defp allowed(metas, host_ctx) do
    case Map.get(host_ctx, :api_allowlist) do
      nil ->
        metas

      names when is_list(names) ->
        unless Enum.all?(names, &is_binary/1) do
          raise ArgumentError,
                ":api_allowlist must be a list of API name strings, got: #{inspect(names)}"
        end

        Enum.filter(metas, fn {name, _} -> name in names end)

      other ->
        raise ArgumentError,
              ":api_allowlist must be a list of API name strings, got: #{inspect(other)}"
    end
  end

  # Design §2: `specs.<api>.describe(id | [ids])`, the one host-backed
  # function a search run gets. Every refusal is *data* the model can read
  # and act on — a wrong id, a batch too big, a budget spent — never a
  # raised error, since the run's other work is still worth returning.
  defp describe_callback(registry, names, opts, ledger) do
    max_calls = max_calls(opts)

    fn
      [api_name, ids] ->
        describe(registry, names, api_name, ids, max_calls, ledger)

      # M4 sibling: a shape mistake the model can fix.
      _args ->
        shape_error()
    end
  end

  # Two orderings meet here, and both matter.
  #
  # I2: the run ledger is consulted BEFORE the permit/lookup pair, mirroring
  # the request path's reserve-before-dispatch order. A run that has spent
  # its calls or its bytes must not buy a registry round trip per refusal,
  # or a loop of describes past the limit would cost exactly the traffic the
  # limit exists to stop. This is a check, not a charge — the per-id
  # reservation still happens in `charge_call/3`, which is what keeps
  # concurrent callbacks from racing past `:max_calls`.
  #
  # The allowlist guarantee is then enforced before any store read, exactly
  # as `dispatch/5` enforces it for `request`: the globals filtering only
  # keeps the model from being shown APIs it cannot reach, so an api name the
  # guest writes out itself must be checked again.
  defp describe(registry, names, api_name, ids, max_calls, ledger) do
    case remaining(ledger, max_calls) do
      :ok ->
        with :ok <- permit(registry, names, api_name),
             {:ok, entry} <- Registry.lookup(registry, api_name) do
          describe_ids(entry, ids, max_calls, ledger)
        else
          {:error, reason} -> %{"error" => permit_error(reason, api_name, names)}
        end

      {:refused, message} ->
        refusal(ids, message)
    end
  end

  # Array in, array out: a refusal that applies to the whole call still
  # answers per id, so guest code mapping over the result never has to
  # branch on the shape it got back.
  defp refusal(ids, message) when is_list(ids), do: Enum.map(ids, &describe_error(&1, message))
  defp refusal(id, message) when is_binary(id), do: describe_error(id, message)
  defp refusal(_ids, _message), do: shape_error()

  defp shape_error, do: %{"error" => "describe() expects an operation id or an array of ids"}

  defp describe_ids(entry, id, max_calls, ledger) when is_binary(id),
    do: describe_one(entry, id, max_calls, ledger)

  defp describe_ids(entry, ids, max_calls, ledger) when is_list(ids) do
    if length(ids) > @describe_max_ids do
      # I1: array in, array out — the model is taught that a batch answers
      # per id, so an over-cap batch refuses per id too rather than handing
      # back a bare error object a `.map()` would trip over. Nothing is
      # charged and nothing is read: this batch buys no reads at all.
      Enum.map(ids, &describe_error(&1, over_cap_message(length(ids))))
    else
      Enum.map(ids, &describe_one(entry, &1, max_calls, ledger))
    end
  end

  defp describe_ids(_entry, _ids, _max_calls, _ledger), do: shape_error()

  defp over_cap_message(count) do
    "describe() takes at most #{@describe_max_ids} ids per call, got #{count}. " <>
      "Describe the ones you need most, in batches."
  end

  defp describe_one(entry, id, max_calls, ledger) when is_binary(id) do
    with :ok <- charge_call(ledger, max_calls, id),
         {:ok, budget} <- claim_bytes(ledger, id),
         :ok <- known_id(entry, id) do
      resolve_for_describe(entry, id, budget, ledger)
    else
      {:refused, payload} -> payload
    end
  end

  defp describe_one(_entry, id, _max_calls, _ledger),
    do: %{"error" => "describe() ids must be strings, got: #{inspect(id)}"}

  # Design §2: each id is one call against the run's `:max_calls`, arrays
  # charged per element. Same reservation `request` makes, so a search run
  # cannot read the store an unbounded number of times under an executor
  # whose timeout is compute-only (ele P1). A search run has no call log, so
  # a refusal is only ever the payload.
  defp charge_call(ledger, max_calls, id) do
    case reserve_call(ledger, max_calls) do
      :dispatch -> :ok
      _refused -> {:refused, describe_error(id, limit_message(max_calls))}
    end
  end

  defp known_id(entry, id) do
    if Enum.any?(entry.cache.summaries, &(&1.id == id)) do
      :ok
    else
      nearest = Matcher.nearest_ids(entry.cache.summaries, id)

      {:refused,
       describe_error(
         id,
         "unknown operation id. Nearest ids: #{name_list(nearest)}"
       )}
    end
  end

  defp resolve_for_describe(entry, id, budget, ledger) do
    case Resolve.operation(entry.store, entry.ref, id, for: :describe, max_bytes: budget) do
      {:ok, resolved} ->
        payload = describe_payload(resolved)
        spend(ledger, encoded_size(payload))
        payload

      # The index says this operation exists, so a read that fails is our
      # storage, not the document: fixed message to the sandbox, detail to
      # the host log — the proxy's `:resolve` phase behaviour.
      {:error, reason} ->
        Logger.error("oapi_codemode: describing #{id} failed: #{inspect(reason)}")
        describe_error(id, "operation could not be read from the spec")
    end
  end

  # What `describe` is for: the schemas the slim index leaves out. `segments`
  # and `param_index` are deliberately absent — the first is the matcher's
  # internal shape (and not JSON), the second is what the index already
  # carries.
  defp describe_payload(op) do
    %{
      "id" => op.id,
      "method" => op.method,
      "path" => op.path,
      "summary" => op.summary,
      "description" => op.description,
      "tags" => op.tags,
      "deprecated" => op.deprecated,
      "parameters" => op.parameters,
      "requestBody" => op.request_body,
      "responses" => op.responses,
      "security" => op.security
    }
  end

  defp describe_error(id, message), do: %{"id" => id, "error" => message}

  defp encoded_size(payload), do: payload |> Jason.encode_to_iodata!() |> IO.iodata_length()

  defp execute(%{"code" => code}, host_ctx, opts) when is_binary(code) do
    registry = Keyword.fetch!(opts, :registry)
    metas = registry |> Registry.sandbox_meta() |> allowed(host_ctx)

    # Slots are reserved before dispatch so concurrent callbacks (an executor
    # that dispatches them in parallel Tasks, as Deno does) cannot race past
    # :max_calls.
    with_ledger(fn calls -> do_execute(code, host_ctx, opts, registry, metas, calls) end)
  end

  defp execute(_args, _host_ctx, _opts), do: {:error, "missing required argument: code"}

  defp do_execute(code, host_ctx, opts, registry, metas, calls) do
    ctx = %{
      resolver: Keyword.fetch!(opts, :resolver),
      context: Map.get(host_ctx, :context, %{}),
      policy: Keyword.get(opts, :policy, :read_only),
      req_options: Map.get(host_ctx, :req_options, [])
    }

    annotate = Map.get(host_ctx, :annotate_call, fn _payload -> %{} end)

    max_calls = max_calls(opts)
    meta_by_name = Map.new(metas)

    request_callback = fn
      [api_name, req_opts] when is_map(req_opts) ->
        # The key is resolved BEFORE the in_flight record below — an
        # in_flight entry must carry its key, or a killed run loses the one
        # thing that makes its retry safe. A malformed supply is an M4-style
        # shape error: no slot, no log entry.
        case idempotency(meta_by_name[api_name], req_opts) do
          {:error, message} ->
            %{"error" => message}

          {:ok, req_opts, idem_key} ->
            started = System.monotonic_time(:millisecond)
            operation = operation_label(req_opts)

            # ele P1: bound the number of calls per run. The first over-limit
            # attempt is recorded so the operator sees it; further attempts get
            # the error payload WITHOUT a log entry — otherwise refusals would
            # re-open the unbounded call-log growth the limit exists to close.
            case reserve_call(calls, max_calls) do
              :drop ->
                limit_error(max_calls)

              verdict ->
                # ele P1 (round 5): the call is logged BEFORE dispatch as
                # "in_flight" and finalized in place after, so a run that dies
                # mid-call — a wall-clock kill, an executor crash — leaves the
                # indeterminate call visible in the envelope instead of
                # silently omitting a mutation that may have landed. A
                # completed run never shows one: every dispatch that returns
                # replaces its own placeholder.
                ref = make_ref()
                record(calls, ref, in_flight_entry(api_name, operation, idem_key))

                {payload, status} =
                  case verdict do
                    :dispatch -> dispatch(registry, metas, api_name, req_opts, ctx)
                    :record_refusal -> {limit_error(max_calls), :error}
                  end

                # Annotation merges under the base keys: a host classifier adds
                # to an entry, it never rewrites what the library recorded.
                entry =
                  Map.merge(
                    annotate.(payload),
                    %{
                      "api" => api_name,
                      "operation" => operation,
                      "status" => status_label(status),
                      "duration_ms" => System.monotonic_time(:millisecond) - started
                    }
                    |> put_key(idem_key)
                  )

                finalize(calls, ref, entry)

                payload
            end
        end

      # M4: `apis.x.request("GET /pets")` — a shape mistake the model can fix.
      _args ->
        %{"error" => "request() expects an options object"}
    end

    globals =
      %{"apiNames" => Enum.map(metas, fn {name, _} -> name end)}
      |> Map.merge(context_globals(metas))

    env = %{globals: globals, callbacks: %{request: request_callback}}

    # I1: on a sandbox error/timeout the call metadata must NOT be
    # discarded — mutations may have landed before the crash, and the
    # design requires the tool result to show what the code actually did.
    # So execute never returns the pre-sandbox {:error, _} shape for a
    # sandbox failure; the failure is surfaced as data in the envelope
    # instead (consistent with how proxy [phase]-tagged errors already
    # surface as data, not as a raised tool error). {:error, _} is
    # reserved for failures before the sandbox ever runs (missing code).
    case run_sandbox(opts, code, env) do
      {:ok, out} ->
        Result.encode(
          envelope(safe_get(calls), out.logs, {"result", out.value}),
          max_tokens(opts)
        )

      {:error, reason} ->
        {message, logs} = normalize_error(reason)
        Result.encode(envelope(safe_get(calls), logs, {"error", message}), max_tokens(opts))
    end
  end

  # M1: explicit key order. Truncation chops the TAIL, so the bounded,
  # high-signal metadata (which calls were made, what the code logged) goes
  # first and the unbounded result/error goes last — losing the tail of a
  # huge result is tolerable; losing the record of what the sandbox
  # actually did upstream is not.
  defp envelope(call_log, logs, {key, value}) do
    %Jason.OrderedObject{values: [{"calls", call_log}, {"logs", logs}, {key, value}]}
  end

  defp dispatch(registry, metas, api_name, req_opts, ctx) do
    names = Enum.map(metas, fn {n, _} -> n end)

    with :ok <- permit(registry, names, api_name),
         {:ok, entry} <- Registry.lookup(registry, api_name),
         {:ok, resp} <- Proxy.request(entry, api_name, req_opts, ctx) do
      {%{"status" => resp.status, "headers" => resp.headers, "body" => resp.body}, resp.status}
    else
      {:error, %{phase: phase, message: message}} ->
        {%{"error" => "[#{phase}] #{message}"}, :error}

      {:error, reason} ->
        {%{"error" => permit_error(reason, api_name, names)}, :error}
    end
  end

  defp permit_error(:unknown_api, api_name, names),
    do: "unknown API #{inspect(api_name)}. Registered: #{name_list(names)}"

  defp permit_error(:not_permitted, api_name, names) do
    "API #{inspect(api_name)} is not permitted for this call. " <>
      "Permitted: #{name_list(names)}"
  end

  # Design §5 step 3: the allowlist guarantee is enforced here, at the
  # dispatch boundary — the globals filtering above only keeps the model
  # from being shown APIs it cannot call. Registered-but-disallowed and
  # unknown are distinct errors: the first is a policy the model must live
  # with, the second a typo it can fix.
  defp permit(registry, names, api_name) do
    cond do
      api_name in names -> :ok
      match?({:ok, _}, Registry.lookup(registry, api_name)) -> {:error, :not_permitted}
      true -> {:error, :unknown_api}
    end
  end

  defp name_list([]), do: "(none)"
  defp name_list(names), do: Enum.join(names, ", ")

  defp max_calls(opts), do: Keyword.get(opts, :max_calls, 100)

  # The run ledger: `reserved` meters callbacks against `:max_calls`,
  # `entries` is the execute call log, `spent` the bytes `describe` has
  # resolved. One Agent per run, whichever tool it is.
  defp new_ledger, do: %{reserved: 0, entries: [], spent: 0}

  # I1: the ledger's whole lifetime, in one place because search and execute
  # want the identical arrangement. Unlinked, so a late Agent crash can't
  # propagate into the host's caller process, and stopped in an `after` so no
  # path out of `fun` — a return, a raise, a timeout — leaks it. Being
  # unlinked, an Agent does outlive a *brutally* killed run (`Process.exit/2`
  # with `:kill` on the caller skips the `after`); accepted, since the
  # alternative wires a metering detail into the host's tool loop.
  defp with_ledger(fun) do
    {:ok, ledger} = Agent.start(&new_ledger/0)

    try do
      fun.(ledger)
    after
      safe_stop(ledger)
    end
  end

  defp reserve_call(_agent, :infinity), do: :dispatch

  defp reserve_call(agent, max) do
    Agent.get_and_update(agent, fn %{reserved: reserved} = ledger ->
      cond do
        reserved < max -> {:dispatch, %{ledger | reserved: reserved + 1}}
        reserved == max -> {:record_refusal, %{ledger | reserved: reserved + 1}}
        true -> {:drop, ledger}
      end
    end)
  catch
    :exit, _ -> :drop
  end

  # I2: has this run anything left to spend — calls or bytes — without
  # spending any of it? Read once, before the registry is touched at all.
  # A dead ledger is a run being torn down: refuse, same as the reservation
  # and the claim below do.
  defp remaining(agent, max_calls) do
    {reserved, spent} = Agent.get(agent, &{&1.reserved, &1.spent})

    cond do
      max_calls != :infinity and reserved >= max_calls -> {:refused, limit_message(max_calls)}
      spent >= @describe_max_bytes -> {:refused, @budget_spent}
      true -> :ok
    end
  catch
    :exit, _ -> {:refused, @budget_spent}
  end

  # Read-then-charge: a resolved operation's size isn't known until the store
  # answers, so `describe` claims the whole remaining budget as the read's
  # `:max_bytes` ceiling and then charges what it actually got — the payload
  # as encoded, the operation row's own bytes included.
  #
  # The honest worst case, since nothing is held while a read is in flight:
  # under an executor that dispatches callbacks concurrently (Deno) every
  # in-flight call can be granted the same remaining budget and they
  # overshoot together — up to one remaining-budget *per concurrent call*,
  # not one in total. `:max_calls` bounds how many of those there can ever
  # be, and `:max_result_tokens` bounds what any of it can put in front of
  # the model, which is the ceiling that actually matters. The trade is not
  # serialising every read behind a lock.
  defp claim_bytes(agent, id) do
    case Agent.get(agent, & &1.spent) do
      spent when spent < @describe_max_bytes -> {:ok, @describe_max_bytes - spent}
      _ -> {:refused, describe_error(id, @budget_spent)}
    end
  catch
    :exit, _ -> {:refused, describe_error(id, @budget_spent)}
  end

  defp spend(agent, bytes) do
    Agent.update(agent, fn ledger -> %{ledger | spent: ledger.spent + bytes} end)
  catch
    :exit, _ -> :ok
  end

  defp limit_error(max), do: %{"error" => limit_message(max)}

  defp limit_message(max) do
    "call limit reached: this run has used all #{max} API calls it is " <>
      "allowed. Finish with the data you already have."
  end

  # I1: the executor is expected to cancel outstanding callback work when a
  # run times out (the Deno executor kills the subprocess), but Elixir-side
  # Tasks already in flight can still land here after the Agent is gone.
  # Tolerate that rather than crashing a task nobody is waiting on.
  # Entries are keyed by ref so `finalize/3` can replace a call's
  # "in_flight" placeholder in place; the envelope therefore lists calls
  # in dispatch-start order.
  defp record(agent, ref, entry) do
    Agent.update(agent, fn ledger -> %{ledger | entries: [{ref, entry} | ledger.entries]} end)
  catch
    :exit, _ -> :ok
  end

  defp finalize(agent, ref, entry) do
    Agent.update(agent, fn ledger ->
      entries =
        Enum.map(ledger.entries, fn
          {^ref, _placeholder} -> {ref, entry}
          other -> other
        end)

      %{ledger | entries: entries}
    end)
  catch
    :exit, _ -> :ok
  end

  defp in_flight_entry(api_name, operation, idem_key) do
    %{
      "api" => api_name,
      "operation" => operation,
      "status" => "in_flight",
      "note" =>
        "the run ended before this call returned — its outcome is unknown; " <>
          "it may have completed. Verify before retrying."
    }
    |> put_key(idem_key)
  end

  defp put_key(entry, nil), do: entry
  defp put_key(entry, key), do: Map.put(entry, "idempotency_key", key)

  # James (via ele): the model shouldn't have to hand-write idempotency
  # headers. With ApiConfig.auto_idempotency_header set, precedence is
  # explicit idempotencyKey option > explicit headers-map entry > generated
  # UUID (mutating calls only). Whatever key is used is returned for the
  # call log; GET/HEAD are never auto-keyed.
  defp idempotency(meta, req_opts) do
    header = meta && meta.auto_idempotency_header
    {option, req_opts} = Map.pop(req_opts, "idempotencyKey")
    from_headers = header_supplied_key(req_opts, header)

    cond do
      option == nil and from_headers != nil ->
        {:ok, req_opts, from_headers}

      option == nil and header != nil and mutating?(req_opts) ->
        key = generate_key()
        {:ok, put_key_header(req_opts, header, key), key}

      option == nil ->
        {:ok, req_opts, nil}

      header == nil ->
        {:error,
         "idempotencyKey is not supported here: this API has no idempotency header configured"}

      not is_binary(option) ->
        {:error, "idempotencyKey must be a string"}

      from_headers != nil ->
        {:error,
         "provide the idempotency key once — either idempotencyKey or headers[#{inspect(header)}]"}

      true ->
        {:ok, put_key_header(req_opts, header, option), option}
    end
  end

  defp header_supplied_key(_req_opts, nil), do: nil

  defp header_supplied_key(req_opts, header) do
    case Map.get(req_opts, "headers") do
      headers when is_map(headers) ->
        Enum.find_value(headers, fn {name, value} ->
          if is_binary(name) and String.downcase(name) == header, do: value
        end)

      _ ->
        nil
    end
  end

  defp mutating?(req_opts) do
    method = req_opts |> Map.get("method", "GET") |> to_string() |> String.upcase()
    method not in ["GET", "HEAD"]
  end

  defp put_key_header(req_opts, header, key) do
    Map.update(req_opts, "headers", %{header => key}, fn
      headers when is_map(headers) -> Map.put(headers, header, key)
      other -> other
    end)
  end

  defp generate_key do
    <<u0::48, _::4, u1::12, _::2, u2::62>> = :crypto.strong_rand_bytes(16)
    <<a::32, b::16, c::16, d::16, e::48>> = <<u0::48, 4::4, u1::12, 2::2, u2::62>>

    :io_lib.format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", [a, b, c, d, e])
    |> IO.iodata_to_binary()
  end

  defp safe_get(agent) do
    Agent.get(agent, fn %{entries: entries} ->
      entries |> Enum.reverse() |> Enum.map(fn {_ref, entry} -> entry end)
    end)
  catch
    :exit, _ -> []
  end

  defp safe_stop(agent) do
    Agent.stop(agent)
  catch
    :exit, _ -> :ok
  end

  # I1: an executor that raises must not take the host's tool loop with it —
  # the tool contract is {:ok, json} | {:error, message}, always. Returns
  # the executor's raw {:ok, result} | {:error, reason}; callers decide how
  # to present a sandbox failure (search: as a tool error; execute: as data
  # in the envelope, via `normalize_error/1`).
  defp run_sandbox(opts, code, env) do
    executor = Keyword.fetch!(opts, :executor)
    timeout = Keyword.get(opts, :timeout, 30_000)
    executor_opts = Keyword.get(opts, :executor_opts, [])

    try do
      executor.run(code, env, Keyword.put_new(executor_opts, :timeout, timeout))
    rescue
      e -> {:error, {:raised, Exception.message(e)}}
    end
  end

  # Turns any shape an Executor may return for {:error, reason} into a
  # uniform {message, logs} pair. `%{message: _, logs: _}` is what the
  # executors send for an in-sandbox crash (SafeJS returns the console
  # output it captured host-side; Deno's bootstrap "done" line carries
  # whatever was logged before the crash) — those logs must reach the
  # caller, not be dropped.
  defp normalize_error({:timeout, ms}), do: {"sandbox timed out after #{ms} ms", []}

  defp normalize_error({:wall_clock, ms}),
    do: {"run exceeded its wall-clock budget of #{ms} ms (host API-call time included)", []}

  # C1 sibling: an executor's own raise is infrastructure failure — its
  # exception text can embed internals and is not model-actionable. Full
  # detail to Logger, fixed string to the envelope. (Guest JS errors take
  # the %{message: ...} clause below and stay verbatim — those the model
  # caused and can fix.)
  defp normalize_error({:raised, message}) do
    Logger.error("oapi_codemode executor raised: #{message}")
    {"sandbox executor error — details in host logs", []}
  end

  defp normalize_error(%{message: message, logs: logs}) when is_list(logs),
    do: {"sandbox error: #{sanitize(message)}", logs}

  defp normalize_error(reason), do: {"sandbox error: #{sanitize(reason)}", []}

  # Error hygiene (the ele formatError lesson): first line only, no file
  # paths or data-URL stack frames. Full detail belongs in host logs.
  defp sanitize(reason) do
    reason
    |> to_string()
    |> String.split("\n")
    |> hd()
    |> String.slice(0, 500)
  rescue
    _ -> inspect(reason) |> String.slice(0, 500)
  end

  defp status_label(:error), do: "error"
  defp status_label(code), do: code

  # Recorded straight from the intercepted request at call time — no
  # re-matching against the operation index (which would need the right
  # HTTP method to match correctly; see plan Task 15 note).
  defp operation_label(req_opts) do
    method = req_opts |> Map.get("method", "GET") |> to_string() |> String.upcase()
    path = Map.get(req_opts, "path", "")
    method <> " " <> path
  end

  defp context_globals(metas) do
    contexts =
      for {name, meta} <- metas, map_size(meta.sandbox_globals) > 0, into: %{} do
        {name, meta.sandbox_globals}
      end

    if map_size(contexts) > 0, do: %{"context" => contexts}, else: %{}
  end

  defp max_tokens(opts), do: Keyword.get(opts, :max_result_tokens, 6000)
end
