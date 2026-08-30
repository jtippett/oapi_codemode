defmodule OapiCodemode.SpecStoreCase do
  @moduledoc """
  The `OapiCodemode.SpecStore` conformance suite.

  A store is only interchangeable if the contract is tested once and run
  against every implementation, so the tests live here — in `lib/`, not
  `test/` — and downstream repos run the same file against their own store:

      defmodule MyApp.SpecStore.EctoConformanceTest do
        use OapiCodemode.SpecStoreCase, async: true

        defp store_fixture, do: {MyApp.SpecStore.Ecto, MyApp.Repo}
      end

  The using module supplies `store_fixture/0`, returning an empty
  `{module, handle}` store. It is called inside each test, so a store that
  needs per-test setup (a checked-out sandbox connection, a fresh table)
  can build it there.

  This module brings `ExUnit.Case` in with the options passed to `use`. A
  store whose repo has its own case module can compose the two — the outer
  template's `setup` still runs, and its helpers are still in scope:

      defmodule MyApp.SpecStore.EctoConformanceTest do
        use MyApp.DataCase, async: false
        use OapiCodemode.SpecStoreCase

        defp store_fixture, do: {MyApp.SpecStore.Ecto, MyApp.Repo}
      end

  Put the `ExUnit.Case` options (`async:`) on the outer `use`, which is the
  one that registers the case; the inner `use` then joins it.

  Two things the suite asks of an implementation that are easy to miss:

    * A spec id it never issued must come back `{:error, :not_found}`, not
      raise — even one shaped nothing like its own ids. Refs outlive the
      thing that made them (a registry entry survives a DB restore), so a
      store that casts its ids needs to fail the cast softly.
    * The concurrency case calls `put/2` from spawned processes. A store
      needing per-process setup — an `Ecto` sandbox connection — should run
      the suite without `async: true` and put the sandbox in shared mode in
      `store_fixture/0`.

  What is covered, from the design's testing section: the
  `decompose → put → meta/index/operation/components` round-trip, `put` of
  a known hash, a bumped `decomposer_version` coexisting with the old
  projection, concurrent `put` of the same hash, `pointer/4`'s byte budget
  and its array walk, missing component names absent rather than fatal,
  `:not_found` for an unknown ref or operation id, and the one filtering
  rule a store must *not* apply itself:

  > #### Decompose owns the parameter filter {: .neutral}
  >
  > The fixture's `listWidgets` declares two parameter `$ref`s, one of
  > which dangles. `OapiCodemode.Ingest.Normalize` drops the unreadable
  > identity when it builds the row, so the `param_index` a store is
  > handed is *already* what the slim index publishes:
  > `OapiCodemode.Ingest.index_entry/1` is a pure projection of the row.
  > A store persists `param_index` and hands it back — `select … ,
  > param_index` is conformant, and a store that instead re-derives the
  > list from `parameters` (which keeps both refs verbatim) fails the
  > index test here rather than surprising a caller downstream.

  What is *not* covered here, and has to be covered by the store:

    * **A real `put/2` race.** Under a shared `Ecto` sandbox the eight
      concurrent puts all borrow one connection, so they serialise and the
      second putter reads the first one's committed rows. That checks the
      idempotent path; it does not reach the unique-hash-violation-then-
      re-read path, which needs genuinely simultaneous transactions —
      `Ecto.Adapters.SQL.Sandbox.unboxed_run/2`, or per-task connection
      ownership. An `Ecto` store owes its own race test.
    * **Stale-projection rebuild.** "The spec is there but the projection
      is missing, so build it on demand" is unreachable through this
      surface: `put/2` is the only writer and it always writes both. A
      store that can end up in that state — a migration that drops
      projections, an `index_bytes` backfill — has to reach behind its own
      API to set it up, so the test belongs with the store.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      alias OapiCodemode.{Ingest, Operation, SpecStore}
      alias OapiCodemode.SpecStore.{Meta, OperationSummary}

      import OapiCodemode.SpecStoreCase

      describe "put and read back" do
        test "meta reports what the document says about itself" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          assert {:ok, %Meta{} = meta} = SpecStore.meta(store, ref)
          assert meta.title == "Conformance"
          assert meta.default_base_url == "https://conformance.example.com/v1"
          assert meta.tags == ["admin", "widgets"]
          assert meta.security == [%{"bearerAuth" => []}]

          assert meta.security_schemes == %{
                   "bearerAuth" => %{"type" => "http", "scheme" => "bearer"}
                 }

          assert meta.operation_count == 4
          assert meta.index_bytes == decomposed().projection.index_bytes
        end

        test "index carries one slim summary per operation" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          assert {:ok, index} = SpecStore.index(store, ref)
          assert Enum.all?(index, &match?(%OperationSummary{}, &1))

          # Document order, not alphabetical and not whatever order the rows
          # come back in: the fixture's operations are `get /widgets`,
          # `post /widgets`, `put /widgets/{id}`, `delete /widgets/{id}`, and
          # `index/2` says so.
          assert Enum.map(index, & &1.id) ==
                   ["listWidgets", "createWidget", "updateWidget", "deleteWidget"]

          summary = Enum.find(index, &(&1.id == "listWidgets"))
          assert summary.method == "get"
          assert summary.path == "/widgets"
          assert summary.summary == "List widgets"
          assert summary.tags == ["widgets"]

          # `param_index` is the identity of a *referenced* parameter,
          # resolved at decompose time. `listWidgets` declares two parameter
          # refs and one of them dangles, so this also pins the exclusion:
          # decompose drops the identity nobody can read, a store persists
          # what it was handed and hands it back — it does not re-derive the
          # list from `parameters`, which still carries both refs.
          assert summary.param_index == [
                   %{"name" => "limit", "in" => "query", "required" => true}
                 ]

          # `segments` is derived from `path` on the way out, not carried in
          # the JSON entry, so the proxy can match against a summary.
          assert summary.segments == ["widgets"]

          templated = Enum.find(index, &(&1.id == "updateWidget"))
          assert templated.segments == ["widgets", {:param, "id"}]
        end

        test "the index encodes to exactly the index_bytes meta reports" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())
          {:ok, index} = SpecStore.index(store, ref)

          encoded =
            index |> Enum.map(&OperationSummary.index_entry/1) |> Jason.encode!() |> byte_size()

          assert {:ok, meta} = SpecStore.meta(store, ref)
          assert encoded == meta.index_bytes
        end

        test "operation preserves payload refs verbatim" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          assert {:ok, %Operation{} = op} = SpecStore.operation(store, ref, "createWidget")
          assert op.method == "post"
          assert op.path == "/widgets"
          assert op.summary == "Create a widget"

          # The whole `requestBody` node, as the document wrote it: a store
          # neither resolves it nor picks a media type out of it. Both are
          # read-time work (`OapiCodemode.Resolve`), and a store that did
          # either would lose the ref for good.
          assert op.request_body == %{"$ref" => "#/components/requestBodies/WidgetBody"}

          assert {:ok, %Operation{} = update} = SpecStore.operation(store, ref, "updateWidget")

          assert update.request_body == %{
                   "required" => true,
                   "content" => %{
                     "application/json" => %{
                       "$ref" => "#/components/requestBodies/WidgetBody/content/application~1json"
                     }
                   }
                 }

          assert {:ok, %Operation{} = list} = SpecStore.operation(store, ref, "listWidgets")

          # Both refs, the dangling one included: `parameters` is the
          # document's own list, kept whatever it points at, so a document
          # that later resolves loses nothing. Only `param_index` — the
          # identity list — drops it (see the index test above).
          assert list.parameters == [
                   %{"$ref" => "#/components/parameters/Limit"},
                   %{"$ref" => "#/components/parameters/Nowhere"}
                 ]

          assert list.param_index == [
                   %{"name" => "limit", "in" => "query", "required" => true}
                 ]

          assert list.responses == %{
                   "200" => %{
                     "description" => "ok",
                     "content" => %{
                       "application/json" => %{
                         "schema" => %{"$ref" => "#/components/schemas/Widget"}
                       }
                     }
                   }
                 }
        end

        test "operation carries the coerced document fields" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          assert {:ok, op} = SpecStore.operation(store, ref, "deleteWidget")
          assert op.description == "Removes it for good."
          assert op.deprecated == true
          assert op.tags == ["widgets", "admin"]
          assert op.security == [%{"bearerAuth" => []}]
        end

        test "components fetches many kinds in one call" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          keys = [
            {"schemas", "Widget"},
            {"parameters", "Limit"},
            {"requestBodies", "WidgetBody"},
            {"securitySchemes", "bearerAuth"}
          ]

          assert {:ok, components} = SpecStore.components(store, ref, keys)
          assert Map.keys(components) |> Enum.sort() == Enum.sort(keys)

          assert components[{"schemas", "Widget"}] == %{
                   "type" => "object",
                   "properties" => %{"name" => %{"type" => "string"}}
                 }

          assert components[{"requestBodies", "WidgetBody"}]["content"]["application/json"][
                   "schema"
                 ] == %{"$ref" => "#/components/schemas/Widget"}
        end

        test "a boolean schema round-trips; a null component was never stored" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          keys = [{"schemas", "Anything"}, {"schemas", "Null"}]
          assert {:ok, components} = SpecStore.components(store, ref, keys)

          # OpenAPI 3.1 lets a schema be a bare boolean, so a store must hold
          # one — `true` is "anything", not a missing component.
          assert components[{"schemas", "Anything"}] == true

          # A component written as JSON `null` is dropped at decompose, so
          # there is nothing here to hand back. A store that stored it instead
          # would be writing a hole into a value nobody can resolve.
          refute Map.has_key?(components, {"schemas", "Null"})
        end

        test "component names the store does not hold are absent, not errors" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          keys = [{"schemas", "Widget"}, {"schemas", "Nope"}, {"examples", "Widget"}]

          assert {:ok, components} = SpecStore.components(store, ref, keys)
          assert Map.keys(components) == [{"schemas", "Widget"}]
        end

        test "an empty component fetch is an empty map" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          assert {:ok, components} = SpecStore.components(store, ref, [])
          assert components == %{}
        end
      end

      describe "content addressing" do
        test "putting a document the store holds returns the same ref" do
          store = store_fixture()

          assert {:ok, ref} = SpecStore.put(store, decomposed())
          assert {:ok, ^ref} = SpecStore.put(store, decomposed())

          assert {:ok, index} = SpecStore.index(store, ref)
          assert length(index) == 4
        end

        test "the same document decomposed twice is one spec" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          # Re-decomposing from differently formatted source must land on the
          # same ref: the hash names the document, not the bytes uploaded.
          {:ok, reordered} = Ingest.decompose(reordered_spec())
          assert reordered.content_hash == decomposed().content_hash
          assert {:ok, ^ref} = SpecStore.put(store, reordered)
        end

        test "concurrent puts of the same document agree on one ref" do
          store = store_fixture()

          refs =
            1..8
            |> Task.async_stream(fn _ -> SpecStore.put(store, decomposed()) end,
              max_concurrency: 8,
              ordered: false
            )
            |> Enum.map(fn {:ok, {:ok, ref}} -> ref end)

          assert [ref] = Enum.uniq(refs)

          # One document's worth of data, not eight.
          assert {:ok, index} = SpecStore.index(store, ref)
          assert length(index) == 4
          assert {:ok, meta} = SpecStore.meta(store, ref)
          assert meta.operation_count == 4

          assert {:ok, components} =
                   SpecStore.components(store, ref, [{"schemas", "Widget"}])

          assert map_size(components) == 1
        end
      end

      describe "projection versions" do
        test "a bumped decomposer_version coexists with the projection it supersedes" do
          store = store_fixture()

          {:ok, old_ref} = SpecStore.put(store, decomposed())
          {:ok, new_ref} = SpecStore.put(store, bumped(decomposed(), "deleteWidget"))

          refute new_ref == old_ref

          # The new projection saw a different interpretation of the same
          # evidence...
          assert {:ok, new_meta} = SpecStore.meta(store, new_ref)
          assert new_meta.operation_count == 3
          assert {:error, :not_found} = SpecStore.operation(store, new_ref, "deleteWidget")

          # ...and the old one still reads exactly as it did, because a
          # registry built on it is still running.
          assert {:ok, old_meta} = SpecStore.meta(store, old_ref)
          assert old_meta.operation_count == 4
          assert {:ok, %Operation{}} = SpecStore.operation(store, old_ref, "deleteWidget")
          assert {:ok, old_index} = SpecStore.index(store, old_ref)
          assert length(old_index) == 4

          assert {:ok, components} =
                   SpecStore.components(store, old_ref, [{"schemas", "Widget"}])

          assert map_size(components) == 1
        end
      end

      describe "pointer" do
        test "serves any same-document pointer from the canonical document" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          assert {:ok, %{"type" => "object"}} =
                   SpecStore.pointer(store, ref, "#/components/schemas/Widget", 100_000)
        end

        test "walks arrays and escaped tokens, so refs into paths resolve" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          pointer = "#/paths/~1widgets~1{id}/delete/parameters/0"

          assert {:ok, %{"name" => "id", "in" => "path"}} =
                   SpecStore.pointer(store, ref, pointer, 100_000)
        end

        test "a target over the byte budget is refused, not returned" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          assert {:error, :too_large} =
                   SpecStore.pointer(store, ref, "#/components/schemas/Widget", 8)

          # The budget is on the target, not the document: a small target in
          # a large document is fine.
          assert {:ok, "object"} =
                   SpecStore.pointer(store, ref, "#/components/schemas/Widget/type", 8)
        end

        test ":infinity refuses nothing" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          # `Resolve` passes `:infinity` for an unbounded read rather than
          # inventing a large number, so every store has to accept it — and
          # return the target a finite budget would have refused.
          assert {:error, :too_large} =
                   SpecStore.pointer(store, ref, "#/components/schemas/Widget", 8)

          assert {:ok, %{"type" => "object"}} =
                   SpecStore.pointer(store, ref, "#/components/schemas/Widget", :infinity)

          # Unbounded is not lenient about anything else: a pointer that names
          # nothing still names nothing.
          assert {:error, :not_found} =
                   SpecStore.pointer(store, ref, "#/components/schemas/Nope", :infinity)
        end

        test "a pointer that names nothing is not_found" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          assert {:error, :not_found} =
                   SpecStore.pointer(store, ref, "#/components/schemas/Nope", 100_000)

          assert {:error, :not_found} =
                   SpecStore.pointer(store, ref, "other.json#/components/schemas/Widget", 100_000)
        end
      end

      describe "unknown refs and ids" do
        test "every read of an unknown spec id is not_found" do
          store = store_fixture()
          {:ok, _ref} = SpecStore.put(store, decomposed())

          for ref <- unknown_spec_refs() do
            assert {:error, :not_found} = SpecStore.meta(store, ref)
            assert {:error, :not_found} = SpecStore.index(store, ref)
            assert {:error, :not_found} = SpecStore.operation(store, ref, "listWidgets")

            assert {:error, :not_found} =
                     SpecStore.components(store, ref, [{"schemas", "Widget"}])

            assert {:error, :not_found} =
                     SpecStore.pointer(store, ref, "#/components/schemas/Widget", 100_000)
          end
        end

        test "a version the store has no projection for is not_found" do
          # A store may build a *missing* projection on demand, but only for
          # a version its own decomposer produces. No version was ever put
          # here, and none can be derived, so the ref names nothing.
          store = store_fixture()
          {:ok, {spec_id, version}} = SpecStore.put(store, decomposed())
          ref = {spec_id, version + 7}

          assert {:error, :not_found} = SpecStore.meta(store, ref)
          assert {:error, :not_found} = SpecStore.index(store, ref)
          assert {:error, :not_found} = SpecStore.operation(store, ref, "listWidgets")
        end

        test "an unknown operation id is not_found" do
          store = store_fixture()
          {:ok, ref} = SpecStore.put(store, decomposed())

          assert {:error, :not_found} = SpecStore.operation(store, ref, "noSuchOperation")
        end
      end
    end
  end

  alias OapiCodemode.Ingest

  @doc """
  The suite's fixture document, decomposed.

  Small but not simple: a referenced parameter (so `param_index` has to be
  identity-resolved) beside a parameter `$ref` that dangles (so the index a
  store hands back is the filtered one), a `requestBody` written as a
  Reference Object, a second
  `requestBody` whose *media type object* is a Reference Object (the two
  shapes a store has to keep verbatim rather than extract from), refs into
  `components` from a response, a document-level security requirement and a
  resolved security scheme, an array to walk under `paths`, one operation
  carrying every coerced scalar field, a bare-boolean schema (legal in 3.1, so
  a store has to hold it) and a `null` schema (which decompose drops, so no
  store ever sees it).
  """
  @spec decomposed() :: OapiCodemode.Decomposed.t()
  def decomposed do
    {:ok, decomposed} = Ingest.decompose(spec())
    decomposed
  end

  @doc "The fixture document, as raw JSON."
  @spec spec() :: String.t()
  def spec do
    """
    {
      "openapi": "3.1.0",
      "info": { "title": "Conformance", "version": "2.0" },
      "servers": [{ "url": "https://conformance.example.com/v1" }],
      "security": [{ "bearerAuth": [] }],
      "components": {
        "securitySchemes": { "bearerAuth": { "type": "http", "scheme": "bearer" } },
        "parameters": {
          "Limit": {
            "name": "limit",
            "in": "query",
            "required": true,
            "schema": { "type": "integer" }
          }
        },
        "schemas": {
          "Widget": { "type": "object", "properties": { "name": { "type": "string" } } },
          "Anything": true,
          "Null": null
        },
        "requestBodies": {
          "WidgetBody": {
            "required": true,
            "content": {
              "application/json": { "schema": { "$ref": "#/components/schemas/Widget" } }
            }
          }
        }
      },
      "paths": {
        "/widgets": {
          "get": {
            "operationId": "listWidgets",
            "summary": "List widgets",
            "tags": ["widgets"],
            "parameters": [
              { "$ref": "#/components/parameters/Limit" },
              { "$ref": "#/components/parameters/Nowhere" }
            ],
            "responses": {
              "200": {
                "description": "ok",
                "content": {
                  "application/json": { "schema": { "$ref": "#/components/schemas/Widget" } }
                }
              }
            }
          },
          "post": {
            "operationId": "createWidget",
            "summary": "Create a widget",
            "tags": ["widgets"],
            "requestBody": { "$ref": "#/components/requestBodies/WidgetBody" },
            "responses": { "201": { "description": "created" } }
          }
        },
        "/widgets/{id}": {
          "put": {
            "operationId": "updateWidget",
            "summary": "Replace a widget",
            "tags": ["widgets"],
            "parameters": [
              { "name": "id", "in": "path", "required": true, "schema": { "type": "string" } }
            ],
            "requestBody": {
              "required": true,
              "content": {
                "application/json": {
                  "$ref": "#/components/requestBodies/WidgetBody/content/application~1json"
                }
              }
            },
            "responses": { "200": { "description": "ok" } }
          },
          "delete": {
            "operationId": "deleteWidget",
            "summary": "Delete a widget",
            "description": "Removes it for good.",
            "deprecated": true,
            "tags": ["widgets", "admin"],
            "security": [{ "bearerAuth": [] }],
            "parameters": [
              { "name": "id", "in": "path", "required": true, "schema": { "type": "string" } }
            ],
            "responses": { "204": { "description": "gone" } }
          }
        }
      }
    }
    """
  end

  @doc "The same document with every object's keys reversed, and reformatted — same hash."
  @spec reordered_spec() :: String.t()
  def reordered_spec do
    spec()
    |> Jason.decode!(objects: :ordered_objects)
    |> reverse_object_keys()
    |> Jason.encode!(pretty: true)
  end

  # A plain decode → encode has nothing to reorder: a map holds no order, so
  # whatever order it encodes in is the only one it can produce, and sorting
  # its pairs first is a no-op. `Jason.OrderedObject` does keep the document's
  # order and encodes back in it, so reversing at every level is a document
  # whose bytes are genuinely ordered differently, nesting included. Arrays
  # keep their order — reversing those would change what the document says.
  defp reverse_object_keys(%Jason.OrderedObject{values: values}) do
    values = for {key, value} <- Enum.reverse(values), do: {key, reverse_object_keys(value)}
    %Jason.OrderedObject{values: values}
  end

  defp reverse_object_keys(values) when is_list(values),
    do: Enum.map(values, &reverse_object_keys/1)

  defp reverse_object_keys(value), do: value

  @doc """
  A `%Decomposed{}` as a bumped decomposer would have produced it.

  `decomposer_version` is a module attribute, so a version bump cannot be
  simulated without recompiling; rebuilding the struct is the same thing as
  far as a store can tell. The interpretation differs too — one operation
  fewer — so that the two projections are distinguishable on read.
  """
  @spec bumped(OapiCodemode.Decomposed.t(), String.t()) :: OapiCodemode.Decomposed.t()
  def bumped(%OapiCodemode.Decomposed{} = decomposed, dropped_op_id) do
    operations = Enum.reject(decomposed.operations, &(&1.id == dropped_op_id))

    projection = %{
      decomposed.projection
      | decomposer_version: decomposed.projection.decomposer_version + 1,
        operation_count: length(operations),
        index_bytes: index_bytes(operations)
    }

    %{decomposed | operations: operations, projection: projection}
  end

  @doc """
  Refs no store can hold, in two shapes.

  The first is hash-shaped — a document nobody put, which is what a stale
  registry entry looks like. The second is nothing like an id any store
  issues, because a ref arrives from outside and a store that casts its ids
  has to fail the cast softly: `{:error, :not_found}`, not an
  `Ecto.Query.CastError` from the query planner.
  """
  @spec unknown_spec_refs() :: [OapiCodemode.SpecStore.ref()]
  def unknown_spec_refs do
    [
      {:crypto.hash(:sha256, "no such document") |> Base.encode16(case: :lower),
       Ingest.decomposer_version()},
      {{:garbage, 42}, Ingest.decomposer_version()}
    ]
  end

  defp index_bytes(operations) do
    operations |> Enum.map(&Ingest.index_entry/1) |> Jason.encode!() |> byte_size()
  end
end
