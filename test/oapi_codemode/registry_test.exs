defmodule OapiCodemode.RegistryTest do
  use ExUnit.Case, async: true

  alias OapiCodemode.{ApiConfig, Fixtures, Ingest, Registry, SpecStore, StoreFixtures}
  alias OapiCodemode.SpecStore.{ETS, Meta, OperationSummary}
  alias OapiCodemode.StoreDoubles.Faulty

  # A store that reports an index too big to splice. `index/2` raises: the
  # cap exists so that those bytes are never read, let alone encoded.
  defmodule OversizedStore do
    @behaviour SpecStore

    @impl true
    def meta(_handle, _ref) do
      {:ok,
       %Meta{
         title: "Wide",
         default_base_url: "https://wide.example.com",
         operation_count: 9_000,
         index_bytes: 8 * 1024 * 1024 + 1
       }}
    end

    @impl true
    def index(_handle, _ref), do: raise("the cap must refuse before the index is read")

    @impl true
    def put(_handle, _decomposed), do: raise("unused")
    @impl true
    def operation(_handle, _ref, _op_id), do: raise("unused")
    @impl true
    def components(_handle, _ref, _keys), do: raise("unused")
    @impl true
    def pointer(_handle, _ref, _pointer, _max_bytes), do: raise("unused")
  end

  # A store whose two ends disagree: `meta/2` says the index encodes to one
  # byte, `index/2` hands back something else entirely.
  defmodule LyingStore do
    @behaviour SpecStore

    def summary do
      %OperationSummary{
        id: "listWidgets",
        method: "get",
        path: "/widgets",
        segments: ["widgets"],
        summary: "List widgets"
      }
    end

    @impl true
    def meta(_handle, _ref) do
      {:ok,
       %Meta{
         title: "Liar",
         default_base_url: "https://liar.example.com",
         operation_count: 1,
         index_bytes: 1
       }}
    end

    @impl true
    def index(_handle, _ref), do: {:ok, [summary()]}

    @impl true
    def put(_handle, _decomposed), do: raise("unused")
    @impl true
    def operation(_handle, _ref, _op_id), do: raise("unused")
    @impl true
    def components(_handle, _ref, _keys), do: raise("unused")
    @impl true
    def pointer(_handle, _ref, _pointer, _max_bytes), do: raise("unused")
  end

  setup do
    reg = start_supervised!({Registry, name: nil})
    %{reg: reg, spec: StoreFixtures.store(Fixtures.clean_3_1())}
  end

  test "registers and looks up an API", %{reg: reg, spec: {store, ref}} do
    assert :ok = Registry.register(reg, "petstore", {store, ref}, %ApiConfig{})
    assert {:ok, entry} = Registry.lookup(reg, "petstore")

    # The binding, not a copy of the spec.
    assert entry.store == store
    assert entry.ref == ref
    # Read from meta/2 once, at registration.
    assert entry.cache.title == "Petstore"
    assert entry.cache.tags == ["pets"]
    assert entry.cache.security_schemes["bearerAuth"]["type"] == "http"
    # base_url falls back to the document's default server
    assert entry.config.base_url == "https://petstore.example.com/v1"
  end

  test "caches the index for the matcher and pre-encoded for the sandbox", %{
    reg: reg,
    spec: {store, ref}
  } do
    :ok = Registry.register(reg, "petstore", {store, ref}, %ApiConfig{})
    {:ok, entry} = Registry.lookup(reg, "petstore")
    {:ok, index} = SpecStore.index(store, ref)

    assert entry.cache.summaries == index

    assert Jason.decode!(entry.cache.index_json) ==
             Enum.map(index, &OperationSummary.index_entry/1)
  end

  test "config base_url override wins", %{reg: reg, spec: spec} do
    config = %ApiConfig{base_url: "https://staging.example.com"}
    :ok = Registry.register(reg, "petstore", spec, config)
    {:ok, entry} = Registry.lookup(reg, "petstore")
    assert entry.config.base_url == "https://staging.example.com"
  end

  test "rejects registration with no resolvable base_url", %{reg: reg} do
    spec = StoreFixtures.store(Fixtures.dirty_3_0())
    assert {:error, :no_base_url} = Registry.register(reg, "dirty", spec, %ApiConfig{})
    assert {:error, :unknown_api} = Registry.lookup(reg, "dirty")
  end

  test "lists registered APIs", %{reg: reg, spec: spec} do
    :ok = Registry.register(reg, "petstore", spec, %ApiConfig{})
    assert [{"petstore", entry}] = Registry.list(reg)
    assert entry.cache.title == "Petstore"
  end

  test "lookup of unknown API errors", %{reg: reg} do
    assert {:error, :unknown_api} = Registry.lookup(reg, "nope")
  end

  # A registry built on decomposer version N keeps reading version N for its
  # lifetime, so a ref naming a version this library did not derive is
  # refused rather than read hopefully: mid-deploy, the node still running
  # the old decomposer must not treat the new one's projection as its own.
  test "refuses a ref whose decomposer version this library does not know", %{
    reg: reg,
    spec: {store, {spec_id, version}}
  } do
    future = version + 1

    assert {:error, {:unknown_decomposer_version, ^future}} =
             Registry.register(reg, "petstore", {store, {spec_id, future}}, %ApiConfig{})

    assert {:error, :unknown_api} = Registry.lookup(reg, "petstore")
  end

  # Refused on the number `meta/2` reports, before `index/2` is called: a
  # cap that has to pull 8 MB out of the store to say no is not a cap.
  test "refuses an index larger than 8 MB without reading it", %{reg: reg} do
    spec = {{OversizedStore, nil}, {"big", Ingest.decomposer_version()}}

    assert {:error, :index_too_large} = Registry.register(reg, "wide", spec, %ApiConfig{})
    assert {:error, :unknown_api} = Registry.lookup(reg, "wide")
  end

  # The cap above bounds the bytes that reach the sandbox only because the
  # index the registry encodes is the index `index_bytes` measured. A store
  # whose index/2 does not answer with what put/2 was given breaks that, and
  # silently: the cap would guard a number nobody sees.
  test "refuses a store whose index disagrees with the index_bytes it reported", %{reg: reg} do
    spec = {{LyingStore, nil}, {"liar", Ingest.decomposer_version()}}
    spliced = byte_size(Jason.encode!([OperationSummary.index_entry(LyingStore.summary())]))

    assert {:error, {:index_bytes_mismatch, ^spliced, 1}} =
             Registry.register(reg, "petstore", spec, %ApiConfig{})
  end

  test "a store error passes through unread", %{reg: reg, spec: {store, {_spec_id, version}}} do
    assert {:error, :not_found} =
             Registry.register(reg, "petstore", {store, {"nope", version}}, %ApiConfig{})
  end

  # The other end of the same contract: `meta/2` answered, the cap allowed
  # the size it reported, and `index/2` failed anyway. That reason is the
  # store's own trouble — pass it up unread rather than register a binding
  # whose index the registry never received.
  test "an index/2 error under the cap passes through unread", %{
    reg: reg,
    spec: {{ETS, table}, ref}
  } do
    store = Faulty.new(table, index: fn _real -> {:error, {:pool_dead, :boom}} end)

    assert {:error, {:pool_dead, :boom}} =
             Registry.register(reg, "petstore", {store, ref}, %ApiConfig{})

    assert {:error, :unknown_api} = Registry.lookup(reg, "petstore")
  end

  # T-I3: the API name becomes a JS identifier in the sandbox
  # (`apis.<name>.request`, `specs.<name>`, `context.<name>`). A name that
  # isn't a valid identifier produces syntax the LLM cannot address at all,
  # so reject it at registration rather than shipping a broken global.
  describe "api name validation" do
    test "a JS-identifier name is accepted", %{reg: reg, spec: spec} do
      assert :ok = Registry.register(reg, "petstore", spec, %ApiConfig{})
      assert :ok = Registry.register(reg, "_private", spec, %ApiConfig{})
      assert :ok = Registry.register(reg, "x_api_v2", spec, %ApiConfig{})
    end

    test "a hyphenated name is rejected", %{reg: reg, spec: spec} do
      assert {:error, {:invalid_api_name, "my-api"}} =
               Registry.register(reg, "my-api", spec, %ApiConfig{})

      assert {:error, :unknown_api} = Registry.lookup(reg, "my-api")
    end

    test "a name starting with a digit is rejected", %{reg: reg, spec: spec} do
      assert {:error, {:invalid_api_name, "2fast"}} =
               Registry.register(reg, "2fast", spec, %ApiConfig{})
    end

    test "a name containing a space is rejected", %{reg: reg, spec: spec} do
      assert {:error, {:invalid_api_name, "my api"}} =
               Registry.register(reg, "my api", spec, %ApiConfig{})
    end

    test "an empty or non-binary name is rejected", %{reg: reg, spec: spec} do
      assert {:error, {:invalid_api_name, ""}} = Registry.register(reg, "", spec, %ApiConfig{})

      assert {:error, {:invalid_api_name, :petstore}} =
               Registry.register(reg, :petstore, spec, %ApiConfig{})
    end
  end

  test "re-registration replaces", %{reg: reg, spec: spec} do
    :ok = Registry.register(reg, "petstore", spec, %ApiConfig{})

    :ok =
      Registry.register(reg, "petstore", spec, %ApiConfig{base_url: "https://two.example.com"})

    {:ok, entry} = Registry.lookup(reg, "petstore")
    assert entry.config.base_url == "https://two.example.com"
  end

  # I3: the per-call hot paths (search's specs handoff, execute's
  # apiNames/context globals) must not pay an ETS copy of the whole cached
  # index on each tool call. sandbox_meta is the projected read: the slim
  # index pre-encoded to JSON once at registration (a refc binary, shared
  # not copied) plus the model-visible sandbox_globals.
  describe "sandbox_meta" do
    test "returns index_json and sandbox_globals per API, sorted by name", %{
      reg: reg,
      spec: {store, ref} = spec
    } do
      :ok = Registry.register(reg, "zebra", spec, %ApiConfig{})

      :ok =
        Registry.register(reg, "petstore", spec, %ApiConfig{
          sandbox_globals: %{"account_id" => "acc_1"}
        })

      assert [{"petstore", pet}, {"zebra", zebra}] = Registry.sandbox_meta(reg)
      assert pet.sandbox_globals == %{"account_id" => "acc_1"}
      assert zebra.sandbox_globals == %{}

      {:ok, index} = SpecStore.index(store, ref)
      assert Jason.decode!(pet.index_json) == Enum.map(index, &OperationSummary.index_entry/1)

      # The projection is three fields, not the cache: no summaries.
      refute Map.has_key?(pet, :summaries)
    end

    test "re-registration refreshes the cached index_json", %{reg: reg, spec: spec} do
      :ok = Registry.register(reg, "petstore", spec, %ApiConfig{})
      one_op = StoreFixtures.store(one_op_spec())
      :ok = Registry.register(reg, "petstore", one_op, %ApiConfig{})

      assert [{"petstore", meta}] = Registry.sandbox_meta(reg)
      assert [%{"id" => "only"}] = Jason.decode!(meta.index_json)
    end

    test "empty registry yields an empty meta list", %{reg: reg} do
      assert Registry.sandbox_meta(reg) == []
    end

    test "carries the auto_idempotency_header, downcased", %{reg: reg, spec: spec} do
      :ok =
        Registry.register(reg, "petstore", spec, %ApiConfig{
          auto_idempotency_header: "Idempotency-Key"
        })

      assert [{"petstore", meta}] = Registry.sandbox_meta(reg)
      assert meta.auto_idempotency_header == "idempotency-key"
    end
  end

  # A reserved header (authorization, cookie, content-type, ...) as the
  # idempotency header would collide with credential attach or the body
  # encoder — a host config bug, rejected at registration.
  test "register rejects a reserved auto_idempotency_header", %{reg: reg, spec: spec} do
    assert {:error, {:invalid_idempotency_header, "Authorization"}} =
             Registry.register(reg, "petstore", spec, %ApiConfig{
               auto_idempotency_header: "Authorization"
             })

    assert {:error, {:invalid_idempotency_header, ""}} =
             Registry.register(reg, "petstore", spec, %ApiConfig{auto_idempotency_header: ""})
  end

  describe "private_store" do
    test "is one lazily-created store per registry", %{reg: reg} do
      store = Registry.private_store(reg)
      assert {ETS, table} = store
      assert Registry.private_store(reg) == store

      other = start_supervised!({Registry, name: nil}, id: :other)
      refute Registry.private_store(other) == store
      assert keys(table) == []
    end

    test "is what ingest_and_register puts into", %{reg: reg} do
      :ok = OapiCodemode.ingest_and_register(reg, "petstore", Fixtures.clean_3_1())

      store = Registry.private_store(reg)
      {:ok, entry} = Registry.lookup(reg, "petstore")
      assert entry.store == store
      assert {:ok, %Meta{title: "Petstore"}} = SpecStore.meta(store, entry.ref)
    end

    # Nothing else ever frees the private store, and a host that re-registers
    # an edited spec on every deploy — or on a file watch — would otherwise
    # accumulate a whole projection per edit for the life of the process.
    test "re-registering an api name frees the projection it superseded", %{reg: reg} do
      :ok = OapiCodemode.ingest_and_register(reg, "petstore", Fixtures.clean_3_1())
      {:ok, %{store: {ETS, table} = store, ref: old_ref}} = Registry.lookup(reg, "petstore")

      :ok = OapiCodemode.ingest_and_register(reg, "petstore", one_op_spec())
      {:ok, %{ref: new_ref}} = Registry.lookup(reg, "petstore")

      refute new_ref == old_ref
      assert {:error, :not_found} = SpecStore.meta(store, old_ref)
      assert {:error, :not_found} = SpecStore.index(store, old_ref)
      assert {:error, :not_found} = SpecStore.operation(store, old_ref, "getPet")
      assert {:ok, %Meta{title: "One"}} = SpecStore.meta(store, new_ref)

      # Not just the keyed rows: the operation and component rows and the
      # canonical bytes go too, so the table holds exactly what it would have
      # held had the superseded document never been registered at all. Refs
      # are content-addressed, so the same document put into a fresh registry
      # lands on the very same keys — compare the key sets, not their size.
      fresh = start_supervised!({Registry, name: nil}, id: :fresh)
      :ok = OapiCodemode.ingest_and_register(fresh, "petstore", one_op_spec())
      {ETS, fresh_table} = Registry.private_store(fresh)
      assert keys(table) == keys(fresh_table)
    end

    test "re-registering the same document keeps it", %{reg: reg} do
      :ok = OapiCodemode.ingest_and_register(reg, "petstore", Fixtures.clean_3_1())
      {:ok, %{store: store, ref: ref}} = Registry.lookup(reg, "petstore")

      :ok = OapiCodemode.ingest_and_register(reg, "petstore", Fixtures.clean_3_1())

      assert {:ok, %Meta{title: "Petstore"}} = SpecStore.meta(store, ref)
    end

    # Two api names may be registered from one document, which is one ref.
    test "a projection another api name still reads is kept", %{reg: reg} do
      :ok = OapiCodemode.ingest_and_register(reg, "petstore", Fixtures.clean_3_1())
      {:ok, %{store: store, ref: ref}} = Registry.lookup(reg, "petstore")
      :ok = Registry.register(reg, "pets_too", {store, ref}, %ApiConfig{})

      :ok = OapiCodemode.ingest_and_register(reg, "petstore", one_op_spec())

      assert {:ok, %Meta{title: "Petstore"}} = SpecStore.meta(store, ref)
      assert {:ok, _op} = SpecStore.operation(store, ref, "getPet")
    end

    # Collection happens after the new row lands, so a registration that never
    # gets that far cannot free the projection the name is still serving.
    test "a refused registration frees nothing", %{reg: reg} do
      :ok = OapiCodemode.ingest_and_register(reg, "petstore", Fixtures.clean_3_1())
      {:ok, %{store: store, ref: ref}} = Registry.lookup(reg, "petstore")

      assert {:error, {:invalid_idempotency_header, "Authorization"}} =
               OapiCodemode.ingest_and_register(reg, "petstore", one_op_spec(),
                 auto_idempotency_header: "Authorization"
               )

      assert {:ok, %Meta{title: "Petstore"}} = SpecStore.meta(store, ref)
      assert {:ok, entry} = Registry.lookup(reg, "petstore")
      assert entry.ref == ref
    end

    # I4: the other half of that. `ingest_and_register/4` puts before it
    # registers, so a refusal at registration leaves a whole projection
    # nothing will ever name — invisible, unreadable, and there for the life
    # of the registry. Both refusals below happen after the put: one before
    # the store is read at all, one only after `meta/2` reports the index.
    test "a registration refused after the put leaves no orphan behind", %{reg: reg} do
      :ok = OapiCodemode.ingest_and_register(reg, "petstore", Fixtures.clean_3_1())
      {ETS, table} = Registry.private_store(reg)
      registered = keys(table)

      assert {:error, {:invalid_idempotency_header, "Authorization"}} =
               OapiCodemode.ingest_and_register(reg, "one", one_op_spec(),
                 auto_idempotency_header: "Authorization"
               )

      assert keys(table) == registered

      assert {:error, :index_too_large} =
               OapiCodemode.ingest_and_register(reg, "big", oversized_spec())

      assert keys(table) == registered

      # And the collection is of the orphan only: the live registration reads
      # exactly as it did.
      {:ok, %{store: store, ref: ref}} = Registry.lookup(reg, "petstore")
      assert {:ok, %Meta{title: "Petstore"}} = SpecStore.meta(store, ref)
      assert {:ok, _op} = SpecStore.operation(store, ref, "getPet")
    end

    # A ref two names bind is one ref: a refusal that put nothing new must
    # not free the projection the successful registration is serving.
    test "a refusal on a document already registered frees nothing", %{reg: reg} do
      :ok = OapiCodemode.ingest_and_register(reg, "petstore", Fixtures.clean_3_1())
      {ETS, table} = Registry.private_store(reg)
      registered = keys(table)

      assert {:error, {:invalid_api_name, "not a js name"}} =
               OapiCodemode.ingest_and_register(reg, "not a js name", Fixtures.clean_3_1())

      assert keys(table) == registered
      {:ok, %{store: store, ref: ref}} = Registry.lookup(reg, "petstore")
      assert {:ok, %Meta{title: "Petstore"}} = SpecStore.meta(store, ref)
    end

    # A host's own store is the host's retention policy. The registry collects
    # only the one store whose lifetime it owns.
    test "a store the registry does not own is never collected", %{
      reg: reg,
      spec: {{ETS, table} = store, ref}
    } do
      :ok = Registry.register(reg, "petstore", {store, ref}, %ApiConfig{})

      {:ok, decomposed} = Ingest.decompose(one_op_spec())
      {:ok, other_ref} = SpecStore.put(store, decomposed)
      :ok = Registry.register(reg, "petstore", {store, other_ref}, %ApiConfig{})

      assert {:ok, %Meta{title: "Petstore"}} = SpecStore.meta(store, ref)
      assert :ets.member(table, {:operation, ref, "getPet"})
    end
  end

  # A key set, not a row count: two tables of the same size can hold
  # different rows. Every key is content-addressed, so the same documents put
  # into two registries land on exactly the same keys.
  defp keys(table), do: table |> :ets.tab2list() |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  # An index over the registry's 8 MB ceiling. The summary is what the slim
  # index carries verbatim, so a handful of operations with enormous
  # summaries is the cheapest document that trips it — each row still under
  # the 1 MB per-node cap that would otherwise refuse at ingest instead.
  defp oversized_spec do
    paths =
      for i <- 1..10, into: %{} do
        {"/big#{i}",
         %{
           "get" => %{
             "operationId" => "big#{i}",
             "summary" => String.duplicate("s", 900_000),
             "responses" => %{}
           }
         }}
      end

    Jason.encode!(%{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Big"},
      "servers" => [%{"url" => "https://big.example.com"}],
      "paths" => paths
    })
  end

  defp one_op_spec do
    Jason.encode!(%{
      "openapi" => "3.1.0",
      "info" => %{"title" => "One"},
      "servers" => [%{"url" => "https://one.example.com"}],
      "paths" => %{
        "/only" => %{"get" => %{"operationId" => "only", "responses" => %{}}}
      }
    })
  end

  describe "the registry and its owner" do
    # A link alone carries every exit but a normal one, which is how a process
    # that finished its work ends.
    test "a registry stops when its owner exits normally" do
      {registry, ref} = registry_owned_by(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^registry, :normal}
    end

    test "a registry stops when its owner is shut down" do
      {registry, ref} = registry_owned_by(fn -> exit(:shutdown) end)
      assert_receive {:DOWN, ^ref, :process, ^registry, _reason}
    end

    test "a message the registry does not know leaves it running", %{reg: reg} do
      send(reg, :stray)
      assert Registry.list(reg) == []
      assert Process.alive?(reg)
    end

    # The monitor is in place before the owner ends, so the reason is the
    # registry's own rather than :noproc.
    defp registry_owned_by(ending) do
      test_pid = self()

      owner =
        spawn(fn ->
          {:ok, registry} = Registry.start_link(name: nil)
          send(test_pid, {:registry, registry})
          receive do: (:end -> ending.())
        end)

      assert_receive {:registry, registry}
      ref = Process.monitor(registry)
      send(owner, :end)
      {registry, ref}
    end
  end

  describe "reads and the registry process" do
    # The host's readers are other processes, and a registration elsewhere must
    # not make them wait. A suspended process answers no call, so these reads
    # can only have come straight from the table.
    test "reads by name do not wait for the registry process", %{spec: spec} do
      start_supervised!({Registry, name: BusyRegistry}, id: BusyRegistry)
      :ok = Registry.register(BusyRegistry, "petstore", spec, %ApiConfig{})
      :ok = :sys.suspend(BusyRegistry)

      assert {:ok, %{cache: %{title: "Petstore"}}} = Registry.lookup(BusyRegistry, "petstore")
      assert [{"petstore", _entry}] = Registry.list(BusyRegistry)
      assert [{"petstore", %{index_json: _}}] = Registry.sandbox_meta(BusyRegistry)

      :ok = :sys.resume(BusyRegistry)
    end

    test "a registry that is not running reads as empty, by name and by pid", %{spec: spec} do
      pid = start_supervised!({Registry, name: StoppedRegistry}, id: StoppedRegistry)
      :ok = Registry.register(StoppedRegistry, "petstore", spec, %ApiConfig{})
      :ok = stop_supervised!(StoppedRegistry)

      for server <- [StoppedRegistry, pid] do
        assert Registry.lookup(server, "petstore") == {:error, :unknown_api}
        assert Registry.list(server) == []
        assert Registry.sandbox_meta(server) == []
      end
    end

    test "registering into a registry that is not running still exits", %{spec: spec} do
      assert {:noproc, _} = catch_exit(Registry.register(NoRegistry, "p", spec, %ApiConfig{}))
    end
  end
end
