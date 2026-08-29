defmodule OapiCodemode.SpecStore.ETS do
  @moduledoc """
  The `OapiCodemode.SpecStore` the library ships with: one ETS table.

  For tests, single-node deployments and small specs. The handle is the
  table itself — `new/0` creates it and hands it back — so the caller owns
  it and its lifetime is the caller's business: link it to a supervised
  process to keep it, or let it die with the process that made it.

  Rows are tagged tuples in one `:set`, so every read is a key lookup:

      {{:canonical, spec_id}, binary}          # the evidence, shared by versions
      {{:meta, ref}, %Meta{}}                  # written last: the commit marker
      {{:index, ref}, [%OperationSummary{}]}
      {{:operation, ref, op_id}, %Operation{}}
      {{:component, ref, kind, name}, json}

  `spec_id` is the content hash itself — nothing else is needed to name a
  document, and it makes `put/2` idempotent without a read-modify-write.
  `put/2` writes the children first and `{:meta, ref}` last, so a concurrent
  putter that finds the marker knows the rest is already there; every write
  is the same bytes at the same key, so racing putters cannot interleave
  into something neither of them wrote.

  `pointer/4` decodes the canonical document per call. That is the slow path
  by design (`SpecStore`'s docs), and a store meant for small specs should
  not hold a decoded copy of every document it has ever seen.
  """

  @behaviour OapiCodemode.SpecStore

  alias OapiCodemode.{Decomposed, Pointer, SpecStore}
  alias OapiCodemode.SpecStore.{Meta, OperationSummary}

  @doc "Creates a store table and returns it — the handle a `store` tuple carries."
  @spec new() :: :ets.table()
  def new, do: :ets.new(:oapi_spec_store, [:set, :public])

  @impl SpecStore
  def put(table, %Decomposed{} = decomposed) do
    ref = {decomposed.content_hash, decomposed.projection.decomposer_version}

    if :ets.member(table, {:meta, ref}) do
      {:ok, ref}
    else
      :ets.insert(table, {{:canonical, decomposed.content_hash}, decomposed.canonical})
      :ets.insert(table, {{:index, ref}, index_entries(decomposed)})
      :ets.insert(table, operation_rows(ref, decomposed))
      :ets.insert(table, component_rows(ref, decomposed))
      :ets.insert(table, {{:meta, ref}, Meta.from_decomposed(decomposed)})
      {:ok, ref}
    end
  end

  @impl SpecStore
  def meta(table, ref), do: fetch(table, {:meta, ref})

  @impl SpecStore
  def index(table, ref), do: fetch(table, {:index, ref})

  @impl SpecStore
  def operation(table, ref, op_id), do: fetch(table, {:operation, ref, op_id})

  @impl SpecStore
  def components(table, ref, keys) do
    with :ok <- ensure_known(table, ref) do
      components =
        Enum.reduce(keys, %{}, fn {kind, name} = key, acc ->
          case fetch(table, {:component, ref, kind, name}) do
            {:ok, json} -> Map.put(acc, key, json)
            {:error, :not_found} -> acc
          end
        end)

      {:ok, components}
    end
  end

  @impl SpecStore
  def pointer(table, {spec_id, _version} = ref, pointer, max_bytes) do
    with :ok <- ensure_known(table, ref),
         {:ok, canonical} <- fetch(table, {:canonical, spec_id}),
         {:ok, target} <- resolve(canonical, pointer) do
      if encoded_size(target) > max_bytes, do: {:error, :too_large}, else: {:ok, target}
    end
  end

  # The canonical bytes are our own, encoded from a decoded term at
  # decompose time, so decoding them cannot fail. `Pointer.resolve/3` says
  # `:error` both for a pointer that leaves the document and for one that
  # names a missing key: neither is here, which is all a caller needs.
  defp resolve(canonical, pointer) do
    case Pointer.resolve(Jason.decode!(canonical), pointer, arrays: true) do
      {:ok, target} -> {:ok, target}
      :error -> {:error, :not_found}
    end
  end

  defp index_entries(%Decomposed{operations: operations}),
    do: Enum.map(operations, &OperationSummary.from_operation/1)

  defp operation_rows(ref, %Decomposed{operations: operations}),
    do: Enum.map(operations, fn op -> {{:operation, ref, op.id}, op} end)

  defp component_rows(ref, %Decomposed{components: components}) do
    for {kind, entries} <- components,
        {name, json} <- entries,
        do: {{:component, ref, kind, name}, json}
  end

  defp fetch(table, key) do
    case :ets.lookup(table, key) do
      [{^key, value}] -> {:ok, value}
      [] -> {:error, :not_found}
    end
  end

  # A ref names a projection; reads that would otherwise answer "nothing
  # here" for an unknown one — an empty component map, a pointer into the
  # canonical document a sibling version shares — go through the marker.
  defp ensure_known(table, ref) do
    if :ets.member(table, {:meta, ref}), do: :ok, else: {:error, :not_found}
  end

  defp encoded_size(term), do: term |> Jason.encode_to_iodata!() |> IO.iodata_length()
end
