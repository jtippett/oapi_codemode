defmodule OapiCodemode.Operation do
  @moduledoc """
  One HTTP operation extracted from a spec, ready for matching and validation.

  `param_index` is the `{name, in, required}` identity of each entry in
  `parameters`, in the same order. It exists because `parameters` may hold
  Reference Objects: matching, the slim search index and the path/operation
  parameter merge all need the identity without paying for the referenced
  schema, so the identity is resolved once at decompose time and the `$ref`
  itself is kept.

  `request_body` is a union of two shapes, and callers must handle both:

    * `%{"$ref" => pointer}` — the document wrote the whole `requestBody`
      as a Reference Object. It is stored verbatim and resolved lazily at
      read time, which then applies
      `OapiCodemode.Ingest.Normalize.extract_body/1` to the target to reach
      the shape below.
    * `%{"required" => boolean, "content_type" => string | nil, "schema" =>
      term | nil}` — the extracted body: one chosen media type (JSON
      preferred) and its schema, whose own `$ref`s are still intact.

  `nil` means the operation declares no body, or declared one too malformed
  to read.

  The remaining fields are the document's own, scalar-coerced by
  `Normalize` (a value of the wrong type is dropped, never fatal):

    * `description` — the operation's long description, or nil.
    * `responses` — the Responses Object verbatim, refs intact; nil if the
      document's `responses` was not a map.
    * `deprecated` — true only for a literal `true`.
  """

  @enforce_keys [:id, :method, :path, :segments]
  defstruct [
    :id,
    :method,
    :path,
    :segments,
    :summary,
    :description,
    :responses,
    tags: [],
    parameters: [],
    param_index: [],
    request_body: nil,
    security: nil,
    deprecated: false
  ]

  @type t :: %__MODULE__{}
end
