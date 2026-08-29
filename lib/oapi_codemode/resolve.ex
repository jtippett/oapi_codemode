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
  store for a whole layer at a time: the component `$ref`s of a layer are
  one `SpecStore.components/3` call — or one per lexical chunk of them, see
  "The budget" — so a section costs two or three round trips no matter how
  many refs it names. Each answer is scanned
  for the refs *it* names, and that is the next layer, until a layer holds
  nothing new. Sections are fetched one after another — parameters, then the
  request body, then responses — sharing one table, so a ref two sections
  name is fetched once. The result is a table from ref string to outcome,
  which the second pass reads instead of the store.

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

  `max_bytes:` bounds the *resolved* bytes: the encoded size (as
  `Jason`-encoded bytes) of each target the store hands back, summed across
  the whole operation. A ref that appears five times is fetched, charged and
  expanded once. When a target does not fit in what is left, that ref becomes
  `%{"$truncated" => true}` and nothing under it is fetched; smaller refs
  later in the same layer still resolve if they fit.

  Charging order is deterministic, and deliberately so: sections are charged
  in order — parameters, then the request body, then responses — and within a
  section refs are taken in lexical order within each breadth-first layer.
  That gives the property the two modes are read against: **`:request`'s
  charging sequence is a strict prefix of `:describe`'s**, so under the same
  budget the two modes' `parameters` and `request_body` are identical, and
  responses can only ever be truncated *after* them. A read that asks for
  more can therefore never get less of what a request needs.

  It bounds fetch volume too, not just output. A layer's components are
  fetched in lexical chunks, and once the budget is spent no further chunk is
  asked for — so a 1-byte budget cannot drag a 20 MB layer out of the store
  to refuse it. One over-budget component may still be fetched before it is
  refused: the store is asked for a chunk, and only the answer says how big
  it was.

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

  `request_body` is `%{"required", "content_type", "schema"}` or nil, whatever
  shape the document wrote. The stored node is the document's own
  (`%OapiCodemode.Operation{}`), so every body — inline, a Reference Object,
  a Reference Object standing in for the `content` map or for one media
  object — is resolved here and *then* put through
  `OapiCodemode.Ingest.Normalize.extract_body/1`. One order, one
  implementation: bodies that mean the same thing arrive the same by
  construction rather than by two code paths agreeing.

  ## Errors

  `SpecStore.operation/3` is read first and its `{:error, :not_found}` is
  returned as-is: an unknown operation id, or a ref whose projection has
  vanished, is a hard error. Degrading it into an operation full of
  `$unresolved` markers would hand a caller something that looks like a
  document with bad refs, and the difference matters — one is the tenant's
  spec, the other is our storage. Store errors from `components/3` and
  `pointer/4` propagate for the same reason; only `:not_found` and
  `:too_large`, which *are* statements about the document, become markers.

  ## Known divergences from `Deref`

  Two, both on documents `Deref` handled worse:

    * `pointer/4` walks arrays (RFC 6901), which `Deref`'s maps-only walk
      never did, so a ref like `#/x-shared/1/schema` resolves here and was
      `$unresolved` before. More resolution, never less.
    * Path Item `$ref`s are resolved at decompose time, and by different
      rules: `Ingest.resolve_path_items/1` *merges* the ref node's siblings
      over the target (OpenAPI 3.1 lets `summary`/`description` sit beside
      the `$ref`) and bounds its walk by hop count, where `Deref` *replaces*
      the node with the target, dropping siblings, and detects cycles with a
      visited set. So a path item written as a `$ref` with siblings can yield
      different operations on the two paths — 3.1's rules on the store path,
      3.0's on the old one — and a cyclic path-item chain ends up
      `$unresolved` rather than `$circular`. Nothing to fix here: the refs
      that decide which operations exist cannot be a read-time question.

  One thing both paths now do differently from the pipeline they replace, and
  therefore diverge from together: `extract_body/1` declines to name a media
  type when `content`'s keys are not media types, which happens only when a
  Reference Object stood where the map of media types belongs — a thing
  OpenAPI forbids. Extraction used to report the resolved target's own first
  key (`"content"`, `"schema"`) as the `Content-Type`; `nil` is better than a
  header the document never wrote.
  """

  alias OapiCodemode.{Ingest, Operation, Pointer, SpecStore}
  alias OapiCodemode.Ingest.Normalize

  @component_kinds Ingest.component_kinds()

  # How many component refs one `SpecStore.components/3` call may ask for.
  # Large enough that an ordinary layer is still one round trip, small enough
  # that a budget too small to spend cannot drag a whole layer out of the
  # store first: chunks are taken in lexical order and stop when the budget
  # does.
  @components_per_fetch 32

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

  # The sections to resolve, in the order both passes take them. A keyword
  # list rather than a map: the fetch pass charges section by section and the
  # substitute pass shares one expansion cache across sections, so the order
  # is part of the answer — and `:describe`'s list starting with `:request`'s
  # is what makes one mode's spending a prefix of the other's.
  defp sections(%Operation{} = op, :request),
    do: [parameters: op.parameters, request_body: op.request_body]

  defp sections(%Operation{} = op, :describe),
    do: sections(op, :request) ++ [responses: op.responses]

  ## Fetch pass: section by section, breadth-first, one bulk read per chunk

  @spec fetch(SpecStore.store(), SpecStore.ref(), keyword(), budget()) ::
          {:ok, table()} | {:error, term()}
  defp fetch(store, ref, sections, budget) do
    # One section at a time, each to fixpoint, threading the table and the
    # spend. That order is the contract: `:request` fetches the same sections
    # in the same order as `:describe` and stops earlier, so its charging
    # sequence is a strict prefix and the two modes cannot disagree about
    # parameters or the request body. Sharing the table also means a ref two
    # sections name is fetched and charged once, by the first of them.
    sections
    |> Enum.reduce_while({:ok, %{}, 0}, fn {_field, value}, {:ok, table, spent} ->
      case layers(store, ref, collect_refs(value), table, spent, budget) do
        {:ok, table, spent} -> {:cont, {:ok, table, spent}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, table, _spent} -> {:ok, table}
      {:error, reason} -> {:error, reason}
    end
  end

  defp layers(store, ref, frontier, table, spent, budget) do
    case frontier |> Enum.uniq() |> Enum.reject(&Map.has_key?(table, &1)) |> Enum.sort() do
      [] ->
        {:ok, table, spent}

      layer ->
        with {:ok, table, spent, next} <- chunked(store, ref, layer, table, spent, budget) do
          layers(store, ref, next, table, spent, budget)
        end
    end
  end

  # A layer in lexical chunks: one component read per chunk, and the chunk's
  # refs charged before the next chunk is asked for. A chunk reached with
  # nothing left to spend is never fetched — every ref in it is `$truncated`,
  # which is what it would have become after the fetch anyway.
  defp chunked(store, ref, layer, table, spent, budget) do
    layer
    |> Enum.chunk_every(@components_per_fetch)
    |> Enum.reduce_while({:ok, table, spent, []}, fn chunk, {:ok, _, _, _} = acc ->
      case fetch_chunk(store, ref, chunk, acc, budget) do
        {:error, reason} -> {:halt, {:error, reason}}
        acc -> {:cont, acc}
      end
    end)
  end

  defp fetch_chunk(store, ref, chunk, {:ok, table, spent, next} = acc, budget) do
    if exhausted?(spent, budget) do
      {:ok, Enum.reduce(chunk, table, &Map.put(&2, &1, :truncated)), spent, next}
    else
      with {:ok, fetched} <- bulk_components(store, ref, chunk) do
        resolve_chunk(store, ref, chunk, fetched, acc, budget)
      end
    end
  end

  # The one component read for this chunk. Skipped entirely when the chunk
  # holds no component refs, so a chunk of pointers costs no round trip.
  defp bulk_components(store, ref, chunk) do
    case chunk |> Enum.flat_map(&component_keys/1) |> Enum.uniq() do
      [] -> {:ok, %{}}
      keys -> SpecStore.components(store, ref, keys)
    end
  end

  defp resolve_chunk(store, ref, chunk, fetched, acc, budget) do
    Enum.reduce_while(chunk, acc, fn r, {:ok, table, spent, next} ->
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
        pointer(store, ref, r, spent, budget)
    end
  end

  # Not a same-document pointer: external, and nothing here can fetch it.
  defp lookup(_store, _ref, _external, _fetched, spent, _budget), do: {:unresolved, spent}

  # The slow path, and the one read that is charged before it happens as well
  # as after: with nothing left to spend there is no size of target that could
  # fit, so the store is not asked.
  defp pointer(store, ref, r, spent, budget) do
    case remaining(spent, budget) do
      0 ->
        {:truncated, spent}

      remaining ->
        case SpecStore.pointer(store, ref, r, remaining) do
          {:ok, value} -> charge(value, spent, budget)
          {:error, :not_found} -> {:unresolved, spent}
          {:error, :too_large} -> {:truncated, spent}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp charge(value, spent, :infinity), do: {{:ok, value}, spent}

  defp charge(value, spent, budget) do
    size = encoded_size(value)
    if spent + size <= budget, do: {{:ok, value}, spent + size}, else: {:truncated, spent}
  end

  defp exhausted?(_spent, :infinity), do: false
  defp exhausted?(spent, budget), do: spent >= budget

  # An unbounded resolve passes `:infinity` through rather than name a byte
  # count of its own: a store bounds what it hands back, and inventing a
  # ceiling here would refuse a legitimate target for a number nobody chose.
  defp remaining(_spent, :infinity), do: :infinity
  defp remaining(spent, budget), do: max(budget - spent, 0)

  defp encoded_size(term), do: term |> Jason.encode_to_iodata!() |> IO.iodata_length()

  defp component_keys(r) do
    case component_key(r) do
      {:ok, key} -> [key]
      :error -> []
    end
  end

  # `Pointer.unescape/1` has no legal input to do anything with: OpenAPI
  # restricts component names to `^[a-zA-Z0-9._-]+$`, so neither `~` nor `/`
  # can appear in one and no conformant document produces an escaped name
  # here. It is called anyway because the alternative is asserting that,
  # which would leave a document that breaks the rule silently asking for
  # the wrong component name — and because the escaping rules live in
  # `Pointer`, not in each of its readers.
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
      # The stored node with its refs followed, then the media-type choice —
      # in that order, for every body the document could have written. See
      # "What comes back".
      request_body: Normalize.extract_body(resolved.request_body)
    }

    case mode do
      :request -> base
      :describe -> Map.put(base, :responses, resolved.responses)
    end
  end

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
