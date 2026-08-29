defmodule OapiCodemode.SpecStore.ETS do
  @moduledoc """
  The `OapiCodemode.SpecStore` the library ships with: one ETS table.

  For tests, single-node deployments and small specs. The handle is the
  table itself — `new/0` creates it and hands it back — so the caller owns
  it and its lifetime is the caller's business: link it to a supervised
  process to keep it, or let it die with the process that made it.

  Rows are tagged tuples in one `:set`, so every read is a key lookup:

      {{:canonical, spec_id}, binary}          # the evidence, shared by versions
      {{:operation, ref, op_id}, %Operation{}}
      {{:component, ref, kind, name}, json}
      {{:index, ref}, [%OperationSummary{}]}
      {{:meta, ref}, %Meta{}}                  # written last: the commit marker

  `spec_id` is the content hash itself — nothing else is needed to name a
  document, and it makes `put/2` idempotent without a read-modify-write.
  `put/2` writes in the order listed — canonical bytes, then the operation
  and component rows, then the index, and `{:meta, ref}` last — and all five
  reads gate on `{:meta, ref}` first, so a projection mid-write is invisible
  rather than half-visible, and a concurrent putter that finds the marker
  knows the rest is already there. Every write is the same bytes at the same
  key, so racing putters cannot interleave into something neither of them
  wrote.

  `pointer/4` decodes the canonical document per call. That is the slow path
  by design (`SpecStore`'s docs), and a store meant for small specs should
  not hold a decoded copy of every document it has ever seen.
  """

  @behaviour OapiCodemode.SpecStore

  alias OapiCodemode.{Decomposed, Pointer, SpecStore}
  alias OapiCodemode.SpecStore.{Meta, OperationSummary}

  @doc "Creates a store table and returns it — the handle a `store` tuple carries."
  @spec new() :: :ets.table()
  def new, do: :ets.new(:oapi_spec_store, [:set, :public, read_concurrency: true])

  @impl SpecStore
  def put(table, %Decomposed{} = decomposed) do
    ref = {decomposed.content_hash, decomposed.projection.decomposer_version}

    if :ets.member(table, {:meta, ref}) do
      {:ok, ref}
    else
      :ets.insert(table, {{:canonical, decomposed.content_hash}, decomposed.canonical})
      :ets.insert(table, operation_rows(ref, decomposed))
      :ets.insert(table, component_rows(ref, decomposed))
      :ets.insert(table, {{:index, ref}, index_entries(decomposed)})
      :ets.insert(table, {{:meta, ref}, Meta.from_decomposed(decomposed)})
      {:ok, ref}
    end
  end

  @doc """
  Deletes one projection's rows, and the canonical bytes if it was the last
  version holding them.

  Not an `OapiCodemode.SpecStore` callback, and deliberately not: a store is
  append-only in the version dimension precisely so a ref handed out earlier
  keeps reading what it always read, and a host's own store owns its own
  retention. This exists for the one store whose lifetime the library owns —
  `OapiCodemode.Registry`'s private table, where re-registering an api name
  through `OapiCodemode.ingest_and_register/4` supersedes the projection that
  name held and nothing would otherwise ever free it.

  So the append-only promise holds for every store but that one, and there
  it is narrower than it sounds: the registry checks that no *live binding*
  names the ref, not that nobody is mid-read against it. A run that took its
  ref before a concurrent re-registration keeps reading a projection that can
  be deleted underneath it — every read then answers `{:error, :not_found}`
  (`{:meta, ref}` goes first, below), which surfaces as a `describe` error
  payload or the proxy's `:resolve` phase. A stale read, never a wrong one:
  no other document's rows can appear under a ref this one wrote. Deleting a
  ref a *registration* still names is the caller's mistake to avoid.

  `{:meta, ref}` goes first, so a concurrent reader sees `:not_found` rather
  than half a projection — `put/2`'s write order, reversed.
  """
  @spec delete_projection(:ets.table(), SpecStore.ref()) :: :ok
  def delete_projection(table, {spec_id, _version} = ref) do
    :ets.delete(table, {:meta, ref})
    :ets.delete(table, {:index, ref})
    :ets.match_delete(table, {{:operation, ref, :_}, :_})
    :ets.match_delete(table, {{:component, ref, :_, :_}, :_})

    # The canonical bytes are keyed by document, not by projection, so they
    # outlive one version — but only while another version still names them.
    if :ets.match(table, {{:meta, {spec_id, :"$1"}}, :_}) == [] do
      :ets.delete(table, {:canonical, spec_id})
    end

    :ok
  end

  @impl SpecStore
  def meta(table, ref), do: fetch(table, {:meta, ref})

  @impl SpecStore
  def index(table, ref) do
    with :ok <- ensure_known(table, ref), do: fetch(table, {:index, ref})
  end

  @impl SpecStore
  def operation(table, ref, op_id) do
    with :ok <- ensure_known(table, ref), do: fetch(table, {:operation, ref, op_id})
  end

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
      if within?(target, max_bytes), do: {:ok, target}, else: {:error, :too_large}
    end
  end

  # `:infinity` refuses nothing, and does not pay to measure what it would
  # have allowed either.
  defp within?(_target, :infinity), do: true
  defp within?(target, max_bytes), do: encoded_size(target) <= max_bytes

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

  # `{:meta, ref}` is both "this projection exists" and "it is fully
  # written", so every read passes through here. Two things depend on it:
  # reads that would otherwise answer "nothing here" for an unknown ref (an
  # empty component map, a pointer into the canonical document a sibling
  # version shares), and reads of a ref whose rows are still landing.
  defp ensure_known(table, ref) do
    if :ets.member(table, {:meta, ref}), do: :ok, else: {:error, :not_found}
  end

  # Encoding the target in full and then refusing it costs one throwaway
  # iodata of a document we already hold whole in memory, which is nothing
  # at the scale this store is for. A store whose documents do not fit in
  # memory must bound *before* allocating — size the target in the database,
  # or fetch it under a limit — rather than copying it out to measure it.
  defp encoded_size(term), do: term |> Jason.encode_to_iodata!() |> IO.iodata_length()
end
