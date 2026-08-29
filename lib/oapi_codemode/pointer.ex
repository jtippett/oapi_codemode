defmodule OapiCodemode.Pointer do
  @moduledoc """
  Same-document JSON pointer resolution (`"#/components/schemas/Pet"`).

  One home for the escaping rules and the walk, because three callers need
  the same answer: `Ingest.Deref` inlining refs, `Ingest` resolving the refs
  that decide which operations exist, and (later) a `SpecStore`'s
  `pointer/4` serving refs that are not stored components. A pointer that
  leaves the document or names a missing key is `:error` — the caller
  decides what marker that becomes.

  The walk is **maps only** by default. Array indexing is real JSON pointer
  (RFC 6901) but no ref in a well-formed OpenAPI document needs it, so it is
  opt-in per call: `resolve(doc, pointer, arrays: true)`. Every caller that
  predates the option keeps the maps-only walk, which is byte-for-byte the
  0.4.0 behaviour — a spec that pointed into an array used to be `:error`
  and still is, unless the caller asks otherwise.
  """

  @spec resolve(term(), String.t()) :: {:ok, term()} | :error
  @spec resolve(term(), String.t(), keyword()) :: {:ok, term()} | :error
  def resolve(root, pointer, opts \\ [])

  def resolve(root, "#/" <> pointer, opts) do
    arrays? = Keyword.get(opts, :arrays, false)

    pointer
    |> String.split("/")
    |> Enum.map(&unescape/1)
    |> Enum.reduce_while({:ok, root}, fn token, {:ok, acc} ->
      case step(acc, token, arrays?) do
        {:ok, value} -> {:cont, {:ok, value}}
        :error -> {:halt, :error}
      end
    end)
  end

  def resolve(_root, _ref, _opts), do: :error

  defp step(map, token, _arrays?) when is_map(map), do: Map.fetch(map, token)

  defp step(list, token, true) when is_list(list) do
    case array_index(token) do
      {:ok, index} when index < length(list) -> {:ok, Enum.at(list, index)}
      _ -> :error
    end
  end

  defp step(_acc, _token, _arrays?), do: :error

  # RFC 6901 array tokens are `0` or a digit string without a leading zero.
  # `-` (past-the-end, for JSON Patch) never resolves to a value.
  defp array_index(token) do
    if token =~ ~r/^(0|[1-9][0-9]*)$/, do: {:ok, String.to_integer(token)}, else: :error
  end

  @doc "Escapes one pointer token, for building a pointer to a known location."
  @spec escape(String.t()) :: String.t()
  def escape(token), do: token |> String.replace("~", "~0") |> String.replace("/", "~1")

  @doc """
  Unescapes one pointer token, for reading a name back out of a pointer.

  The inverse of `escape/1`, public for the same reason: `OapiCodemode.Resolve`
  has to decide whether `"#/components/schemas/Foo~1Bar"` names the stored
  component `"Foo/Bar"`, and a second copy of the escaping rules is exactly
  what this module exists to prevent.
  """
  @spec unescape(String.t()) :: String.t()
  def unescape(token), do: token |> String.replace("~1", "/") |> String.replace("~0", "~")
end
