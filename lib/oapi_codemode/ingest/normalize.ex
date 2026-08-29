defmodule OapiCodemode.Ingest.Normalize do
  @moduledoc """
  Extracts a flat operation list from a spec, deriving stable readable ids
  where operationId is missing (the oaskit `cards_freeze_ALTIJVI` lesson:
  never trust upstream ids to exist or be usable).

  Works on a dereferenced document (the legacy `Ingest.ingest/1` path) and
  on a document whose payload `$ref`s are still intact (`decompose/1`).
  For the latter, parameters are **identity-resolved**: a parameter
  Reference Object is followed only far enough to learn `{name, in,
  required}` — recorded in `param_index` and used for the OpenAPI
  path/operation merge — while `parameters` keeps the `$ref`. Nothing
  referenced is ever inlined here.

  Fields are scalar-coerced because they become typed store columns: a
  non-string `operationId` is treated as absent, non-string `summary` and
  `description` become nil, `tags` keeps only its string elements,
  `deprecated` is `=== true`. This is the same lenient-ignore policy as
  the shape guards below, applied to values rather than shapes.
  """

  alias OapiCodemode.{Operation, Pointer}

  @methods ~w(get post put patch delete head options)

  # A parameter Reference Object may point at another Reference Object.
  # Chains are pathological, so bound the walk rather than tracking a
  # visited set: a cycle or an absurd chain yields a nameless identity,
  # which merges and indexes harmlessly.
  @max_ref_hops 10

  @doc """
  The HTTP methods this module extracts operations for.

  Exposed so the proxy can derive its own method table from it (M4): a
  method extracted here but unknown to the proxy would blow up at request
  time rather than at ingest.
  """
  @spec methods() :: [String.t()]
  def methods, do: @methods

  @spec operations(map()) :: [Operation.t()]
  def operations(spec) do
    spec
    |> Map.get("paths", %{})
    |> paths_map()
    |> Enum.sort_by(fn {path, _} -> path end)
    |> Enum.flat_map(fn {path, item} -> path_operations(path, item, spec) end)
    |> dedupe_ids()
  end

  # Specs in the wild are dirty (tenant-uploaded, not authored by us):
  # `paths` itself can be the wrong shape (a string, a list, ...). Ingest
  # must be total, so a malformed `paths` is treated as "no paths" rather
  # than raising — same lenient-ignore policy as `info_map` in Ingest.
  defp paths_map(paths) when is_map(paths), do: paths
  defp paths_map(_), do: %{}

  defp path_operations(path, item, spec) when is_map(item) do
    path_level_params = param_list(Map.get(item, "parameters", []))

    for method <- @methods, op = item[method], is_map(op) do
      parameters =
        merge_parameters(path_level_params, param_list(Map.get(op, "parameters", [])), spec)

      %Operation{
        id: string_or_nil(op["operationId"]) || derive_id(method, path),
        method: method,
        path: path,
        segments: parse_segments(path),
        summary: string_or_nil(op["summary"]) || string_or_nil(op["description"]),
        description: string_or_nil(op["description"]),
        tags: op["tags"] |> list_or_empty() |> Enum.filter(&is_binary/1),
        parameters: parameters,
        param_index: Enum.map(parameters, &param_identity(&1, spec)),
        request_body: extract_body(op["requestBody"]),
        responses: map_or_nil(op["responses"]),
        deprecated: op["deprecated"] === true,
        security: list_or_nil(op["security"]) || list_or_nil(spec["security"])
      }
    end
  end

  defp path_operations(_path, _item, _spec), do: []

  # Lenient-ignore policy (see `paths_map/1` above): a field that isn't the
  # shape the spec promises is dropped rather than raising — same policy
  # applied consistently across the module: malformed fields are ignored,
  # never fatal. `list_or_empty/1` only guards the field's own shape (list
  # vs. not); for `parameters`, whose elements are read individually
  # further down the pipeline (`param_identity/2`), see `param_list/1`.
  defp list_or_empty(list) when is_list(list), do: list
  defp list_or_empty(_), do: []

  defp list_or_nil(list) when is_list(list), do: list
  defp list_or_nil(_), do: nil

  defp map_or_nil(map) when is_map(map), do: map
  defp map_or_nil(_), do: nil

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_), do: nil

  # `parameters` needs a stronger guard than `list_or_empty/1`: even when
  # the field is a list, individual elements are read for their identity
  # (`param_identity/2` reads `param["name"]`/`param["in"]`), so a list
  # containing a non-map element (e.g. `["nope"]`) would still raise.
  # Lenient-ignore policy applies per-element too: a malformed parameter
  # entry is dropped, its well-formed siblings are kept.
  defp param_list(list), do: list |> list_or_empty() |> Enum.filter(&is_map/1)

  # OpenAPI 3.x semantics: an operation-level parameter with the same
  # (name, in) pair overrides the path-level parameter rather than
  # duplicating it. Path-level params without an override are kept in their
  # original order, followed by all operation-level params (overrides in
  # their operation-level position, plus any operation-only additions).
  # The key is the *resolved* identity, so the override still applies when
  # either side is a Reference Object.
  defp merge_parameters(path_level_params, op_params, root) do
    op_keys = MapSet.new(op_params, &param_key(&1, root))

    kept_path_level =
      Enum.reject(path_level_params, fn param ->
        MapSet.member?(op_keys, param_key(param, root))
      end)

    kept_path_level ++ op_params
  end

  defp param_key(param, root) do
    identity = param_identity(param, root)
    {identity["name"], identity["in"]}
  end

  # The `{name, in, required}` identity of one parameter, following a
  # same-document Reference Object to reach it.
  defp param_identity(param, root) do
    resolved = follow_ref(param, root, @max_ref_hops)

    %{
      "name" => string_or_nil(resolved["name"]),
      "in" => string_or_nil(resolved["in"]),
      "required" => resolved["required"] === true
    }
  end

  defp follow_ref(%{"$ref" => ref}, root, hops) when is_binary(ref) and hops > 0 do
    case Pointer.resolve(root, ref) do
      {:ok, target} when is_map(target) -> follow_ref(target, root, hops - 1)
      _ -> %{}
    end
  end

  defp follow_ref(param, _root, _hops) when is_map(param), do: param
  defp follow_ref(_param, _root, _hops), do: %{}

  defp derive_id(method, path) do
    suffix =
      path
      |> parse_segments()
      |> Enum.map_join("_", fn
        {:param, name} -> "by_" <> Macro.underscore(name)
        seg -> seg |> String.replace(~r/[^a-zA-Z0-9]+/, "_") |> String.trim("_")
      end)

    "#{method}_#{suffix}"
  end

  @doc "Splits a path template into literal segments and `{:param, name}` holes."
  @spec parse_segments(String.t()) :: [String.t() | {:param, String.t()}]
  def parse_segments(path) do
    path
    |> String.split("/", trim: true)
    |> Enum.map(fn
      "{" <> rest -> {:param, String.trim_trailing(rest, "}")}
      seg -> seg
    end)
  end

  @doc """
  Picks the media type a request body should be sent as, and its schema.

  Public because read-time resolution needs the same answer: when `Resolve`
  follows a `$ref`'d `requestBody` to its component, it must call this
  function on the resolved body rather than reimplement the JSON-preferring
  media-type choice. Then a body that was inlined in the document and a
  body that was referenced produce the identical `%{"required",
  "content_type", "schema"}` shape by construction, instead of by two
  implementations agreeing.
  """
  @spec extract_body(term()) :: map() | nil
  def extract_body(nil), do: nil

  # A `requestBody` that is itself a Reference Object is kept verbatim: the
  # content type and schema live in the referenced component, and resolving
  # payload refs is read-time work (`Resolve`), not decompose-time work.
  # Dropping it here would lose the body from the stored row for good.
  def extract_body(%{"$ref" => ref} = body) when is_binary(ref), do: body

  # `content` must be a map (media-type -> media object) per the OpenAPI
  # spec; a malformed non-map `content` is treated as no body at all
  # rather than raising (same lenient-ignore policy as the rest of the
  # module). Each media object under `content` must itself be a map (its
  # `schema` is read below) — a malformed non-map media object is treated
  # as a media object with no schema, rather than raising.
  def extract_body(%{"content" => content} = body) when is_map(content) do
    fallback = Enum.at(content, 0, {nil, %{}})

    {content_type, media} =
      Enum.find(content, fallback, fn {ct, _} -> ct =~ "json" end)

    schema = if is_map(media), do: media["schema"]

    %{
      "required" => Map.get(body, "required", false),
      "content_type" => content_type,
      "schema" => schema
    }
  end

  def extract_body(_), do: nil

  defp dedupe_ids(ops) do
    {ops, _seen} =
      Enum.map_reduce(ops, %{}, fn op, seen ->
        count = Map.get(seen, op.id, 0)
        id = if count == 0, do: op.id, else: "#{op.id}_#{count + 1}"
        {%{op | id: id}, Map.put(seen, op.id, count + 1)}
      end)

    ops
  end
end
