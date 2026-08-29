# Integrating oapi_codemode into gentility

> **Superseded in 0.5.0 — read this note before following any step below.**
> This guide was written against 0.4.0, whose ingest dereferenced a whole
> document into an `%OapiCodemode.Artifact{}` that the host cached and handed
> to `register/4`. That type is gone. 0.5.0 binds a *store*:
> `OapiCodemode.Ingest.decompose/1` takes a document apart into rows,
> `OapiCodemode.SpecStore.put/2` stores them and returns a
> `ref = {spec_id, decomposer_version}`, and registration is
> `OapiCodemode.register(registry, name, {store, ref}, config_opts)` — a
> binding, so the registry holds no spec bytes and each request resolves only
> the operation it is about to send. The host-side ETS cache of artifacts
> described below is replaced by the store itself: `put/2` is idempotent on
> content hash, so re-registering an unchanged spec costs a `:ets.member`.
> `ingest_and_register/4` is unchanged from the outside and remains the
> one-call path for a small spec. Everything about scoping, credentials,
> tool naming and deployment still holds. Full detail: `CHANGELOG.md` and
> `OapiCodemode.SpecStore`. The steps below have been corrected for 0.5.0's
> store binding; the fuller rewrite lands with Part 2 of the gentility
> integration.

Guide for a session working in the gentility repo (locally
`~/Desktop/elixir/root`, app `:gentility` — not the gentility-* directories).
It assumes gentility context but zero oapi_codemode context. Read the
"What the library gives you" and "Library contract cheat-sheet" sections of
`docs/integration/ele.md` (sibling file) first — they apply verbatim and are
not repeated here. Host-side facts below are a cache of a 2026-08-16
exploration; verify module names against the live code.

Whenever this integration surfaces friction with the library, append an entry
to `FEEDBACK.md` in the library repo (`~/Desktop/lib/oapi_codemode`)
as you go. That log drives the library's release passes.

## Why gentility is the interesting host

Gentility already has the per-operation version of this feature: per-org
OpenAPI specs stored as adapter rows (`Gentility.Integrations.OpenAPIParser`
parsing them shallowly, `AdapterExecutor` executing calls with credentials
from Cloak-encrypted `Gentility.Integrations.Credential`), each operation
advertised to the model as a separate prefixed tool. This library supersedes
that path: a fixed three tools per bound API regardless of its operation
count, full-spec search in a sandbox, deep schema validation, one choke
point. The existing `Credential` machinery
is kept — it becomes the resolver's backend.

## Architecture decision (2026-08-16 session, superseding per-org registries): per-integration single-spec registries scoped to looper bindings

An earlier pass of this guide suggested one registry per organization. That
is now known to be wrong: gentility's authorization model for API access is
binding-is-the-grant (`looper_integrations` — a loop can only reach the
integrations explicitly bound to it), and a per-org registry would let any
loop search and call *every* org spec regardless of binding, quietly
bypassing that model. Full reasoning in
`docs/plans/2026-08-16-looper-oapi-codemode-design.md` in the gentility repo.

Instead: **one single-spec `OapiCodemode.Registry` per bound openapi
integration**, started at loop start from that looper's bound integrations
only, linked to (and dying with) the loop process. Zero bound openapi
integrations → no registries, no tools, zero overhead. Tools are named
**per API instance**, using the integration's slug verbatim as both the
registry's api name and the tool-name prefix:

- `<slug>_api_search`
- `<slug>_api_execute` (read-only)
- `<slug>_api_mutations` (all methods)

Single-spec registries mean each `<slug>_api_search` tool's description
covers exactly that one API — no cross-integration bleed, and API names stay
clean JS identifiers with no org- or org-plus-slug prefixing. The adapter
slug must already satisfy `^[A-Za-z_][A-Za-z0-9_]*$` (a valid JS identifier
and ReqLLM tool name once suffixed) — no normalization, no collision
mapping; non-conforming slugs are skipped with a logged warning, and new
openapi adapter slugs get a changeset validation to prevent them arising.

Put each spec into one long-lived `OapiCodemode.SpecStore` (a supervised
`SpecStore.ETS` table, or gentility's own Postgres-backed implementation) and
keep the `{adapter_config_id, updated_at} → ref` mapping so repeated loop
starts don't re-decompose large specs. Register with
`OapiCodemode.register(reg, slug, {store, ref}, config_opts)`;
`ingest_and_register/4` remains the one-shot path for callers with no store
of their own (it puts into a private ETS store the registry owns). A
gentility-owned store must be held to `OapiCodemode.SpecStoreCase` — the
conformance suite ships in the library's `lib/`, so
`use OapiCodemode.SpecStoreCase` in a gentility test with a `store_fixture/0`
returning `{Gentility.Integrations.SpecStore.Ecto, Gentility.Repo}` runs the
same contract tests the ETS store passes.

If a session disagrees with this scoping after seeing current code, that's a
legitimate call to relitigate with James — but write the reasoning into
FEEDBACK.md either way.

## Steps

### 1. Deps + per-loop registry infrastructure

Add `{:oapi_codemode, "~> 0.5.0"}` and `{:ex_safejs, "~> 0.3.1"}` — the
latter is the optional engine dep for `Executor.SafeJS`, the recommended
executor (step 4). At `LoopServer` start (in `handle_continue`, not `init`):
collect the looper's bound integrations whose resource is an openapi adapter
config. For each eligible one, start an unnamed single-spec
`OapiCodemode.Registry` linked to the LoopServer, and register its
`{store, ref}` binding (via `OapiCodemode.register/4` as described above)
under the integration's slug. Keep the `slug → org_integration_id`
mapping in loop state so the resolver can find the integration row from the
api name.

Done when: a loop with one bound openapi integration gets exactly one
registry holding that integration's spec, and a loop with no bound openapi
integrations starts no registries — both covered by tests.

### 2. Credential resolver

`Gentility.OapiCredentialResolver` implementing `OapiCodemode.Credentials`:
`resolve(api_name, scheme, request, context)` where `context` carries the
looper id + the api-name→integration mapping from step 1, and `request`
(new in `resolve/4`) carries the resolved destination (`method`, `base_url`,
`host`, `path`) so the resolver can enforce a spend-time allowed-hosts check
per request, not just at registration time. Per call, the resolver:

1. Re-checks the binding — `CloudLoop.integration_still_bound?/2` — so an
   unbind revokes access on the next call, even mid-`execute_api_code`.
2. Loads the credential fresh from the encrypted row (no secrets in loop
   state).
3. Checks `request.host` against `credential.allowed_hosts` (reusing the
   logic behind `AuthedRequest.check_destination/2`, not duplicating it).
4. Maps the credential's `auth_type` to `{:bearer, _}` / `{:api_key, _}` /
   `{:basic, _, _}`.

Also implement the optional `unauthorized/4` callback for the OAuth
integrations: `resolve/4` refreshes proactively when gentility knows an
expiry, but OAuth tokens get revoked and `expires_in` values lie. On an
upstream 401 the library calls `unauthorized(api_name, scheme, request,
context)` once; return `{:retry, {:bearer, fresh_token}}` and the identical
request (same body bytes, same idempotency key) is re-sent once, or `:pass`
to hand the 401 back unchanged. The credential that failed is deliberately
not an argument — the resolver minted it and can look it up, and the
library will not put a live secret into the refresh path.

Keep gentility's secrets-by-name discipline throughout: the resolver reads
the store per request; nothing persists in loop state.

Done when: resolver tests cover each auth kind, the no-longer-bound error,
the allowed-hosts rejection, and a 401 that refreshes and succeeds on the
retry.

### 3. Wire the tools into the cloud loop

Gentility's loop (`Gentility.CloudLoop.LoopServer`) dispatches tools through
a tagged-union router (builtin → adapter → mcp → tasks → integration) and
already advertises *dynamic* per-loop tools for adapters
(`build_advertised_adapter_tools/1`). Follow that dynamic path, not static
builtin modules: at loop start, for each bound openapi integration's
single-spec registry from step 1, emit its own tool trio, naming each with
the integration's slug via `:search_tool_name` / `:execute_tool_name`:

```elixir
OapiCodemode.tools(registry: reg, executor: OapiCodemode.Executor.SafeJS,
  resolver: Gentility.Integrations.OapiCredentialResolver, policy: :read_only,
  search_tool_name: "#{slug}_api_search", execute_tool_name: "#{slug}_api_execute")
++ OapiCodemode.tools(registry: reg, executor: OapiCodemode.Executor.SafeJS,
  resolver: Gentility.Integrations.OapiCredentialResolver, policy: :all,
  execute_tool_name: "#{slug}_api_mutations", include_search: false)
```

**once per integration, once per loop start**, hold the emitted defs
(closures included) in loop state for the loop's lifetime, and add a router
branch dispatching to them. Emission reads the registry —
per-loop-start is the right frequency, per-call is not. Tool handler
contract maps directly onto gentility's
`execute(args, context) :: {:ok,_} | {:error,_}` — pass
`%{context: %{looper_id: ..., api_integrations: mapping}, req_options: [...]}`
as the handler's `host_ctx`.

Both `<slug>_api_execute` and `<slug>_api_mutations` are advertised whenever
an openapi integration is bound — parity with the per-operation adapter
tools, which already allow mutations. The separate `<slug>_api_mutations`
name exists for audit visibility and a future gating hook, not because
mutations are otherwise blocked; the library's proxy independently enforces
read-only on the `_api_execute` tool, so that half of the split is real at
the wire today.

Loop-policy hooks worth wiring now: the tool context's `net_access` /
allowed-URL config should gate whether these tools are advertised at all.
The per-call API allowlist has since shipped as well — pass
`api_allowlist: [names]` in the handler's `host_ctx` and the proxy refuses
anything outside it at the dispatch boundary, with the sandbox globals
filtered to match. Descriptions are built at emission time and are not
allowlist-aware, so keep emitting per-scope definitions if a description
must not name an API the caller cannot reach.

Done when: a loop with one bound openapi integration (slug `x`) sees exactly
three new tools — `x_api_search`, `x_api_execute`, `x_api_mutations` — with
registry-derived descriptions, and a loop with no bound openapi integrations
sees none.

### 4. Deployment: nothing

`Executor.SafeJS` (ex_safejs ~> 0.3.1, QuickJS-NG as a Rustler NIF with
precompiled binaries) is the recommended executor for untrusted
model-written code: nothing to add to the prod image, a genuine hard
memory cap (typed-array bombs that escape V8's heap limit under Deno come
back as structured out-of-memory errors), and it runs exactly the
async-arrow dialect the emitted tool descriptions teach, so no prompt
changes. It's an optional dep — add `{:ex_safejs, "~> 0.3.1"}` to
gentility's mix.exs.

Two contracts to know. SafeJS's `:timeout` is a JS *compute* budget that
excludes host-callback time, so a loop that meters runs (LoopServer
deadlines, billing) should pass
`executor_opts: [wall_clock_ms: <hard ceiling>]`; the tools' default
`:max_calls` (100 per run) already bounds call-count abuse either way. And
the memory cap is a number you choose — `executor_opts: [memory_limit:
128 * 1024 * 1024]` alongside it.

`Executor.Deno` is a footnote here: take it only if a loop needs truly
concurrent `Promise.all` (SafeJS runs requests serially), and only at the
cost of a `deno` 2.x binary in the prod image. (Regex is NOT a Deno edge —
SafeJS runs it fine; the old no-regex note was quicksand-era, disproven
live 2026-08-20.)

Dev-server gotcha (hit by ele with Tidewave): Req's plug adapter hands the
endpoint a conn whose `body_params`/`params` are already fetched — empty
maps even on a bare GET. Harmless for `Plug.Parsers`, but any plug that
asserts it runs pre-parsing will raise on every proxied loopback call. If
a dev-only plug like Tidewave objects, wrap it host-side to tolerate (or
reset) an already-fetched conn.

### 5. Verify, coexist, migrate

E2e in gentility's suite: Mock-executor test for the glue, one test
through the real SafeJS sandbox (closure-plug `req_options` for stubbed
upstreams — named `Req.Test` stubs are process-scoped and won't reach the
executor's callback Tasks). Then run both paths in staging: the old
per-operation adapter tools and the new per-integration trios coexist safely
(different tool names). Migration — deprecating the per-operation
advertisement — is a later, separate decision with James once the new path
has soaked.

Done when: a real cloud loop, against a staging org with one real API
integration, answers a question that requires search → execute → summarize.

### 6. Log feedback

Same as ele's step 6: the integration is done when `FEEDBACK.md` in the
library repo reflects every piece of friction this work surfaced.
