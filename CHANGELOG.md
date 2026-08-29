# Changelog

## Unreleased — 0.5.0

### Added

- `OapiCodemode.Ingest.decompose/1` and `%OapiCodemode.Decomposed{}`: take a
  document apart into canonical evidence, the document's own fields, this
  decomposer's projection, one entry per operation and one per component,
  inlining nothing. Read-time resolution is the caller's job. It replaces the
  whole-document `ingest/1` path (see Removed).
- `OapiCodemode.Ingest.index_entry/1`: the single definition of a slim-index
  entry. The projection's `index_bytes` is the encoded size of exactly these
  entries, so an index builder must go through it rather than rebuild the
  shape.
- `OapiCodemode.Ingest.Normalize.extract_body/1` is now public, so read-time
  resolution of a `$ref`'d `requestBody` reaches the same `%{"required",
  "content_type", "schema"}` shape as an inline body by construction.
- `OapiCodemode.Proxy.Matcher.nearest_ids/2`: the five operation ids nearest
  a given one by Jaro distance, so `describe` can name the near miss an
  unknown id usually is (the same self-correction the matcher already offers
  a request that matches no route).
- `OapiCodemode.Pointer.resolve/3` with `arrays: true` resolves numeric array
  index tokens (RFC 6901). Off by default; every existing caller keeps the
  maps-only walk.
- `OapiCodemode.Registry.collect_unreferenced/2`: frees a projection in the
  registry's private store that no live binding names. `ingest_and_register/4`
  calls it on the one path that can strand one — the `put` landed and
  `register/4` then refused (a name that is not a JS identifier, an index too
  large, a bad idempotency header) — so a refusal leaves the store exactly as
  it found it.

### Changed

- `Operation` gained `description`, `responses`, `deprecated` and
  `param_index`. `request_body` is now a union: either a `$ref` map kept
  verbatim for lazy resolution, or the extracted media-type shape.
- `param_index` is filtered where the row is built, not where the index is
  projected: a parameter whose identity could not be resolved — a dangling
  `$ref`, a chain past the hop limit — has no entry, so `param_index` is
  exactly what the slim index publishes and `Ingest.index_entry/1` is a pure
  projection of the operation row. A store persists `param_index` and hands it
  back; it decides nothing about it. It is therefore no longer positionally
  aligned with `parameters`, which still carries every `$ref` verbatim.
  `OapiCodemode.SpecStoreCase` pins both ends.
- **Behaviour change on malformed input.** Decomposition applies `Normalize`'s
  scalar coercions throughout, which slightly changes what ingesting does with
  a document that lies about its types: a non-string `operationId`
  is treated as absent (the id is derived instead of being carried through), a
  non-string `summary` or `description` becomes `nil` rather than the raw
  value, non-string elements of `tags` are dropped, and a non-list `security`
  is coerced rather than passed along. Well-formed documents are unaffected.
- **Breaking: `OapiCodemode.register/4` binds a store, not an artifact.** It
  takes `{store, ref}` — a `OapiCodemode.SpecStore` module/handle pair and the
  `{spec_id, decomposer_version}` a `put/2` returned — and the registry holds
  that binding plus the runtime `ApiConfig` and a small cache (the slim index,
  pre-encoded for the sandbox, plus title, tags and security schemes). No spec
  bytes live in the registry, with one exception: `ingest_and_register/4` puts
  into a library-private ETS store the registry process owns (below), and those
  bytes are a store's, not a registration's — re-registering an api name
  through it frees the projection that name superseded. Registration reads the
  store exactly twice
  (`meta/2`, `index/2`) and refuses, rather than degrading, when: neither the
  config nor the document names a base URL (`:no_base_url`), the slim index
  exceeds 8 MB (`:index_too_large`), the ref names a `decomposer_version` this
  library did not derive (`{:unknown_decomposer_version, version}`), or the
  store's `index/2` does not encode to the `index_bytes` its `meta/2` reported
  (`{:index_bytes_mismatch, spliced, reported}`).
- **Breaking: `OapiCodemode.ingest/1` returns `%OapiCodemode.Decomposed{}`.**
  It is now `Ingest.decompose/1`. `ingest_and_register/4` is unchanged from the
  outside: it decomposes and `put`s into a library-private ETS store owned by
  the registry process, then registers the resulting binding.
- **Breaking: the executor callback contract is named host callbacks.**
  `env.callbacks` is a map of name to an **arity-1** function over the
  JSON-decoded argument list (`fn [api_name, opts] -> ... end`, was
  `fn api_name, opts -> ... end`), and an executor exposes each one to the
  guest as `host.<name>(...args)` — `:request` for execute runs, `:describe`
  for search runs. The `apis.<name>.request(opts)` sugar the model is taught
  is unchanged; it now forwards through `host.request`. A custom executor
  must build the `host` object and switch its callback invocation to the
  list form; a host testing with `Executor.Mock` calls
  `env.callbacks.request.([name, opts])`.
- **Breaking: `search_apis`'s `specs.<api>` global is `{operations,
  describe}`, not the dereferenced document.** `specs.<api>.operations` is
  the slim index — an array of `{id, method, path, summary, tags, params}`,
  no schemas — and `await specs.<api>.describe(id | [ids])` resolves the
  operations the model picked in full (parameter schemas, request body,
  responses, security), reading the spec store per call rather than shipping
  a document into the sandbox. Sandbox code that walked `specs.<api>.paths`
  must iterate `specs.<api>.operations` instead. `describe` is metered: at
  most 10 ids per call, one call charged per id against `:max_calls`, and
  512 KB of resolved JSON per search run, after which it answers
  `{id, error: "describe budget exhausted"}`. Refusals — an unknown id (which
  names the nearest ids), a batch too big, a spent budget, an API outside the
  call's `:api_allowlist` — are data in the result, never raised errors, and an
  array of ids always answers an array of the same length in the same order,
  one entry per id: a batch over the cap refuses per id rather than handing
  back a bare error object a `.map()` would trip over. The numbers are
  `OapiCodemode.Tools.describe_limits/0`, which the tool description reads so
  it states what the callback enforces (the worked example included, which
  slices its batch to the cap). Metering comes first: a run that has spent its
  calls or its bytes refuses further describes before touching the registry, so
  a loop of them costs no lookups.
- `OapiCodemode.Registry.private_store/1` now documents that its handle is
  collectible. The registry frees projections in that store which no live
  binding names, so a ref held where the registry cannot see it — `put`
  directly and kept, registered into a *second* registry, held across a
  re-registration of the name it was bound to — can start answering
  `{:error, :not_found}`. A stale read, never a wrong one. Hosts that want a
  retention policy of their own make their own `SpecStore.ETS`.
- `OapiCodemode.SpecStore.OperationSummary` gained `segments`, derived from
  `path` (it is not part of the JSON entry), so the proxy can match against
  the registry's cached index and resolve only the one operation it is about
  to send.

### Removed

- **Breaking: `OapiCodemode.Artifact` and the whole-document `ingest/1`
  pipeline.** Nothing dereferences a whole document at ingest any more:
  decomposition stores the pieces and `OapiCodemode.Resolve` follows the refs
  of the one operation being read.
