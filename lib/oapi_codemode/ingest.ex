defmodule OapiCodemode.Ingest do
  @moduledoc """
  Pure pipeline from raw spec source to something storable.

  `decompose/1` is the one the store uses: it takes a document apart into
  `%OapiCodemode.Decomposed{}` — canonical evidence, the document's own
  fields, this decomposer's projection, one entry per operation and one per
  component — and inlines nothing. Read-time resolution is somebody else's
  job.

  `ingest/1` is the older whole-document path: it dereferences every `$ref`
  and hands back an `%OapiCodemode.Artifact{}` with the resolved `paths`
  tree as the sandbox payload. It survives unchanged while callers move to
  the store.

  Both are pure by design so that a build-time mix task and runtime
  registration are thin callers of the same function.
  """

  alias OapiCodemode.{Artifact, Decomposed, Ingest, Operation, Pointer}

  # Cap on the exception message embedded in the `:malformed_spec` error
  # tuple returned by the rescue backstop below. Exception messages can
  # embed `inspect/1` output of the offending value (e.g.
  # `Protocol.UndefinedError`'s "Got value: ..."), and that value may be
  # attacker-controlled spec content, so it must never be returned unbounded.
  @max_error_message_length 500

  # The interpretation this module implements. Bump it when decomposition
  # changes what a stored projection would contain; stores key projections
  # by it, so two versions of one document coexist and a registry keeps
  # reading the version it was built on.
  @decomposer_version 1

  # No single stored row may exceed this. The evidence as a whole is bounded
  # by the caller's decode (heap cap, timeout); this bounds the pieces, so a
  # pathological document cannot produce one unusable multi-megabyte row —
  # and it is what makes YAML anchor expansion safe to store.
  @max_node_bytes 1_048_576

  # The standard OpenAPI component kinds, minus `examples`: examples are
  # documentation for humans, never resolved for a request, and they are
  # the bulkiest thing in large specs. Anything else under `components` —
  # `x-*` extensions, typos, vendor sections — is dropped.
  @component_kinds ~w(schemas responses parameters requestBodies headers securitySchemes links callbacks pathItems)

  # Path Item `$ref` chains are pathological; bound the walk rather than
  # tracking a visited set (see `Normalize`'s @max_ref_hops).
  @max_ref_hops 10

  @doc "The decomposer version stored alongside every projection."
  @spec decomposer_version() :: pos_integer()
  def decomposer_version, do: @decomposer_version

  @doc """
  The component kinds decomposition keeps, and therefore the kinds a store holds.

  Read-time resolution needs the same list to decide which `$ref`s are a bulk
  `SpecStore.components/3` read and which have to go the slow way through
  `SpecStore.pointer/4`: a ref to `#/components/examples/Sample` is not a
  stored component, so asking for it as one would answer `$unresolved` for
  something the document plainly has. One list, two readers.
  """
  @spec component_kinds() :: [String.t()]
  def component_kinds, do: @component_kinds

  @doc """
  The slim-index entry for one operation.

  This is *the* definition of an index entry, not a copy of one: the
  registry's index builder must call this function when it splices the
  search index into the sandbox, so that the `index_bytes` measured at
  ingest are the bytes actually spliced. Two independent copies of this
  shape would let the cap enforced here guard a number nobody sees.
  """
  @spec index_entry(Operation.t()) :: map()
  def index_entry(%Operation{} = op) do
    %{
      "id" => op.id,
      "method" => op.method,
      "path" => op.path,
      "summary" => op.summary,
      "tags" => op.tags,
      "params" => op.param_index
    }
  end

  @doc """
  Takes a raw OpenAPI 3.x document apart into `%Decomposed{}`.

  Refs that decide *which operations exist and how they are addressed* are
  resolved here — Path Item `$ref`s, so every operation becomes a row;
  security-scheme references, because the proxy consumes schemes directly;
  and parameter references, identity-only (see `Normalize`). Refs that
  describe payload shapes stay exactly as the document wrote them, the
  `requestBody` node included: `OapiCodemode.Resolve` resolves it and then
  chooses its media type, so an inline body and a referenced one go through
  one implementation rather than two.
  """
  @spec decompose(String.t()) :: {:ok, Decomposed.t()} | {:error, term()}
  def decompose(raw) when is_binary(raw) do
    with {:ok, parsed} <- Ingest.Parser.parse(raw),
         operations =
           parsed
           |> resolve_path_items()
           |> Ingest.Normalize.operations(request_body: :verbatim),
         components = components(parsed),
         :ok <- check_node_sizes(operations, components) do
      canonical = canonical_json(parsed)

      {:ok,
       %Decomposed{
         canonical: canonical,
         content_hash: :crypto.hash(:sha256, canonical) |> Base.encode16(case: :lower),
         spec: spec_fields(parsed),
         projection: projection(parsed, operations),
         operations: operations,
         components: components
       }}
    end
  rescue
    e -> {:error, {:malformed_spec, truncate_message(Exception.message(e))}}
  end

  @spec ingest(String.t()) :: {:ok, Artifact.t()} | {:error, term()}
  def ingest(raw) when is_binary(raw) do
    with {:ok, parsed} <- Ingest.Parser.parse(raw) do
      deref = Ingest.Deref.dereference(parsed)
      operations = Ingest.Normalize.operations(deref)

      {:ok,
       %Artifact{
         spec: sandbox_payload(deref),
         operations: operations,
         title: info_map(deref["info"])["title"],
         default_base_url: default_server(deref),
         tags: operations |> Enum.flat_map(& &1.tags) |> Enum.uniq() |> Enum.sort(),
         security_schemes: security_schemes(deref)
       }}
    end
  rescue
    # Backstop, not a substitute for the targeted lenient-ignore guards
    # above and in `Normalize`: those preserve useful partial ingestion by
    # dropping just the malformed field. This exists so that the *next*
    # unaudited crash site on a hostile tenant-uploaded spec downgrades
    # from a raise to an `{:error, _}` tuple instead of taking the caller
    # down. It only catches raises — `with` above returns `{:error, _}`
    # tuples (e.g. from `Parser.parse/1`) without raising, so those are
    # unaffected and pass through untouched.
    e ->
      {:error, {:malformed_spec, truncate_message(Exception.message(e))}}
  end

  ## Canonical form

  # Minified JSON with every object's keys in byte order, so formatting,
  # key order and the JSON/YAML choice all wash out and the hash names the
  # *document*. Hand-rolled rather than encoder-configured because sorting
  # is the whole point and `Jason` gives no ordering hook; scalars still go
  # through `Jason` so escaping is not reimplemented here.
  defp canonical_json(value), do: value |> canonical_iodata() |> IO.iodata_to_binary()

  defp canonical_iodata(map) when is_map(map) do
    pairs =
      map
      |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
      |> Enum.map(fn {k, v} ->
        [Jason.encode_to_iodata!(to_string(k)), ?:, canonical_iodata(v)]
      end)

    [?{, Enum.intersperse(pairs, ?,), ?}]
  end

  defp canonical_iodata(list) when is_list(list),
    do: [?[, list |> Enum.map(&canonical_iodata/1) |> Enum.intersperse(?,), ?]]

  defp canonical_iodata(scalar), do: Jason.encode_to_iodata!(scalar)

  ## The document's own fields

  defp spec_fields(doc) do
    info = info_map(doc["info"])

    %{
      title: string_or_nil(info["title"]),
      version: string_or_nil(info["version"]),
      openapi: string_or_nil(doc["openapi"]),
      servers: servers(doc["servers"]),
      security: list_or_nil(doc["security"])
    }
  end

  # A server without a string `url` cannot be a base URL, so it is dropped
  # rather than stored as a hole the registry would have to re-check.
  defp servers(servers) when is_list(servers) do
    Enum.filter(servers, fn
      %{"url" => url} -> is_binary(url)
      _ -> false
    end)
  end

  defp servers(_), do: []

  ## This decomposer's projection

  defp projection(doc, operations) do
    %{
      security_schemes: resolved_security_schemes(doc),
      tags: operations |> Enum.flat_map(& &1.tags) |> Enum.uniq() |> Enum.sort(),
      operation_count: length(operations),
      decomposer_version: @decomposer_version,
      index_bytes: index_bytes(operations)
    }
  end

  # The slim index is what the sandbox sees, so its size is measured here:
  # the registry refuses an index too large to splice, and refusing at
  # ingest beats refusing at loop start. The entry shape lives in
  # `index_entry/1` precisely so this measures the spliced bytes.
  defp index_bytes(operations), do: operations |> Enum.map(&index_entry/1) |> encoded_size()

  # The proxy picks a scheme by name and reads its type directly
  # (`proxy.ex`), so scheme references are resolved here rather than at
  # request time.
  #
  # Unreachable refs get `Deref`'s `%{"$unresolved" => ref}` marker, but the
  # cycle case deliberately diverges: `Deref` tracks a visited set and emits
  # `%{"$circular" => name}`, whereas this walk only bounds its hops, so a
  # self-referential or absurdly chained scheme also ends up `$unresolved`.
  # That is the safe direction — an unresolved scheme is one the proxy
  # cannot spend a credential with, which is what a cyclic scheme is — and
  # a visited set here would buy nothing else.
  defp resolved_security_schemes(doc) do
    case components_map(doc)["securitySchemes"] do
      schemes when is_map(schemes) ->
        Map.new(schemes, fn {name, scheme} -> {name, resolve_ref(scheme, doc, @max_ref_hops)} end)

      _ ->
        %{}
    end
  end

  defp resolve_ref(%{"$ref" => ref}, root, hops) when is_binary(ref) and hops > 0 do
    case Pointer.resolve(root, ref) do
      {:ok, target} -> resolve_ref(target, root, hops - 1)
      :error -> %{"$unresolved" => ref}
    end
  end

  defp resolve_ref(%{"$ref" => ref}, _root, _hops) when is_binary(ref),
    do: %{"$unresolved" => ref}

  defp resolve_ref(node, _root, _hops), do: node

  ## Components

  defp components(doc) do
    raw = components_map(doc)

    for kind <- @component_kinds,
        entries = raw[kind],
        is_map(entries) and entries != %{},
        into: %{},
        do: {kind, entries}
  end

  # `components` can be any wrong-shape JSON value on a tenant-uploaded
  # spec (a string, a list, ...). Lenient-ignore policy: treat anything but
  # a map as "no components" rather than raising.
  defp components_map(%{"components" => components}) when is_map(components), do: components
  defp components_map(_), do: %{}

  ## Per-node size cap

  defp check_node_sizes(operations, components) do
    with :ok <- check_operations(operations), do: check_components(components)
  end

  defp check_operations(operations) do
    Enum.reduce_while(operations, :ok, fn op, :ok ->
      # Only the fields the row carries are measured: an operation's `x-`
      # extensions and callbacks are not stored, so they cannot make a row
      # unstorable.
      row = %{
        "summary" => op.summary,
        "description" => op.description,
        "tags" => op.tags,
        "param_index" => op.param_index,
        "parameters" => op.parameters,
        "request_body" => op.request_body,
        "responses" => op.responses,
        "security" => op.security
      }

      if encoded_size(row) > @max_node_bytes do
        {:halt, {:error, {:node_too_large, "#/paths/#{Pointer.escape(op.path)}/#{op.method}"}}}
      else
        {:cont, :ok}
      end
    end)
  end

  defp check_components(components) do
    components
    |> Enum.flat_map(fn {kind, entries} ->
      Enum.map(entries, fn {name, json} -> {kind, name, json} end)
    end)
    |> Enum.reduce_while(:ok, fn {kind, name, json}, :ok ->
      if encoded_size(json) > @max_node_bytes do
        pointer = "#/components/#{kind}/#{Pointer.escape(name)}"
        {:halt, {:error, {:node_too_large, pointer}}}
      else
        {:cont, :ok}
      end
    end)
  end

  defp encoded_size(term), do: term |> Jason.encode_to_iodata!() |> IO.iodata_length()

  ## Shared helpers

  defp truncate_message(msg) do
    if String.length(msg) > @max_error_message_length do
      String.slice(msg, 0, @max_error_message_length) <> "... (truncated)"
    else
      msg
    end
  end

  # `components` (and `components.securitySchemes`) can be any wrong-shape
  # JSON value on a tenant-uploaded spec (a string, a list, ...). Lenient-
  # ignore policy: treat anything but a proper map-of-maps as "no security
  # schemes" rather than raising (`get_in/2` raises on a non-map/keyword-list
  # `components`, and a non-map `securitySchemes` would otherwise flow
  # straight into `Artifact.security_schemes`, which callers index with `[]`).
  defp security_schemes(%{"components" => %{"securitySchemes" => schemes}})
       when is_map(schemes),
       do: schemes

  defp security_schemes(_), do: %{}

  defp sandbox_payload(deref) do
    %{
      "info" => Map.take(info_map(deref["info"]), ["title", "description", "version"]),
      "paths" => deref["paths"]
    }
  end

  # Specs in the wild are dirty; tolerate a malformed (non-map) `info` field
  # rather than rejecting the whole spec.
  defp info_map(info) when is_map(info), do: info
  defp info_map(_), do: %{}

  defp default_server(%{"servers" => [%{"url" => url} | _]}), do: url
  defp default_server(_), do: nil

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_), do: nil

  defp list_or_nil(list) when is_list(list), do: list
  defp list_or_nil(_), do: nil

  ## Path Item refs

  # A Path Item `$ref` decides *which operations exist*, so it is resolved
  # before extraction. OpenAPI 3.1 allows `summary`/`description` siblings
  # alongside the `$ref`; they override the target's, so the sibling keys
  # win the merge. An unresolvable ref leaves the item untouched, which
  # yields no operations for that path.
  defp resolve_path_items(doc) do
    case doc["paths"] do
      paths when is_map(paths) ->
        Map.put(
          doc,
          "paths",
          Map.new(paths, fn {path, item} ->
            {path, resolve_path_item(item, doc, @max_ref_hops)}
          end)
        )

      _ ->
        doc
    end
  end

  defp resolve_path_item(%{"$ref" => ref} = item, root, hops) when is_binary(ref) and hops > 0 do
    case Pointer.resolve(root, ref) do
      {:ok, target} when is_map(target) ->
        resolve_path_item(Map.merge(target, Map.delete(item, "$ref")), root, hops - 1)

      _ ->
        item
    end
  end

  defp resolve_path_item(item, _root, _hops), do: item
end
