defmodule OapiCodemode.StoreFixtures do
  @moduledoc """
  Store-backed test setup.

  Registration binds `{store, ref}`, so a test that used to hand the
  registry an artifact puts a document into an ETS store and hands over the
  ref. The table is created by the calling process and dies with it.
  """

  alias OapiCodemode.{ApiConfig, Decomposed, Ingest, Registry, Resolve, SpecStore}
  alias OapiCodemode.SpecStore.ETS

  @doc "Decomposes `raw` into a fresh ETS store; returns `{store, ref}`."
  def store(raw) when is_binary(raw) do
    {:ok, decomposed} = Ingest.decompose(raw)
    put(decomposed)
  end

  @doc """
  A store holding exactly `operations`, for tests that hand-build them
  rather than write a document.

  `opts` says what the document would have said about itself:
  `:security_schemes`, `:title`, `:base_url`. The canonical bytes are an
  empty document — hand-built operations carry no `$ref`s, so nothing ever
  walks it.
  """
  def store_of(operations, opts \\ []) do
    put(%Decomposed{
      canonical: "{}",
      content_hash: hash(operations),
      spec: %{
        title: opts[:title],
        version: nil,
        openapi: "3.1.0",
        servers: servers(opts[:base_url]),
        security: nil
      },
      projection: %{
        security_schemes: Keyword.get(opts, :security_schemes, %{}),
        tags: operations |> Enum.flat_map(& &1.tags) |> Enum.uniq() |> Enum.sort(),
        operation_count: length(operations),
        decomposer_version: Ingest.decomposer_version(),
        index_bytes: index_bytes(operations)
      },
      operations: operations,
      components: %{}
    })
  end

  @doc """
  The `%Registry.Entry{}` the proxy is called with, from a raw document or
  from an already-populated `{store, ref}`.

  Goes through a throwaway registry rather than building the struct, so a
  test holds exactly what a real registration produces.
  """
  def entry(raw, %ApiConfig{} = config) when is_binary(raw), do: raw |> store() |> entry(config)

  def entry({store, ref}, %ApiConfig{} = config) do
    {:ok, registry} = Registry.start_link(name: nil)

    try do
      :ok = Registry.register(registry, "petstore", {store, ref}, config)
      {:ok, entry} = Registry.lookup(registry, "petstore")
      entry
    after
      GenServer.stop(registry)
    end
  end

  @doc """
  Every operation of `raw`, resolved the way the proxy resolves one — the
  list the old whole-document `ingest/1` handed back.
  """
  def operations(raw) when is_binary(raw) do
    {store, ref} = store(raw)
    {:ok, index} = SpecStore.index(store, ref)
    Enum.map(index, &resolved(store, ref, &1.id))
  end

  @doc """
  One operation of `{store, ref}`, resolved for a request.

  A plain map, exactly what `OapiCodemode.Proxy` hands its own validation and
  query layers — not an `%Operation{}`, so a test cannot pass on a struct
  field the request path never has.
  """
  def resolved(store, ref, op_id) do
    {:ok, resolved} = Resolve.operation(store, ref, op_id, for: :request)
    resolved
  end

  defp put(%Decomposed{} = decomposed) do
    store = {ETS, ETS.new()}
    {:ok, ref} = SpecStore.put(store, decomposed)
    {store, ref}
  end

  defp servers(nil), do: []
  defp servers(base_url), do: [%{"url" => base_url}]

  defp hash(term),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(term)) |> Base.encode16(case: :lower)

  # The registry checks the index it encodes against this number, so a
  # fixture has to measure it the way `Ingest` does.
  defp index_bytes(operations),
    do: operations |> Enum.map(&Ingest.index_entry/1) |> Jason.encode!() |> byte_size()
end
