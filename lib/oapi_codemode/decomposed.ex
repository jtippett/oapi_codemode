defmodule OapiCodemode.Decomposed do
  @moduledoc """
  The output of `OapiCodemode.Ingest.decompose/1`: one document taken apart
  into the pieces a `SpecStore` persists, with nothing dereferenced inline.

  The split is by provenance, because the parts have different lifetimes:

  - `canonical` / `content_hash` — the *evidence*. Minified JSON with keys
    sorted at every level, and its sha256. Every other field is an
    interpretation computed from it, so two uploads that differ only in
    formatting, key order or YAML comments are the same document and
    interpretations can be dropped and rebuilt from it.
  - `spec` — what the document says about itself: `%{title, version,
    openapi, servers, security}`, scalar-coerced (a non-string `title`,
    `version` or `openapi` is nil; a server without a string `url` is
    dropped).
  - `projection` — what *this* decomposer derived: `%{security_schemes,
    tags, operation_count, decomposer_version, index_bytes}`.
    `decomposer_version` names the interpretation, so a resolver fix that
    bumps it produces a second projection of the same evidence rather than
    mutating the first. `index_bytes` is the encoded size of the slim
    search index, computed here so the registry's cap is enforced at
    ingest rather than at loop start.
  - `operations` — `[%OapiCodemode.Operation{}]`. Payload refs (schemas,
    request bodies, responses, headers) are preserved verbatim; only the
    refs that decide *which* operations exist and how they are addressed
    are resolved during decomposition.
  - `components` — `%{kind => %{name => json}}` for the standard component
    kinds except `examples`; `x-*` extensions under `components` are
    dropped.
  """

  @enforce_keys [:canonical, :content_hash, :spec, :projection, :operations, :components]
  defstruct [:canonical, :content_hash, :spec, :projection, :operations, :components]

  @type t :: %__MODULE__{
          canonical: binary(),
          content_hash: String.t(),
          spec: %{
            title: String.t() | nil,
            version: String.t() | nil,
            openapi: String.t() | nil,
            servers: [map()],
            security: list() | nil
          },
          projection: %{
            security_schemes: map(),
            tags: [String.t()],
            operation_count: non_neg_integer(),
            decomposer_version: pos_integer(),
            index_bytes: non_neg_integer()
          },
          operations: [OapiCodemode.Operation.t()],
          components: %{String.t() => %{String.t() => term()}}
        }
end
