defmodule OapiCodemode do
  @moduledoc """
  OpenAPI search-and-execute for LLM agents, Cloudflare-codemode style.

  Drop in an OpenAPI spec; get two tools: `search_apis` (LLM-written JS
  filters the spec's slim operation index as data in a sandbox) and
  `execute_api_code` (LLM-written JS calls `apis.<name>.request()`,
  intercepted, validated against the spec, credentialed, and executed in
  Elixir). Credentials never enter the sandbox.

  See docs/plans/2026-08-16-openapi-search-execute-design.md for the design.
  """

  alias OapiCodemode.{ApiConfig, Ingest, Registry, Resolve, SpecStore, Tools}

  @doc """
  Take a raw spec apart into `%OapiCodemode.Decomposed{}`, ready to `put`
  into an `OapiCodemode.SpecStore`. See `OapiCodemode.Ingest.decompose/1`.
  """
  defdelegate ingest(raw_spec), to: Ingest, as: :decompose

  @doc """
  Register the spec at `{store, ref}` under `name`.

  A registration is a *binding*, not a copy: the library holds the store and
  the projection `ref`, reads `meta/2` and `index/2` once, and reads
  everything else per call. Hosts that keep specs in a database of their own
  implement `OapiCodemode.SpecStore` and register the ref; hosts with one
  small spec use `ingest_and_register/4`, which puts it into the registry's
  own ETS store.

  See `OapiCodemode.Registry.register/4` for the refusals.
  """
  @spec register(
          GenServer.server(),
          String.t(),
          {SpecStore.store(), SpecStore.ref()},
          keyword()
        ) :: :ok | {:error, term()}
  def register(registry, name, {store, ref}, config_opts \\ []) do
    with {:ok, config} <- build_config(config_opts) do
      Registry.register(registry, name, {store, ref}, config)
    end
  end

  @doc """
  Every operation of a registered API, in document order, `$ref`s resolved.

  For a host that builds something from the operations themselves — one typed
  tool per operation, say — next to or instead of the two codemode tools. Each
  is what `OapiCodemode.Resolve.operation/4` returns for `:request`: a plain
  map with `id`, `method`, `path`, `segments`, `summary`, `description`,
  `tags`, resolved `parameters` and resolved `request_body`. Responses are not
  read.

  `:max_bytes` bounds each operation's resolved schemas (default: the API's
  `max_resolve_bytes`). This resolves the whole API, so call it once per
  registration and keep the result rather than once per request.
  """
  @spec operations(GenServer.server(), String.t(), max_bytes: pos_integer() | :infinity) ::
          {:ok, [map()]} | {:error, :unknown_api | term()}
  def operations(registry, name, opts \\ []) do
    with {:ok, entry} <- Registry.lookup(registry, name) do
      max_bytes = Keyword.get(opts, :max_bytes, entry.config.max_resolve_bytes)
      resolve_all(entry, max_bytes)
    end
  end

  defp resolve_all(entry, max_bytes) do
    entry.cache.summaries
    |> Enum.reduce_while([], fn summary, done ->
      case Resolve.operation(entry.store, entry.ref, summary.id,
             for: :request,
             max_bytes: max_bytes
           ) do
        {:ok, operation} -> {:cont, [operation | done]}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:error, _reason} = error -> error
      operations -> {:ok, Enum.reverse(operations)}
    end
  end

  @doc """
  Ingest a raw spec into the registry's own store and register it in one call.

  The small-spec path: the spec lands in a private
  `OapiCodemode.SpecStore.ETS` table owned by the registry process, so it
  lives exactly as long as the registry does.

  Returns `{:error, {:invalid_config_option, key}}` rather than raising when
  `config_opts` contains a key `ApiConfig` doesn't define (e.g. a typo'd
  option name) — a host building config from user/config-file input gets a
  value it can act on instead of a `KeyError` crash.

  A refusal leaves nothing behind: this is the one path that writes into the
  private store, so when the `put` lands and `register/4` then refuses (a
  name that is not a JS identifier, an index too large, a bad idempotency
  header), the projection nothing came to bind is collected before the error
  is returned. See `OapiCodemode.Registry.collect_unreferenced/2`.
  """
  @spec ingest_and_register(GenServer.server(), String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def ingest_and_register(registry, name, raw_spec, config_opts \\ []) do
    with {:ok, decomposed} <- ingest(raw_spec),
         store = Registry.private_store(registry),
         {:ok, ref} <- SpecStore.put(store, decomposed) do
      case register(registry, name, {store, ref}, config_opts) do
        :ok ->
          :ok

        {:error, reason} ->
          # I4: the put landed, the binding did not. Everything the refusal
          # wrote is unreachable — unless this very ref was already bound
          # under some other name, which the registry checks.
          Registry.collect_unreferenced(registry, ref)
          {:error, reason}
      end
    end
  end

  defp build_config(config_opts) do
    {:ok, struct!(ApiConfig, config_opts)}
  rescue
    KeyError -> {:error, {:invalid_config_option, first_unknown_key(config_opts)}}
  end

  defp first_unknown_key(config_opts) do
    known = ApiConfig.__struct__() |> Map.from_struct() |> Map.keys() |> MapSet.new()

    config_opts
    |> Keyword.keys()
    |> Enum.find(&(&1 not in known))
  end

  @doc "Emit the search/execute tool definitions. See `OapiCodemode.Tools.definitions/1`."
  defdelegate tools(opts), to: Tools, as: :definitions
end
