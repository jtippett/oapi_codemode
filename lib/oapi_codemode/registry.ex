defmodule OapiCodemode.Registry do
  @moduledoc """
  Binds api names to `{store, ref}` plus per-API config, in ETS. No
  persistence: hosts re-register at boot from wherever their specs live.

  A registration holds no spec bytes of its own — the one exception being
  the private store below, which is a store the registry *is*, not bytes a
  registration holds. It reads the `OapiCodemode.SpecStore`
  exactly twice, both at registration — `meta/2`, which is where a missing
  `ApiConfig.base_url` falls back to the document's default server and
  where tool descriptions get title and tags, and `index/2`, the slim
  search index — and caches only what every later call needs. Everything
  else (an operation, its schemas) is read from the store per call, against
  the `ref` this registration was built on, so a newer projection of the
  same document cannot change what a running loop sees: a ref is frozen for
  whoever holds it.

  One qualification, and it applies to the private store below and to
  nothing else. That store is one the registry *is*, not one a registration
  merely names, so the registry also frees a projection no live binding
  references any more — on re-registration, and on
  `collect_unreferenced/2`. A run still holding a ref that a concurrent
  re-registration just unbound therefore reads a projection that may be
  gone: its next `describe` or resolve fails cleanly (`:not_found`, surfaced
  as a `describe` error payload or the proxy's `:resolve` phase) rather than
  answering out of the *new* projection. Never a wrong answer, occasionally
  a lost one. A host's own store is never collected, so a ref into it stays
  readable for as long as the host keeps it.

  Rows are `{api_name, {store, ref}, %ApiConfig{}, cache}`, where the cache
  is the index twice over — as `%OperationSummary{}`s for the matcher, and
  pre-encoded as JSON for the sandbox — plus the handful of `meta/2` and
  config values the per-call paths read. `sandbox_meta/1` projects the three
  fields the search hot path wants out of it, rather than copying an index
  of thousands of summaries per tool call.

  The store reads happen in the *caller*, not in the registry process: a
  host registering fifty APIs at boot against a database-backed store
  should not queue fifty round trips behind one mailbox. Only the ETS write
  is a `GenServer.call`, because the table is `:protected`.

  Reads through a registry's *name* never touch the registry process: the
  table carries the same name, so `lookup/2`, `list/1` and `sandbox_meta/1`
  are plain ETS reads that cannot queue behind a registration. A registry
  addressed by pid (`name: nil`, the per-test and per-tenant shape) has no
  name to find its table by, and pays one `GenServer.call` for it.

  A registry that is not running reads as an empty one, by name or by pid:
  `{:error, :unknown_api}` and `[]`. A host's readers usually outlive its
  registry at shutdown and across a restart, and "nothing is registered" is
  both true then and an answer they already handle; an exit would take the
  reader down with the registry. Writes (`register/4`) still exit, because a
  registration that went nowhere is a bug.

  A registry lives no longer than the process that called `start_link/1`,
  however that process ends. A link alone would let a registry outlive an
  owner that exits normally, and a host that starts one per run would then
  keep every run's table. Start a registry meant to last under a supervisor.
  """

  use GenServer

  alias OapiCodemode.{ApiConfig, Ingest, SpecStore}
  alias OapiCodemode.SpecStore.{ETS, Meta, OperationSummary}

  defmodule Entry do
    @moduledoc """
    One registration as the proxy and the tool layer read it: where the
    spec lives (`store` and the projection `ref`), the host's `config`, and
    `cache` — the registration-time cache described in
    `OapiCodemode.Registry`.
    """

    @enforce_keys [:store, :ref, :config, :cache]
    defstruct [:store, :ref, :config, :cache]

    @type t :: %__MODULE__{
            store: SpecStore.store(),
            ref: SpecStore.ref(),
            config: ApiConfig.t(),
            cache: map()
          }
  end

  # The slim index is spliced verbatim into the one JSON object the sandbox
  # parses, so an index this big is not a spec we can search — refuse it at
  # registration rather than at the first tool call.
  @max_index_bytes 8 * 1024 * 1024

  @table_opts [:set, :protected, read_concurrency: true]

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, {name, self()}, gen_opts)
  end

  # The api name is used verbatim as a JS identifier inside the sandbox:
  # `apis.<name>.request()`, `specs.<name>`, `context.<name>`. `$` is legal
  # in a JS identifier but pointless here, so keep the alphabet boring.
  @api_name_re ~r/^[A-Za-z_][A-Za-z0-9_]*$/

  @doc """
  Register the spec at `{store, ref}` under `api_name`.

  `api_name` must be a valid JS identifier — it becomes a property name on
  the sandbox globals. Refusals:

    * `{:error, {:invalid_api_name, name}}` — not a JS identifier.
    * `{:error, {:invalid_idempotency_header, name}}` —
      `auto_idempotency_header` is not a usable header name (empty,
      non-binary, or one of the reserved names the library and credential
      layer own).
    * `{:error, {:unknown_decomposer_version, version}}` — the `ref` names
      a projection this library did not derive. Fail closed: mid-deploy,
      the node running the old decomposer must not read a projection built
      by the new one as if it understood it.
    * `{:error, :no_base_url}` — neither the config nor the document
      supplies a server URL.
    * `{:error, :index_too_large}` — the search index alone exceeds
      #{div(@max_index_bytes, 1024 * 1024)} MB.
    * `{:error, {:index_bytes_mismatch, spliced, measured}}` — the index
      the store handed back does not encode to the `index_bytes` its own
      `meta/2` reported. The two numbers are the same bytes measured at
      either end of the store, so a disagreement means the store is not
      returning the index it was given, and the cap above would be
      guarding a number nobody sees.

  Store errors (`{:error, :not_found}` for a vanished projection, anything
  else the implementation raises as a tuple) pass through unread.
  """
  @spec register(
          GenServer.server(),
          String.t(),
          {SpecStore.store(), SpecStore.ref()},
          ApiConfig.t()
        ) ::
          :ok | {:error, term()}
  def register(server, api_name, {store, ref}, %ApiConfig{} = config) do
    with :ok <- check_api_name(api_name),
         :ok <- check_idempotency_header(config.auto_idempotency_header),
         :ok <- check_decomposer_version(ref),
         {:ok, meta} <- SpecStore.meta(store, ref),
         {:ok, base_url} <- base_url(config, meta),
         :ok <- check_index_bytes(meta),
         {:ok, summaries} <- SpecStore.index(store, ref),
         {:ok, index_json} <- index_json(summaries, meta) do
      config = %{
        config
        | base_url: base_url,
          auto_idempotency_header: downcase_or_nil(config.auto_idempotency_header)
      }

      GenServer.call(
        server,
        {:register, api_name, {store, ref}, config, cache(meta, config, summaries, index_json)}
      )
    end
  end

  @doc """
  The library-private store `OapiCodemode.ingest_and_register/4` puts into.

  One ETS store per registry, created on first use and owned by the
  registry process, so a host with one small spec and no store of its own
  keeps its one-call registration: ingest, put, register. Hosts that have a
  store of their own never touch it.

  > #### This handle is collectible {: .warning}
  >
  > The registry frees projections in this store that no live binding
  > references (see the moduledoc). A ref held anywhere the registry cannot
  > see it — `put` directly and kept by the caller, registered into a
  > *second* registry, held across a re-registration of the name it was
  > bound to — can therefore start answering `{:error, :not_found}`. A host
  > that needs a store with a retention policy of its own should make one
  > (`OapiCodemode.SpecStore.ETS.new/0`) rather than borrow this one.
  """
  @spec private_store(GenServer.server()) :: SpecStore.store()
  def private_store(server), do: GenServer.call(server, :private_store)

  @doc """
  Frees `ref` in the private store if no live binding references it.

  For the one caller that can strand a projection: a
  `OapiCodemode.ingest_and_register/4` whose `put` landed and whose
  registration was then refused. The put wrote a whole projection nothing
  will ever name, and without this it would sit in the table for the life of
  the registry.

  The check and the delete both run in the registry process, so a
  registration racing this call either lands first — and its binding is seen,
  and nothing is freed — or lands after, on a ref this call has already
  decided about. A ref in any other store, or a ref some name still binds, is
  left alone.
  """
  @spec collect_unreferenced(GenServer.server(), SpecStore.ref()) :: :ok
  def collect_unreferenced(server, ref), do: GenServer.call(server, {:collect_unreferenced, ref})

  defp check_api_name(name) do
    if is_binary(name) and Regex.match?(@api_name_re, name),
      do: :ok,
      else: {:error, {:invalid_api_name, name}}
  end

  # A reserved header (authorization, content-type, ...) as the idempotency
  # header would collide with credential attach or the body encoder.
  defp check_idempotency_header(nil), do: :ok

  defp check_idempotency_header(name) when is_binary(name) and name != "" do
    if OapiCodemode.Proxy.reserved_header?(String.downcase(name)),
      do: {:error, {:invalid_idempotency_header, name}},
      else: :ok
  end

  defp check_idempotency_header(name), do: {:error, {:invalid_idempotency_header, name}}

  defp check_decomposer_version({_spec_id, version}) do
    if version == Ingest.decomposer_version(),
      do: :ok,
      else: {:error, {:unknown_decomposer_version, version}}
  end

  defp base_url(config, %Meta{} = meta) do
    case config.base_url || meta.default_base_url do
      nil -> {:error, :no_base_url}
      base_url -> {:ok, base_url}
    end
  end

  defp check_index_bytes(%Meta{index_bytes: bytes}) when bytes > @max_index_bytes,
    do: {:error, :index_too_large}

  defp check_index_bytes(_meta), do: :ok

  # `Ingest.index_entry/1` (through `OperationSummary.index_entry/1`) is the
  # one definition of an index entry, so these bytes are the bytes
  # `index_bytes` measured at decompose time. Asserting it holds is the
  # single-sourcing invariant: it is what makes the cap above a cap on what
  # actually reaches the sandbox.
  defp index_json(summaries, %Meta{} = meta) do
    json = summaries |> Enum.map(&OperationSummary.index_entry/1) |> Jason.encode!()

    if byte_size(json) == meta.index_bytes,
      do: {:ok, json},
      else: {:error, {:index_bytes_mismatch, byte_size(json), meta.index_bytes}}
  end

  defp cache(%Meta{} = meta, %ApiConfig{} = config, summaries, index_json) do
    %{
      index_json: index_json,
      summaries: summaries,
      title: meta.title,
      tags: meta.tags,
      security_schemes: meta.security_schemes,
      sandbox_globals: config.sandbox_globals,
      auto_idempotency_header: config.auto_idempotency_header
    }
  end

  @spec lookup(GenServer.server(), String.t()) :: {:ok, Entry.t()} | {:error, :unknown_api}
  def lookup(server, api_name) do
    case read(server, &:ets.lookup(&1, api_name)) do
      [row] -> {:ok, entry(row)}
      [] -> {:error, :unknown_api}
    end
  end

  @spec list(GenServer.server()) :: [{String.t(), Entry.t()}]
  def list(server) do
    server
    |> read(&:ets.tab2list/1)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {name, _store_ref, _config, _cache} = row -> {name, entry(row)} end)
  end

  defp entry({_name, {store, ref}, config, cache}),
    do: %Entry{store: store, ref: ref, config: config, cache: cache}

  @doc """
  Projected read for the per-call hot paths (I3): each API's slim search
  index pre-encoded to JSON at registration — a refc binary, so reads share
  it rather than copy it — plus its model-visible `sandbox_globals`. Sorted
  by API name.

  Unlike `list/1` this reads three fields out of the cached map instead of
  the map itself, so a tool call does not copy an index of thousands of
  `%OperationSummary{}`s out of ETS to splice one binary.
  """
  @spec sandbox_meta(GenServer.server()) :: [
          {String.t(),
           %{
             index_json: String.t(),
             sandbox_globals: map(),
             auto_idempotency_header: String.t() | nil
           }}
        ]
  def sandbox_meta(server) do
    server
    |> read(
      &:ets.select(&1, [
        {{:"$1", :_, :_, :"$2"}, [],
         [
           {{:"$1", {:map_get, :index_json, :"$2"}, {:map_get, :sandbox_globals, :"$2"},
             {:map_get, :auto_idempotency_header, :"$2"}}}
         ]}
      ])
    )
    |> Enum.sort()
    |> Enum.map(fn {name, index_json, sandbox_globals, auto_idempotency_header} ->
      {name,
       %{
         index_json: index_json,
         sandbox_globals: sandbox_globals,
         auto_idempotency_header: auto_idempotency_header
       }}
    end)
  end

  # Every read goes through here, so "not running reads as empty" is decided
  # once. The table can vanish between any check and the read, so the read
  # itself is what is caught: `ArgumentError` is ETS's only word for a table
  # that is not there. `nil` and `:undefined` are atoms that name nothing.
  defp read(name, fun) when is_atom(name) and name not in [nil, :undefined] do
    fun.(name)
  rescue
    ArgumentError -> []
  end

  defp read(server, fun) do
    fun.(GenServer.call(server, :table))
  rescue
    ArgumentError -> []
  catch
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal, :shutdown] -> []
  end

  @impl true
  def init({name, owner}) do
    Process.monitor(owner)
    {:ok, %{table: new_table(name), private_store: nil, owner: owner}}
  end

  defp new_table(name) when is_atom(name) and not is_nil(name),
    do: :ets.new(name, [:named_table | @table_opts])

  defp new_table(_unnamed_or_via), do: :ets.new(:oapi_codemode_registry, @table_opts)

  @impl true
  def handle_call({:register, name, store_ref, config, cache}, _from, state) do
    superseded = :ets.lookup(state.table, name)
    :ets.insert(state.table, {name, store_ref, config, cache})
    collect(state, superseded)
    {:reply, :ok, state}
  end

  def handle_call(:table, _from, state), do: {:reply, state.table, state}

  def handle_call(:private_store, _from, state) do
    store = state.private_store || {ETS, ETS.new()}
    {:reply, store, %{state | private_store: store}}
  end

  # I4: the orphan case. A `put` into the private store that no registration
  # ever bound — `ingest_and_register/4` refused at `register/4` — leaves a
  # projection nothing names. Freeing it has to happen here rather than in
  # the caller, so that a registration of the same ref racing the refusal is
  # either already visible in the table or not yet attempted.
  def handle_call({:collect_unreferenced, ref}, _from, state) do
    if store = state.private_store, do: collect_binding(state, {store, ref})
    {:reply, :ok, state}
  end

  # The link has already taken the registry down for any other ending; this is
  # the normal exit a link does not carry.
  @impl true
  def handle_info({:DOWN, _ref, :process, owner, _reason}, %{owner: owner} = state),
    do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  # The private store is the one store whose lifetime the registry owns, so
  # it is the one store the registry may collect. Re-registering an api name
  # through `ingest_and_register/4` supersedes the projection that name held;
  # without this, every re-registration of an edited spec left a whole
  # projection of the previous one in the table for the life of the process.
  #
  # Only after the new row is in: a registration that fails never reaches
  # here, so a live projection is never freed on a refusal. And only when no
  # other name still reads it — two APIs may be registered from the same
  # document, which is the same ref.
  defp collect(state, [{_name, binding, _config, _cache}]), do: collect_binding(state, binding)
  defp collect(_state, []), do: :ok

  defp collect_binding(state, {store, ref} = binding) do
    if store == state.private_store and not referenced?(state, binding) do
      {ETS, handle} = store
      ETS.delete_projection(handle, ref)
    end

    :ok
  end

  # One row per api name, so this is a handful of tuples — cheaper to read
  # and to reason about than a match spec around a nested literal binding.
  defp referenced?(state, binding) do
    state.table
    |> :ets.tab2list()
    |> Enum.any?(fn {_name, other, _config, _cache} -> other == binding end)
  end

  defp downcase_or_nil(nil), do: nil
  defp downcase_or_nil(name), do: String.downcase(name)
end
