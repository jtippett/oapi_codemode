defmodule OapiCodemode.Operation do
  @moduledoc """
  One HTTP operation extracted from a spec, ready for matching and validation.

  `param_index` is the `{name, in, required}` identity of each entry in
  `parameters`, in the same order. It exists because `parameters` may hold
  Reference Objects: matching, the slim search index and the path/operation
  parameter merge all need the identity without paying for the referenced
  schema, so the identity is resolved once at decompose time and the `$ref`
  itself is kept.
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
