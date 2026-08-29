defmodule OapiCodemode.Ingest.Normalize do
  @moduledoc """
  Extracts a flat operation list from a spec, deriving stable readable ids
  where operationId is missing (the oaskit `cards_freeze_ALTIJVI` lesson:
  never trust upstream ids to exist or be usable).

  Works on a document whose payload `$ref`s are still intact
  (`Ingest.decompose/1`, the one production caller) and on a
  whole-document-dereferenced one, which is now only the parity oracle the
  test suite runs `OapiCodemode.Resolve` against (see
  `OapiCodemode.Ingest.Deref`). Parameters are **identity-resolved**: a parameter
  Reference Object is followed only far enough to learn `{name, in,
  required}` — recorded in `param_index` and used for the OpenAPI
  path/operation merge — while `parameters` keeps the `$ref`. Nothing
  referenced is ever inlined here, and the `requestBody` is kept verbatim
  for the same reason (`operations/2`'s `:request_body` option).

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

  @doc """
  Extracts the operation list.

  `:request_body` says what becomes of an operation's `requestBody`:

    * `:extract` (the default) — put it through `extract_body/1` here. Used
      only by the parity oracle (tests), whose document is already
      dereferenced, so the media type chosen now is the one a later read
      would choose.
    * `:verbatim` — keep the node exactly as the document wrote it. The
      `Ingest.decompose/1` path, whose refs are still intact: a Reference
      Object has no `content` to choose a media type from, so choosing here
      would read it for a `schema` key it does not have and lose the body
      from the stored row for good. `OapiCodemode.Resolve` resolves first
      and calls `extract_body/1` after, on every body alike.
  """
  @spec operations(map(), keyword()) :: [Operation.t()]
  def operations(spec, opts \\ []) do
    body_mode = body_mode!(opts)

    spec
    |> Map.get("paths", %{})
    |> paths_map()
    |> Enum.sort_by(fn {path, _} -> path end)
    |> Enum.flat_map(fn {path, item} -> path_operations(path, item, spec, body_mode) end)
    |> dedupe_ids()
  end

  defp body_mode!(opts) do
    case Keyword.get(opts, :request_body, :extract) do
      mode when mode in [:extract, :verbatim] ->
        mode

      other ->
        raise ArgumentError,
              "request_body: must be :extract or :verbatim, got: #{inspect(other)}"
    end
  end

  # Specs in the wild are dirty (tenant-uploaded, not authored by us):
  # `paths` itself can be the wrong shape (a string, a list, ...). Ingest
  # must be total, so a malformed `paths` is treated as "no paths" rather
  # than raising — same lenient-ignore policy as `info_map` in Ingest.
  defp paths_map(paths) when is_map(paths), do: paths
  defp paths_map(_), do: %{}

  defp path_operations(path, item, spec, body_mode) when is_map(item) do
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
        param_index: param_index(parameters, spec),
        request_body: request_body(op["requestBody"], body_mode),
        responses: map_or_nil(op["responses"]),
        deprecated: op["deprecated"] === true,
        security: list_or_nil(op["security"]) || list_or_nil(spec["security"])
      }
    end
  end

  defp path_operations(_path, _item, _spec, _body_mode), do: []

  # A `requestBody` that isn't a map is neither a Request Body Object nor a
  # Reference Object, so there is nothing to keep: lenient-ignore, same as
  # `responses`.
  defp request_body(node, :verbatim), do: map_or_nil(node)
  defp request_body(node, :extract), do: extract_body(node)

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

  # A parameter whose identity could not be resolved — a `$ref` that dangles,
  # or hops past the limit — is left out. Its name and location are
  # unknowable, so it is nothing the model can search for and nothing the
  # proxy can match on; an entry of nulls would only claim the operation takes
  # a parameter nobody can name. The `$ref` itself stays verbatim in
  # `parameters`, so a document that later resolves loses nothing.
  #
  # The filter lives here rather than in `Ingest.index_entry/1` so that
  # `param_index` is *already* what the index carries: a store persists this
  # list and hands it back, and a store that selects it straight out of its own
  # table is conformant without knowing the rule exists. `index_entry/1` stays
  # a pure projection of the row (`SpecStoreCase` pins both ends).
  #
  # Both keys are required, not just `name`: a parameter with a name and no
  # `in` cannot be located either. `""` is truthy in Elixir, deliberately so —
  # an empty name is a name the document actually wrote, and dropping it would
  # be policy about a legal-if-silly document rather than about an unknowable
  # identity.
  defp param_index(parameters, spec) do
    parameters
    |> Enum.map(&param_identity(&1, spec))
    |> Enum.filter(&(&1["name"] && &1["in"]))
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

  Public because read-time resolution needs the same answer: `Resolve`
  resolves a stored body's refs and then calls this function on the result,
  rather than reimplement the JSON-preferring media-type choice. Then a body
  the document inlined and a body it wrote as a Reference Object produce the
  identical `%{"required", "content_type", "schema"}` shape by construction,
  instead of by two implementations agreeing.

  Takes a Request Body Object. Anything else — a Reference Object nobody
  resolved, a marker, a scalar — is no body: `nil`.
  """
  @spec extract_body(term()) :: map() | nil
  def extract_body(nil), do: nil

  # `content` must be a map (media-type -> media object) per the OpenAPI
  # spec; a malformed non-map `content` is treated as no body at all
  # rather than raising (same lenient-ignore policy as the rest of the
  # module). Each media object under `content` must itself be a map (its
  # `schema` is read below) — a malformed non-map media object is treated
  # as a media object with no schema, rather than raising.
  def extract_body(%{"content" => content} = body) when is_map(content) do
    {content_type, media} = choose_media_type(content)

    %{
      "required" => Map.get(body, "required", false),
      "content_type" => content_type,
      "schema" => if(is_map(media), do: media["schema"])
    }
  end

  def extract_body(_), do: nil

  # JSON preferred, else the first media type in key order.
  #
  # Only keys that *are* media types are eligible, and a media type always
  # holds a `/` ("application/json", "text/*", "*/*"). A key without one is
  # the residue of a Reference Object standing where the map of media types
  # belongs: `"content": {"$ref": …}` leaves `"$ref"` when nobody resolved
  # it, and `"content"` or `"schema"` when somebody did and the target was a
  # Request Body Object or a Media Type Object rather than a map of media
  # types. OpenAPI forbids a Reference Object in that position; rather than
  # fabricate a `Content-Type` header out of the wreckage we decline to name
  # one, and the body comes back `"content_type" => nil`.
  defp choose_media_type(content) do
    eligible = Enum.filter(content, fn {ct, _} -> is_binary(ct) and String.contains?(ct, "/") end)

    Enum.find(eligible, List.first(eligible) || {nil, nil}, fn {ct, _} -> ct =~ "json" end)
  end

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
