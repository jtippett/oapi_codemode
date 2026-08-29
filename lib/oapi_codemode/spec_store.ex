defmodule OapiCodemode.SpecStore do
  @moduledoc """
  The seam between the library and wherever specs actually live.

  The library stops owning "the spec" as an in-memory blob: it holds a
  `store` — `{module, handle}` — and a `ref` naming one *projection* of one
  document, and reads the pieces it needs when it needs them. `handle` is
  whatever the implementation wants to be handed back (an ETS table, an
  Ecto repo), so a store is a value that can be put in a registry entry.

  Every read names its projection. `ref` is `{spec_id, decomposer_version}`:
  a registry built while `OapiCodemode.Ingest.decomposer_version/0` was N
  keeps reading version N for its lifetime, even after a deploy whose
  decomposer derives something different from the same evidence. Stores are
  therefore append-only in the version dimension — a new version is a new
  projection alongside the old, never a mutation of it.

  Nothing referenced is inlined by a store. `operation/3` hands back payload
  `$ref`s exactly as the document wrote them; resolving them is read-time
  work done against `components/3` (bulk, for the stored component kinds)
  and `pointer/4` (the slow path, for same-document pointers that are not
  components — into `paths`, `examples`, anywhere `$ref` may legally point).
  Both are bounded: `pointer/4` takes a byte budget — `Jason`-encoded bytes,
  or `:infinity` — and answers `{:error, :too_large}` rather than allocating
  an oversized target.

  Two implementations: `OapiCodemode.SpecStore.ETS` here, and
  `Gentility.Integrations.SpecStore.Ecto` downstream. Both are held to
  `OapiCodemode.SpecStoreCase`, the conformance suite shipped in `lib/`.

  The module-level functions mirror the callbacks one for one and take the
  `{module, handle}` tuple, so callers hold a store and call
  `SpecStore.index(store, ref)` instead of unpacking tuples at every site.
  """

  alias OapiCodemode.{Decomposed, Ingest, Operation}

  defmodule Meta do
    @moduledoc """
    What the registry needs to know about a spec at registration time, and
    nothing else: one read, then no spec bytes are held.

    `title` and `tags` end up in tool descriptions, `default_base_url` is
    the fallback when an `ApiConfig` names no base URL, `security_schemes`
    and `security` are what the proxy selects a credential with, and
    `index_bytes` is the encoded size of the slim search index — measured
    at decompose time so the registry's cap is enforced against the bytes
    that will actually be spliced into the sandbox.
    """

    @enforce_keys [:operation_count, :index_bytes]
    defstruct [
      :title,
      :default_base_url,
      :operation_count,
      :index_bytes,
      :security,
      tags: [],
      security_schemes: %{}
    ]

    @type t :: %__MODULE__{
            title: String.t() | nil,
            default_base_url: String.t() | nil,
            operation_count: non_neg_integer(),
            index_bytes: non_neg_integer(),
            security: list() | nil,
            tags: [String.t()],
            security_schemes: map()
          }

    @doc """
    The `%Meta{}` a store should answer with for a freshly `put` document.

    Here so that "the default base URL is the first server the document
    declares" is written once, rather than once per store.
    """
    @spec from_decomposed(Decomposed.t()) :: t()
    def from_decomposed(%Decomposed{spec: spec, projection: projection}) do
      %__MODULE__{
        title: spec.title,
        default_base_url: default_base_url(spec.servers),
        operation_count: projection.operation_count,
        index_bytes: projection.index_bytes,
        security: spec.security,
        tags: projection.tags,
        security_schemes: projection.security_schemes
      }
    end

    @doc "The document's default base URL: the first server it declares."
    @spec default_base_url([map()]) :: String.t() | nil
    def default_base_url([%{"url" => url} | _]) when is_binary(url), do: url
    def default_base_url(_servers), do: nil
  end

  defmodule OperationSummary do
    @moduledoc """
    One entry of the slim search index, in struct form.

    This is the whole of what `search_apis` puts in the sandbox for an
    operation (~1 KB): enough to find it and to see what it takes, never
    its schemas. `param_index` is the `{name, in, required}` identity of
    each parameter, resolved at decompose time so the index costs no ref
    walking — and already filtered there, so a store persists it and hands
    it back rather than deciding anything about it (a parameter whose
    identity could not be resolved has no entry; see
    `OapiCodemode.Operation`).

    The JSON shape is `OapiCodemode.Ingest.index_entry/1`'s and is not
    restated here: `from_operation/1` goes through it, and `index_entry/1`
    inverts the same key table. That keeps the `index_bytes` measured at
    ingest equal to the bytes a store's index is later encoded to.

    `segments` is the exception: it is `path` parsed into literals and
    `{:param, name}` holes, derived here rather than stored or encoded,
    because `OapiCodemode.Proxy.Matcher` binds an intercepted path against
    it on every request and re-splitting the whole index per request would
    be the same work over and over. Deriving it in the two constructors
    means every store's index carries it without persisting a second
    spelling of `path`, and `index_entry/1` leaves it out — the sandbox
    reads paths, not our match shape.
    """

    alias OapiCodemode.Ingest.Normalize

    @enforce_keys [:id, :method, :path, :segments]
    defstruct [:id, :method, :path, :segments, :summary, tags: [], param_index: []]

    @type t :: %__MODULE__{
            id: String.t(),
            method: String.t(),
            path: String.t(),
            segments: [String.t() | {:param, String.t()}],
            summary: String.t() | nil,
            tags: [String.t()],
            param_index: [map()]
          }

    # struct field <-> index-entry key. The only place the two vocabularies
    # meet; `Ingest.index_entry/1` owns the keys themselves.
    @keys [
      id: "id",
      method: "method",
      path: "path",
      summary: "summary",
      tags: "tags",
      param_index: "params"
    ]

    @doc "Summarises an operation, through `OapiCodemode.Ingest.index_entry/1`."
    @spec from_operation(Operation.t()) :: t()
    def from_operation(%Operation{} = operation) do
      operation |> Ingest.index_entry() |> from_index_entry()
    end

    @doc "Reads a summary out of an `OapiCodemode.Ingest.index_entry/1` map."
    @spec from_index_entry(map()) :: t()
    def from_index_entry(entry) when is_map(entry) do
      fields = Enum.map(@keys, fn {field, key} -> {field, Map.fetch!(entry, key)} end)
      struct!(__MODULE__, [{:segments, Normalize.parse_segments(entry["path"])} | fields])
    end

    @doc "The index-entry map for this summary — what gets spliced into the sandbox."
    @spec index_entry(t()) :: map()
    def index_entry(%__MODULE__{} = summary) do
      Map.new(@keys, fn {field, key} -> {key, Map.fetch!(summary, field)} end)
    end
  end

  @typedoc "An implementation plus whatever it wants handed back on every call."
  @type store :: {module(), handle()}

  @typedoc "Opaque to the library: an ETS table, an `Ecto.Repo`, a connection."
  @type handle :: term()

  @typedoc "A store's identifier for one document (one canonical byte string)."
  @type spec_id :: term()

  @typedoc "One projection of one document — every read names the version it wants."
  @type ref :: {spec_id(), pos_integer()}

  @typedoc """
  A read's answer.

  `:not_found` is the one error every store must speak, and the only one the
  library branches on — an unknown ref, an unknown operation id, a pointer
  that names nothing. `pointer/4` adds `:too_large`. Anything else is the
  store's own trouble (a dead connection, a timeout), passed up unread.
  """
  @type result(t) :: {:ok, t} | {:error, :not_found | term()}

  @typedoc "A component's `{kind, name}` address, e.g. `{\"schemas\", \"Pet\"}`."
  @type component_key :: {String.t(), String.t()}

  @typedoc "Decoded JSON, as stored."
  @type json :: term()

  @doc """
  Persists a decomposed document and returns the ref for its projection.

  Content-addressed and idempotent: `%Decomposed{}` carries the canonical
  bytes and their hash, so putting a document a store already holds returns
  the existing ref. A `%Decomposed{}` whose `decomposer_version` the store
  has no projection for is stored *alongside* the versions it has — refs
  handed out earlier keep reading what they always read.
  """
  @callback put(handle(), Decomposed.t()) :: {:ok, ref()} | {:error, term()}

  @doc "What the registry reads once, at registration."
  @callback meta(handle(), ref()) :: result(Meta.t())

  @doc """
  The slim search index: every operation, no schemas.

  In document order — the order `%Decomposed{}` carries its operations in,
  which `OapiCodemode.Ingest` derives from the document itself (paths in
  lexical order, methods in a fixed order within a path). A store persists
  that order and hands it back; it does not impose one of its own. Search
  results and `search_apis` listings are read in it, so an implementation
  that returns rows in whatever order the storage engine felt like — a
  `SELECT` with no `ORDER BY` — is not conformant.
  """
  @callback index(handle(), ref()) :: result([OperationSummary.t()])

  @doc "One operation, payload `$ref`s preserved exactly as the document wrote them."
  @callback operation(handle(), ref(), op_id :: String.t()) :: result(Operation.t())

  @doc """
  Bulk component fetch: one call per breadth-first level of a resolve.

  Names the store does not hold are simply absent from the map — a
  dangling `$ref` is the resolver's `$unresolved` marker, not an error.
  """
  @callback components(handle(), ref(), [component_key()]) :: result(%{component_key() => json()})

  @doc """
  Any same-document `"#/..."` pointer, served from the canonical document.

  The slow path, for refs that are not stored components. The returned term
  is bounded: a target whose encoded size exceeds `max_bytes` comes back
  `{:error, :too_large}`, which the resolver turns into `$truncated`.
  `:infinity` asks for the target whatever its size — an unbounded resolve
  names no ceiling of its own rather than invent one.

  The measure is **`Jason`-encoded bytes**, the same measure
  `OapiCodemode.Ingest` caps a stored node by and `OapiCodemode.Resolve`
  charges a budget in, so a resolve's arithmetic and a store's refusals agree.
  A store may be **stricter** — refuse a target this measure would have
  allowed, because its own encoding is fatter or because it bounds the read
  before allocating — but never more lenient: a caller's budget is the one
  number keeping a 20 MB schema out of a sandbox, and a store that stretches
  it silently breaks that promise.
  """
  @callback pointer(
              handle(),
              ref(),
              pointer :: String.t(),
              max_bytes :: non_neg_integer() | :infinity
            ) :: result(json())

  @doc "See `c:put/2`."
  @spec put(store(), Decomposed.t()) :: {:ok, ref()} | {:error, term()}
  def put({module, handle}, %Decomposed{} = decomposed), do: module.put(handle, decomposed)

  @doc "See `c:meta/2`."
  @spec meta(store(), ref()) :: result(Meta.t())
  def meta({module, handle}, ref), do: module.meta(handle, ref)

  @doc "See `c:index/2`."
  @spec index(store(), ref()) :: result([OperationSummary.t()])
  def index({module, handle}, ref), do: module.index(handle, ref)

  @doc "See `c:operation/3`."
  @spec operation(store(), ref(), String.t()) :: result(Operation.t())
  def operation({module, handle}, ref, op_id), do: module.operation(handle, ref, op_id)

  @doc "See `c:components/3`."
  @spec components(store(), ref(), [component_key()]) :: result(%{component_key() => json()})
  def components({module, handle}, ref, keys), do: module.components(handle, ref, keys)

  @doc "See `c:pointer/4`."
  @spec pointer(store(), ref(), String.t(), non_neg_integer() | :infinity) :: result(json())
  def pointer({module, handle}, ref, pointer, max_bytes),
    do: module.pointer(handle, ref, pointer, max_bytes)
end
