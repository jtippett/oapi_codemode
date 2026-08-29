defmodule OapiCodemode.Pointer do
  @moduledoc """
  Same-document JSON pointer resolution (`"#/components/schemas/Pet"`).

  One home for the escaping rules and the "maps only" walk, because three
  callers need the same answer: `Ingest.Deref` inlining refs, `Ingest`
  resolving the refs that decide which operations exist, and (later) a
  `SpecStore`'s `pointer/4` serving refs that are not stored components.
  A pointer that leaves the document, indexes an array, or names a missing
  key is `:error` — the caller decides what marker that becomes.
  """

  @spec resolve(term(), String.t()) :: {:ok, term()} | :error
  def resolve(root, "#/" <> pointer) do
    pointer
    |> String.split("/")
    |> Enum.map(&unescape/1)
    |> Enum.reduce_while({:ok, root}, fn key, {:ok, acc} ->
      case acc do
        %{^key => value} -> {:cont, {:ok, value}}
        _ -> {:halt, :error}
      end
    end)
  end

  def resolve(_root, _ref), do: :error

  @doc "Escapes one pointer token, for building a pointer to a known location."
  @spec escape(String.t()) :: String.t()
  def escape(token), do: token |> String.replace("~", "~0") |> String.replace("/", "~1")

  defp unescape(token), do: token |> String.replace("~1", "/") |> String.replace("~0", "~")
end
