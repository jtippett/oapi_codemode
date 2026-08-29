defmodule OapiCodemode.Resolve do
  @moduledoc """
  Read-time `$ref` resolution: one stored operation row plus the store, in,
  one usable operation out.

  Decomposition inlines nothing, so an operation row holds the document's
  own `$ref`s. This is where they are followed — once per read, for the one
  operation being read, instead of once per document at ingest. It is the
  one home for that work, for both runtime readers of a spec: the proxy
  asks `for: :request` and gets only what a request needs (parameters and
  the request body), search's `describe` asks `for: :describe` and also gets
  responses.

  ## The two phases, and why there are two

  Resolution is a *fetch* pass followed by a *substitute* pass.

  The fetch pass walks the operation's `$ref`s breadth first and asks the
  store for a whole layer at a time: every component `$ref` in a layer is
  one `SpecStore.components/3` call, so a typical operation costs two or
  three round trips no matter how many refs it names. Each answer is scanned
  for the refs *it* names, and that is the next layer, until a layer holds
  nothing new. The result is a table from ref string to outcome, which the
  second pass reads instead of the store.

  The substitute pass is `OapiCodemode.Ingest.Deref`'s walk with the
  document swapped for that table — the same stack, the same
  cache-only-clean-expansions rule, the same `$circular` naming. Keeping it
  a separate pass is what makes the two paths produce byte-identical output:
  a breadth-first *substitution* would flatten a cyclic graph differently
  from a depth-first one, so only the fetching is breadth first.

  ## Where a ref goes

    * `#/components/<kind>/<name>`, `kind` one of
      `OapiCodemode.Ingest.component_kinds/0` — a stored component, read in
      the layer's bulk `SpecStore.components/3` call. A name the store does
      not hold is `%{"$unresolved" => ref}`, because a dangling ref is a
      fact about the document, not a store failure.
    * any other same-document `#/…` pointer — into `paths`, into
      `components/examples` (not a stored kind), into an array element,
      partway into a component — goes through `SpecStore.pointer/4` with
      what is left of the byte budget. Refs like these are rare, and the
      store answers them off the canonical document.
    * anything else (`other.json#/X`, a URL) is external and cannot be
      resolved from one document: `%{"$unresolved" => ref}`.

  A ref reached while it is already being expanded is `%{"$circular" =>
  name}`, `name` being the pointer's last segment — `Deref`'s rule, kept
  because sandbox code already reads that marker.

  ## The budget

  `max_bytes:` bounds the *resolved* bytes: the encoded size of each target
  the store hands back, summed across the whole operation. A ref that
  appears five times is fetched, charged and expanded once. When a target
  does not fit in what is left, that ref becomes `%{"$truncated" => true}`
  and nothing under it is fetched; smaller refs later in the same layer
  still resolve if they fit. Charging order is deterministic — refs are
  taken in lexical order within each breadth-first layer — so the same
  operation and the same budget always truncate in the same places.

  The default is `:infinity`. The budget is a *policy*, and the policies
  differ (the proxy resolves one operation it is about to send; `describe`
  spends a shared per-run allowance across many), so the default declines to
  invent one and each caller states its own.

  ## What comes back

  A plain map, not an `%OapiCodemode.Operation{}`: the struct documents
  fields that hold `$ref`s and marker-free document JSON, and this is the
  other thing — refs gone, markers possible. Its keys are the struct's,
  with `parameters` and `request_body` resolved, plus `responses` resolved
  **only under `for: :describe`**. Under `for: :request` the key is *absent*
  rather than `nil`, since `nil` already means "the document declared no
  responses" and "we did not look" deserves to fail loudly.

  `id`, `method`, `path`, `segments`, `summary`, `description`, `tags`,
  `deprecated`, `param_index` and `security` pass through exactly as stored.
  `security` names schemes, and the schemes themselves were resolved at
  decompose time into `OapiCodemode.SpecStore.Meta`, so there is nothing here
  to resolve.

  `request_body` keeps the union `%OapiCodemode.Operation{}` describes
  collapsed to one shape: a body the document wrote as a Reference Object is
  resolved and then put through
  `OapiCodemode.Ingest.Normalize.extract_body/1`, the same function the
  inline path already went through at decompose time, so referenced and
  inline bodies arrive identical by construction rather than by two
  implementations agreeing.

  ## Errors

  `SpecStore.operation/3` is read first and its `{:error, :not_found}` is
  returned as-is: an unknown operation id, or a ref whose projection has
  vanished, is a hard error. Degrading it into an operation full of
  `$unresolved` markers would hand a caller something that looks like a
  document with bad refs, and the difference matters — one is the tenant's
  spec, the other is our storage. Store errors from `components/3` and
  `pointer/4` propagate for the same reason; only `:not_found` and
  `:too_large`, which *are* statements about the document, become markers.

  ## Known divergence from `Deref`

  `Deref` resolved refs the store cannot, and cannot resolve refs the store
  can:

    * `pointer/4` walks arrays (RFC 6901), which `Deref`'s maps-only walk
      never did, so a ref like `#/x-shared/1/schema` resolves here and was
      `$unresolved` before. More resolution, never less.
    * A Reference Object standing in for a Media Type Object — `content:
      {"application/json": {"$ref": …}}` — loses the body schema.
      `extract_body/1` runs at decompose time and reads the media object for
      a `schema` key a Reference Object does not have, so the ref is gone
      from the stored row before this module sees it. `Deref` inlined the
      media object first and kept the schema. Fixing it belongs in
      decomposition, not here.
  """

  alias OapiCodemode.{Ingest, Operation, Pointer, SpecStore}
  alias OapiCodemode.Ingest.Normalize

  @component_kinds Ingest.component_kinds()

  # `pointer/4` takes a byte count, so an unbounded resolve still has to name
  # one. "No smaller than the document itself" is the honest value: the
  # documents a store holds are bounded well below this by the caller's raw
  # cap and bounded decode, so this refuses nothing an unbounded resolve
  # should have got, while still refusing a store that answers a pointer with
  # something absurd.
  @unbounded_target_bytes 64 * 1024 * 1024

  @typedoc "Which sections a read needs resolved."
  @type mode :: :request | :describe

  @typedoc "The resolved bytes a read may spend."
  @type budget :: non_neg_integer() | :infinity

  @typedoc """
  One resolved operation. See "What comes back".
  """
  @type resolved :: %{
          required(:id) => String.t(),
          required(:method) => String.t(),
          required(:path) => String.t(),
          required(:segments) => [String.t() | {:param, String.t()}],
          required(:summary) => String.t() | nil,
          required(:description) => String.t() | nil,
          required(:tags) => [String.t()],
          required(:deprecated) => boolean(),
          required(:param_index) => [map()],
          required(:security) => list() | nil,
          required(:parameters) => [term()],
          required(:request_body) => map() | nil,
          optional(:responses) => map() | nil
        }

  # ref string -> what the fetch pass learned about it.
  @typep outcome :: {:ok, term()} | :unresolved | :truncated
  @typep table :: %{optional(String.t()) => outcome()}

  @doc """
  Resolves one stored operation's `$ref`s.

  Options:

    * `:for` — **required**, `:request` or `:describe`. `:request` resolves
      parameters and the request body; `:describe` also resolves responses.
    * `:max_bytes` — resolved bytes this read may spend, or `:infinity`
      (the default).
  """
  @spec operation(SpecStore.store(), SpecStore.ref(), String.t(), keyword()) ::
          {:ok, resolved()} | {:error, :not_found | term()}
  def operation(store, ref, op_id, opts) do
    mode = mode!(opts)
    budget = budget!(opts)

    with {:ok, %Operation{} = op} <- SpecStore.operation(store, ref, op_id),
         sections = sections(op, mode),
         {:ok, table} <- fetch(store, ref, sections, budget) do
      {:ok, assemble(op, sections, table, mode)}
    end
  end

  ## Options

  defp mode!(opts) do
    case Keyword.fetch!(opts, :for) do
      :request ->
        :request

      :describe ->
        :describe

      other ->
        raise ArgumentError, "for: must be :request or :describe, got: #{inspect(other)}"
    end
  end

  defp budget!(opts) do
    case Keyword.get(opts, :max_bytes, :infinity) do
      :infinity ->
        :infinity

      bytes when is_integer(bytes) and bytes >= 0 ->
        bytes

      other ->
        raise ArgumentError,
              "max_bytes: must be a non-negative byte count or :infinity, got: #{inspect(other)}"
    end
  end

  # The sections to resolve, in the order the fetch pass first sees them.
  # A keyword list rather than a map: the substitute pass shares one
  # expansion cache across sections, so their order is part of the answer.
  defp sections(%Operation{} = op, :request),
    do: [parameters: op.parameters, request_body: op.request_body]

  defp sections(%Operation{} = op, :describe),
    do: sections(op, :request) ++ [responses: op.responses]

  ## Fetch pass: breadth-first, one bulk read per layer

  @spec fetch(SpecStore.store(), SpecStore.ref(), keyword(), budget()) ::
          {:ok, table()} | {:error, term()}
  defp fetch(store, ref, sections, budget) do
    roots = Enum.flat_map(sections, fn {_field, value} -> collect_refs(value) end)
    layers(store, ref, roots, %{}, 0, budget)
  end

  defp layers(store, ref, frontier, table, spent, budget) do
    case frontier |> Enum.uniq() |> Enum.reject(&Map.has_key?(table, &1)) |> Enum.sort() do
      [] ->
        {:ok, table}

      layer ->
        with {:ok, fetched} <- bulk_components(store, ref, layer),
             {:ok, table, spent, next} <-
               resolve_layer(store, ref, layer, fetched, table, spent, budget) do
          layers(store, ref, next, table, spent, budget)
        end
    end
  end

  # The one component read for this layer. Skipped entirely when the layer
  # holds no component refs, so a layer of pointers costs no round trip.
  defp bulk_components(store, ref, layer) do
    case layer |> Enum.flat_map(&component_keys/1) |> Enum.uniq() do
      [] -> {:ok, %{}}
      keys -> SpecStore.components(store, ref, keys)
    end
  end

  defp resolve_layer(store, ref, layer, fetched, table, spent, budget) do
    Enum.reduce_while(layer, {:ok, table, spent, []}, fn r, {:ok, table, spent, next} ->
      case lookup(store, ref, r, fetched, spent, budget) do
        {:error, reason} ->
          {:halt, {:error, reason}}

        {{:ok, value} = outcome, spent} ->
          {:cont, {:ok, Map.put(table, r, outcome), spent, collect_refs(value) ++ next}}

        {outcome, spent} ->
          {:cont, {:ok, Map.put(table, r, outcome), spent, next}}
      end
    end)
  end

  defp lookup(store, ref, "#/" <> _ = r, fetched, spent, budget) do
    case component_key(r) do
      {:ok, key} ->
        case Map.fetch(fetched, key) do
          {:ok, value} -> charge(value, spent, budget)
          :error -> {:unresolved, spent}
        end

      :error ->
        case SpecStore.pointer(store, ref, r, remaining(spent, budget)) do
          {:ok, value} -> charge(value, spent, budget)
          {:error, :not_found} -> {:unresolved, spent}
          {:error, :too_large} -> {:truncated, spent}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # Not a same-document pointer: external, and nothing here can fetch it.
  defp lookup(_store, _ref, _external, _fetched, spent, _budget), do: {:unresolved, spent}

  defp charge(value, spent, :infinity), do: {{:ok, value}, spent}

  defp charge(value, spent, budget) do
    size = encoded_size(value)
    if spent + size <= budget, do: {{:ok, value}, spent + size}, else: {:truncated, spent}
  end

  defp remaining(_spent, :infinity), do: @unbounded_target_bytes
  defp remaining(spent, budget), do: max(budget - spent, 0)

  defp encoded_size(term), do: term |> Jason.encode_to_iodata!() |> IO.iodata_length()

  defp component_keys(r) do
    case component_key(r) do
      {:ok, key} -> [key]
      :error -> []
    end
  end

  defp component_key("#/components/" <> rest) do
    case String.split(rest, "/") do
      [kind, name] when kind in @component_kinds -> {:ok, {kind, Pointer.unescape(name)}}
      _deeper_or_unstored -> :error
    end
  end

  defp component_key(_ref), do: :error

  # The edges the substitute pass will follow, and only those: a `$ref` node's
  # siblings are dropped there (as `Deref` drops them), so they are not
  # descended into here either.
  defp collect_refs(%{"$ref" => r}) when is_binary(r), do: [r]

  defp collect_refs(map) when is_map(map),
    do: Enum.flat_map(map, fn {_k, v} -> collect_refs(v) end)

  defp collect_refs(list) when is_list(list), do: Enum.flat_map(list, &collect_refs/1)
  defp collect_refs(_scalar), do: []

  ## Substitute pass: `Deref`'s walk over the fetched table

  defp assemble(%Operation{} = op, sections, table, mode) do
    {resolved, _cache} =
      Enum.map_reduce(sections, %{}, fn {field, value}, cache ->
        {result, cache, _circular?} = expand(value, table, MapSet.new(), cache)
        {{field, result}, cache}
      end)

    resolved = Map.new(resolved)

    base = %{
      id: op.id,
      method: op.method,
      path: op.path,
      segments: op.segments,
      summary: op.summary,
      description: op.description,
      tags: op.tags,
      deprecated: op.deprecated,
      param_index: op.param_index,
      security: op.security,
      parameters: resolved.parameters,
      request_body: request_body(op.request_body, resolved.request_body)
    }

    case mode do
      :request -> base
      :describe -> Map.put(base, :responses, resolved.responses)
    end
  end

  # A body the document wrote as a Reference Object is resolved and then run
  # through the same media-type choice the inline path took at decompose
  # time. Anything the ref resolved to that is not a body — a marker, a
  # scalar — `extract_body/1` reads as no body, exactly as the old
  # dereference-then-extract order did.
  defp request_body(%{"$ref" => r}, resolved) when is_binary(r),
    do: Normalize.extract_body(resolved)

  defp request_body(_stored, resolved), do: resolved

  defp expand(%{"$ref" => r}, table, stack, cache) when is_binary(r) do
    cond do
      MapSet.member?(stack, r) ->
        {%{"$circular" => ref_name(r)}, cache, true}

      Map.has_key?(cache, r) ->
        # Only ever populated with clean (non-circular) expansions, which are
        # independent of the stack that produced them, so reuse is safe.
        {Map.fetch!(cache, r), cache, false}

      true ->
        # Total by construction: the fetch pass followed these same edges,
        # so a ref reachable here has a row. A miss is our bug, not a
        # document's, and should say so.
        case Map.fetch!(table, r) do
          {:ok, target} ->
            {result, cache, circular?} = expand(target, table, MapSet.put(stack, r), cache)
            cache = if circular?, do: cache, else: Map.put(cache, r, result)
            {result, cache, circular?}

          :unresolved ->
            {%{"$unresolved" => r}, cache, false}

          :truncated ->
            {%{"$truncated" => true}, cache, false}
        end
    end
  end

  defp expand(map, table, stack, cache) when is_map(map) do
    {pairs, cache, circular?} =
      Enum.reduce(map, {[], cache, false}, fn {k, v}, {acc, cache, circular?} ->
        {result, cache, circular_here?} = expand(v, table, stack, cache)
        {[{k, result} | acc], cache, circular? or circular_here?}
      end)

    {Map.new(pairs), cache, circular?}
  end

  defp expand(list, table, stack, cache) when is_list(list) do
    {items, cache, circular?} =
      Enum.reduce(list, {[], cache, false}, fn item, {acc, cache, circular?} ->
        {result, cache, circular_here?} = expand(item, table, stack, cache)
        {[result | acc], cache, circular? or circular_here?}
      end)

    {Enum.reverse(items), cache, circular?}
  end

  defp expand(scalar, _table, _stack, cache), do: {scalar, cache, false}

  defp ref_name(r), do: r |> String.split("/") |> List.last()
end
