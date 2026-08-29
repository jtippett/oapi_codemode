# Changelog

## Unreleased — 0.5.0

### Added

- `OapiCodemode.Ingest.decompose/1` and `%OapiCodemode.Decomposed{}`: take a
  document apart into canonical evidence, the document's own fields, this
  decomposer's projection, one entry per operation and one per component,
  inlining nothing. Read-time resolution is the caller's job. The legacy
  whole-document `ingest/1` path is unchanged.
- `OapiCodemode.Ingest.index_entry/1`: the single definition of a slim-index
  entry. The projection's `index_bytes` is the encoded size of exactly these
  entries, so an index builder must go through it rather than rebuild the
  shape.
- `OapiCodemode.Ingest.Normalize.extract_body/1` is now public, so read-time
  resolution of a `$ref`'d `requestBody` reaches the same `%{"required",
  "content_type", "schema"}` shape as an inline body by construction.
- `OapiCodemode.Pointer.resolve/3` with `arrays: true` resolves numeric array
  index tokens (RFC 6901). Off by default; every existing caller keeps the
  maps-only walk.

### Changed

- `Operation` gained `description`, `responses`, `deprecated` and
  `param_index`. `request_body` is now a union: either a `$ref` map kept
  verbatim for lazy resolution, or the extracted media-type shape.
- **Behaviour change on malformed input.** `ingest/1` and `decompose/1` now
  share `Normalize`'s scalar coercions, which slightly changes what `ingest/1`
  does with a document that lies about its types: a non-string `operationId`
  is treated as absent (the id is derived instead of being carried through), a
  non-string `summary` or `description` becomes `nil` rather than the raw
  value, non-string elements of `tags` are dropped, and a non-list `security`
  is coerced rather than passed along. Well-formed documents are unaffected.
