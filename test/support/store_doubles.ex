defmodule OapiCodemode.StoreDoubles do
  @moduledoc """
  Stores that wrap `OapiCodemode.SpecStore.ETS` and then observe or lie.

  A conformant store is exercised by `OapiCodemode.SpecStoreCase`. These are
  for the other half of the contract: what its *callers* do about a store
  that answers slowly, wrongly, or not at all. Both wrap a real ETS table, so
  everything they do not interfere with is a real answer.
  """

  defmodule Counting do
    @moduledoc """
    Records every read, so a test can assert *how* a caller talks to the
    store — one bulk `components/3` per breadth-first layer, one
    `operation/3` per request, none at all when a request is refused before
    the read — and not just what came back.
    """

    @behaviour OapiCodemode.SpecStore

    alias OapiCodemode.SpecStore
    alias OapiCodemode.SpecStore.ETS

    def new(table), do: {__MODULE__, {table, start_log()}}

    def calls({__MODULE__, {_table, log}}), do: Agent.get(log, &Enum.reverse(&1))

    @doc "The wrapped table, for wrapping the same store in a second log."
    def table({__MODULE__, {table, _log}}), do: table

    @impl SpecStore
    def put({table, _log}, decomposed), do: ETS.put(table, decomposed)

    @impl SpecStore
    def meta({table, _log}, ref), do: ETS.meta(table, ref)

    @impl SpecStore
    def index({table, _log}, ref), do: ETS.index(table, ref)

    @impl SpecStore
    def operation({table, log}, ref, op_id) do
      record(log, {:operation, op_id})
      ETS.operation(table, ref, op_id)
    end

    @impl SpecStore
    def components({table, log}, ref, keys) do
      record(log, {:components, keys})
      ETS.components(table, ref, keys)
    end

    @impl SpecStore
    def pointer({table, log}, ref, pointer, max_bytes) do
      record(log, {:pointer, pointer, max_bytes})
      ETS.pointer(table, ref, pointer, max_bytes)
    end

    defp start_log do
      {:ok, log} = Agent.start_link(fn -> [] end)
      log
    end

    defp record(log, call), do: Agent.update(log, &[call | &1])
  end

  defmodule Faulty do
    @moduledoc """
    A store that answers one callback wrongly.

    `new/2` takes the table and a map of callback name to a function from the
    real ETS answer to the answer this store gives instead — so a double can
    lose an operation the index still lists, hand back a row that disagrees
    with the index, or fail a read with an error naming its own internals.
    Callbacks with no override answer for real.
    """

    @behaviour OapiCodemode.SpecStore

    alias OapiCodemode.SpecStore
    alias OapiCodemode.SpecStore.ETS

    def new(table, overrides), do: {__MODULE__, {table, Map.new(overrides)}}

    @impl SpecStore
    def put({table, _o}, decomposed), do: ETS.put(table, decomposed)

    @impl SpecStore
    def meta({table, o}, ref), do: lie(o, :meta, ETS.meta(table, ref))

    @impl SpecStore
    def index({table, o}, ref), do: lie(o, :index, ETS.index(table, ref))

    @impl SpecStore
    def operation({table, o}, ref, op_id),
      do: lie(o, :operation, ETS.operation(table, ref, op_id))

    @impl SpecStore
    def components({table, o}, ref, keys),
      do: lie(o, :components, ETS.components(table, ref, keys))

    @impl SpecStore
    def pointer({table, o}, ref, pointer, max_bytes),
      do: lie(o, :pointer, ETS.pointer(table, ref, pointer, max_bytes))

    defp lie(overrides, callback, real) do
      case Map.fetch(overrides, callback) do
        {:ok, fun} -> fun.(real)
        :error -> real
      end
    end
  end
end
