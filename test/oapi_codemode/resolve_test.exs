defmodule OapiCodemode.ResolveTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias OapiCodemode.{Ingest, Resolve, SpecStore}
  alias OapiCodemode.Ingest.{Deref, Normalize, Parser}
  alias OapiCodemode.SpecStore.ETS

  # A store wrapper that records every component and pointer read, so tests
  # can assert *how* a resolve talks to the store — one bulk `components/3`
  # per breadth-first layer — not just what it returns.
  defmodule CountingStore do
    @behaviour SpecStore

    def new(table), do: {__MODULE__, {table, start_log()}}

    def calls({__MODULE__, {_table, log}}), do: Agent.get(log, &Enum.reverse(&1))

    @doc "The wrapped table, for wrapping the same store in a second log."
    def table({__MODULE__, {table, _log}}), do: table

    @impl SpecStore
    def put({table, _log}, decomposed), do: ETS.put(table, decomposed)

    @impl SpecStore
    def meta({table, _log}, ref), do: ETS.meta(table, ref)

    @impl SpecStore
    def index({table, _log}, ref), do: ETS.index(table, ref)

    @impl SpecStore
    def operation({table, log}, ref, op_id) do
      record(log, {:operation, op_id})
      ETS.operation(table, ref, op_id)
    end

    @impl SpecStore
    def components({table, log}, ref, keys) do
      record(log, {:components, keys})
      ETS.components(table, ref, keys)
    end

    @impl SpecStore
    def pointer({table, log}, ref, pointer, max_bytes) do
      record(log, {:pointer, pointer, max_bytes})
      ETS.pointer(table, ref, pointer, max_bytes)
    end

    defp start_log do
      {:ok, log} = Agent.start_link(fn -> [] end)
      log
    end

    defp record(log, call), do: Agent.update(log, &[call | &1])
  end

  @spec_json """
  {
    "openapi": "3.0.3",
    "info": { "title": "Resolve", "version": "1" },
    "servers": [{ "url": "https://api.example.com" }],
    "x-shared": [
      { "schema": { "type": "string", "format": "uuid" } },
      { "schema": { "type": "integer", "minimum": 7 } }
    ],
    "components": {
      "securitySchemes": { "bearerAuth": { "type": "http", "scheme": "bearer" } },
      "schemas": {
        "Widget": {
          "type": "object",
          "properties": {
            "id": { "type": "string" },
            "parts": { "type": "array", "items": { "$ref": "#/components/schemas/Part" } }
          }
        },
        "Part": { "type": "object", "properties": { "code": { "type": "string" } } },
        "Node": { "type": "object", "properties": { "child": { "$ref": "#/components/schemas/Node" } } }
      },
      "parameters": {
        "Page": { "name": "page", "in": "query", "schema": { "type": "integer" } }
      },
      "requestBodies": {
        "WidgetBody": {
          "required": true,
          "content": { "application/json": { "schema": { "$ref": "#/components/schemas/Widget" } } }
        }
      },
      "responses": { "NotFound": { "description": "nope" } },
      "examples": { "Sample": { "value": { "id": "w1" } } }
    },
    "security": [{ "bearerAuth": [] }],
    "paths": {
      "/widgets": {
        "post": {
          "operationId": "createWidget",
          "parameters": [{ "$ref": "#/components/parameters/Page" }],
          "requestBody": { "$ref": "#/components/requestBodies/WidgetBody" },
          "responses": {
            "201": {
              "description": "made",
              "content": { "application/json": { "schema": { "$ref": "#/components/schemas/Widget" } } }
            },
            "404": { "$ref": "#/components/responses/NotFound" }
          }
        }
      },
      "/nodes": {
        "get": {
          "operationId": "listNodes",
          "responses": {
            "200": {
              "description": "ok",
              "content": { "application/json": { "schema": { "$ref": "#/components/schemas/Node" } } }
            }
          }
        }
      },
      "/odd": {
        "get": {
          "operationId": "oddRefs",
          "security": [{ "bearerAuth": ["read"] }],
          "parameters": [
            { "name": "array_pointer", "in": "query", "schema": { "$ref": "#/x-shared/1/schema" } },
            { "name": "unstored_kind", "in": "query", "schema": { "$ref": "#/components/examples/Sample/value" } },
            { "name": "into_paths", "in": "query", "schema": { "$ref": "#/paths/~1nodes/get/responses/200" } },
            { "name": "dangling", "in": "query", "schema": { "$ref": "#/components/schemas/Missing" } },
            { "name": "external", "in": "query", "schema": { "$ref": "https://other.example.com/s.json#/X" } }
          ],
          "responses": { "200": { "description": "ok" } }
        }
      },
      "/media": {
        "post": {
          "operationId": "mediaRef",
          "requestBody": {
            "required": true,
            "content": {
              "application/json": {
                "$ref": "#/components/requestBodies/WidgetBody/content/application~1json"
              }
            }
          },
          "responses": { "200": { "description": "ok" } }
        }
      },
      "/content": {
        "post": {
          "operationId": "contentRef",
          "requestBody": {
            "required": true,
            "content": { "$ref": "#/components/requestBodies/WidgetBody" }
          },
          "responses": { "200": { "description": "ok" } }
        }
      }
    }
  }
  """

  setup do
    {:ok, decomposed} = Ingest.decompose(@spec_json)
    table = ETS.new()
    {:ok, ref} = ETS.put(table, decomposed)
    %{store: {ETS, table}, counting: CountingStore.new(table), ref: ref}
  end

  describe "what each mode resolves" do
    test ":request resolves parameters and the request body", %{store: store, ref: ref} do
      assert {:ok, op} = Resolve.operation(store, ref, "createWidget", for: :request)

      assert op.parameters == [
               %{"name" => "page", "in" => "query", "schema" => %{"type" => "integer"}}
             ]

      assert op.request_body == %{
               "required" => true,
               "content_type" => "application/json",
               "schema" => widget_schema()
             }
    end

    test ":request carries no responses key at all", %{store: store, ref: ref} do
      assert {:ok, op} = Resolve.operation(store, ref, "createWidget", for: :request)
      refute Map.has_key?(op, :responses)
    end

    test ":describe also resolves responses", %{store: store, ref: ref} do
      assert {:ok, op} = Resolve.operation(store, ref, "createWidget", for: :describe)

      assert op.responses == %{
               "201" => %{
                 "description" => "made",
                 "content" => %{"application/json" => %{"schema" => widget_schema()}}
               },
               "404" => %{"description" => "nope"}
             }
    end

    test "identity fields and security pass through as stored", %{store: store, ref: ref} do
      assert {:ok, op} = Resolve.operation(store, ref, "oddRefs", for: :describe)

      assert op.id == "oddRefs"
      assert op.method == "get"
      assert op.path == "/odd"
      assert op.segments == ["odd"]
      assert op.security == [%{"bearerAuth" => ["read"]}]
      assert op.deprecated == false
      assert Enum.map(op.param_index, & &1["name"]) == Enum.map(op.parameters, & &1["name"])
    end

    test "for: is required and must name a mode", %{store: store, ref: ref} do
      assert_raise KeyError, fn -> Resolve.operation(store, ref, "createWidget", []) end

      assert_raise ArgumentError, fn ->
        Resolve.operation(store, ref, "createWidget", for: :everything)
      end
    end
  end

  describe "markers" do
    test "a cycle becomes $circular, named after the ref's last segment", %{
      store: store,
      ref: ref
    } do
      assert {:ok, op} = Resolve.operation(store, ref, "listNodes", for: :describe)

      assert get_in(op.responses, [
               "200",
               "content",
               "application/json",
               "schema",
               "properties",
               "child"
             ]) == %{"$circular" => "Node"}
    end

    test "a dangling component ref and an external ref both become $unresolved", %{
      store: store,
      ref: ref
    } do
      assert {:ok, op} = Resolve.operation(store, ref, "oddRefs", for: :request)

      assert schema_of(op, "dangling") == %{"$unresolved" => "#/components/schemas/Missing"}

      assert schema_of(op, "external") == %{
               "$unresolved" => "https://other.example.com/s.json#/X"
             }
    end
  end

  describe "the pointer/4 slow path" do
    test "a same-document ref that is not a stored component resolves through it", %{
      store: store,
      ref: ref
    } do
      assert {:ok, op} = Resolve.operation(store, ref, "oddRefs", for: :request)

      # An unstored component kind (`examples`) …
      assert schema_of(op, "unstored_kind") == %{"id" => "w1"}

      # … a pointer into `paths`, whose own refs keep resolving …
      assert schema_of(op, "into_paths") == %{
               "description" => "ok",
               "content" => %{
                 "application/json" => %{
                   "schema" => %{
                     "type" => "object",
                     "properties" => %{"child" => %{"$circular" => "Node"}}
                   }
                 }
               }
             }

      # … and an array-indexed pointer, which the maps-only walk never reached.
      assert schema_of(op, "array_pointer") == %{"type" => "integer", "minimum" => 7}
    end

    test "pointer reads carry the remaining budget, not the whole one", %{
      counting: counting,
      ref: ref
    } do
      assert {:ok, _op} =
               Resolve.operation(counting, ref, "oddRefs", for: :request, max_bytes: 4_000)

      budgets =
        for {:pointer, _pointer, max_bytes} <- CountingStore.calls(counting), do: max_bytes

      assert length(budgets) == 3
      assert budgets == Enum.sort(budgets, :desc)
      assert Enum.max(budgets) <= 4_000
      assert Enum.min(budgets) < 4_000
    end
  end

  describe "store reads" do
    # One bulk call per breadth-first layer, and the layers run section by
    # section — parameters, then the request body, then responses — because
    # that is what makes a `:request` read charge for exactly the prefix a
    # `:describe` read charges for. The cost of the ordering is visible here:
    # sections that could have shared a layer no longer do.
    test "components are fetched one layer at a time, section by section", %{
      counting: counting,
      ref: ref
    } do
      assert {:ok, _op} = Resolve.operation(counting, ref, "createWidget", for: :describe)

      assert CountingStore.calls(counting) == [
               {:operation, "createWidget"},
               # parameters
               {:components, [{"parameters", "Page"}]},
               # request_body, then what its component named, then what that named
               {:components, [{"requestBodies", "WidgetBody"}]},
               {:components, [{"schemas", "Widget"}]},
               {:components, [{"schemas", "Part"}]},
               # responses — `Widget` is already in the table, so only the
               # response component is read
               {:components, [{"responses", "NotFound"}]}
             ]
    end

    test "a :request read's component calls are a prefix of a :describe read's", %{
      counting: counting,
      ref: ref
    } do
      assert {:ok, _op} = Resolve.operation(counting, ref, "createWidget", for: :request)
      request_calls = CountingStore.calls(counting)

      describe = CountingStore.new(CountingStore.table(counting))
      assert {:ok, _op} = Resolve.operation(describe, ref, "createWidget", for: :describe)
      describe_calls = CountingStore.calls(describe)

      assert Enum.take(describe_calls, length(request_calls)) == request_calls
      assert length(describe_calls) > length(request_calls)
    end

    test "a layer larger than one chunk is fetched in lexical chunks" do
      {counting, ref} = wide_store(40)

      assert {:ok, op} = Resolve.operation(counting, ref, "wide", for: :request)
      assert length(op.parameters) == 40

      assert [{:operation, "wide"}, {:components, first}, {:components, second}] =
               CountingStore.calls(counting)

      assert length(first) == 32
      assert length(second) == 8

      # Lexical, so the chunk boundary falls in the same place on every run.
      names = Enum.map(first ++ second, fn {"schemas", name} -> name end)
      assert names == Enum.sort(names)
    end

    test "a spent budget stops the next chunk being fetched at all" do
      {counting, ref} = wide_store(40)

      assert {:ok, op} = Resolve.operation(counting, ref, "wide", for: :request, max_bytes: 0)

      # Not one component read: nothing that could have fit was asked for.
      assert CountingStore.calls(counting) == [{:operation, "wide"}]
      assert Enum.all?(op.parameters, &(&1["schema"] == %{"$truncated" => true}))
    end

    test "the operation read comes first, and its :not_found is a hard error", %{
      counting: counting,
      ref: ref
    } do
      assert {:error, :not_found} = Resolve.operation(counting, ref, "noSuchOp", for: :describe)
      assert CountingStore.calls(counting) == [{:operation, "noSuchOp"}]
    end

    test "an unknown ref is a hard error, never $unresolved markers", %{store: store} do
      vanished = {"0000000000000000000000000000000000000000000000000000000000000000", 1}

      assert {:error, :not_found} =
               Resolve.operation(store, vanished, "createWidget", for: :describe)
    end
  end

  describe "the byte budget" do
    @budget_spec """
    {
      "openapi": "3.0.3",
      "info": { "title": "Budget", "version": "1" },
      "components": {
        "schemas": {
          "Alpha": {
            "type": "object",
            "description": "#{String.duplicate("a", 200)}",
            "properties": { "name": { "type": "string" } }
          },
          "Zulu": { "type": "boolean" }
        }
      },
      "paths": {
        "/things": {
          "get": {
            "operationId": "getThings",
            "parameters": [
              { "name": "alpha", "in": "query", "schema": { "$ref": "#/components/schemas/Alpha" } },
              { "name": "zulu", "in": "query", "schema": { "$ref": "#/components/schemas/Zulu" } }
            ],
            "responses": { "200": { "description": "ok" } }
          }
        }
      }
    }
    """

    setup do
      {:ok, decomposed} = Ingest.decompose(@budget_spec)
      table = ETS.new()
      {:ok, ref} = ETS.put(table, decomposed)

      sizes =
        Map.new(decomposed.components["schemas"], fn {name, json} ->
          {name, json |> Jason.encode_to_iodata!() |> IO.iodata_length()}
        end)

      %{store: {ETS, table}, ref: ref, sizes: sizes}
    end

    test "everything fits when the budget covers both targets", ctx do
      budget = ctx.sizes["Alpha"] + ctx.sizes["Zulu"]

      assert {:ok, op} =
               Resolve.operation(ctx.store, ctx.ref, "getThings",
                 for: :request,
                 max_bytes: budget
               )

      assert schema_of(op, "alpha")["type"] == "object"
      assert schema_of(op, "zulu") == %{"type" => "boolean"}
    end

    test "exhaustion truncates the refs that no longer fit, in lexical order", ctx do
      assert {:ok, op} =
               Resolve.operation(ctx.store, ctx.ref, "getThings",
                 for: :request,
                 max_bytes: ctx.sizes["Alpha"]
               )

      assert schema_of(op, "alpha")["type"] == "object"
      assert schema_of(op, "zulu") == %{"$truncated" => true}
    end

    test "a zero budget truncates every ref", ctx do
      assert {:ok, op} =
               Resolve.operation(ctx.store, ctx.ref, "getThings", for: :request, max_bytes: 0)

      assert schema_of(op, "alpha") == %{"$truncated" => true}
      assert schema_of(op, "zulu") == %{"$truncated" => true}
    end

    test "the default budget is unbounded", ctx do
      assert {:ok, op} = Resolve.operation(ctx.store, ctx.ref, "getThings", for: :request)
      assert schema_of(op, "alpha")["type"] == "object"
    end

    test "max_bytes must be a byte count or :infinity", ctx do
      assert_raise ArgumentError, fn ->
        Resolve.operation(ctx.store, ctx.ref, "getThings", for: :request, max_bytes: -1)
      end
    end
  end

  describe "bodies whose refs stand in odd places" do
    # The shape that made bodies worth storing verbatim. A Reference Object
    # in place of a Media Type Object is legal, and extraction used to run at
    # decompose time on the unresolved node — reading the ref for a `schema`
    # key it does not have, so the body's schema was lost from the stored row
    # for good. The node is now stored as written, resolved, and only then
    # extracted, which is the order `Deref` had: the two paths agree.
    test "a $ref in place of a Media Type Object keeps the body schema", %{
      store: store,
      ref: ref
    } do
      assert {:ok, op} = Resolve.operation(store, ref, "mediaRef", for: :request)

      assert op.request_body == %{
               "required" => true,
               "content_type" => "application/json",
               "schema" => widget_schema()
             }

      assert op.request_body == deref_body("mediaRef")
    end

    # The documented behaviour change (`Resolve`'s moduledoc), on a document
    # OpenAPI forbids: no Reference Object may stand where the map of media
    # types belongs. Extraction used to report the resolved body object's own
    # first key — `"content"` — as the request's `Content-Type`. Nothing can
    # tell what the author meant, so nothing names a media type now; and
    # because both paths run the same `extract_body/1` over the same resolved
    # value, they agree on that.
    test "a $ref where the map of media types belongs names no content type", %{
      store: store,
      ref: ref
    } do
      assert {:ok, op} = Resolve.operation(store, ref, "contentRef", for: :request)

      assert op.request_body == %{
               "required" => true,
               "content_type" => nil,
               "schema" => nil
             }

      assert op.request_body == deref_body("contentRef")
    end
  end

  describe "the two modes" do
    # The budget property the per-section fetch order exists for: whatever a
    # `:describe` read spends on responses, it charged for parameters and the
    # request body first, in the same order and against the same table a
    # `:request` read would have. So asking for more can never return less of
    # what a request needs — at any budget, including the ones that truncate.
    property "resolve parameters and the request body identically", %{store: store, ref: ref} do
      check all(
              op_id <- member_of(~w(createWidget oddRefs mediaRef contentRef listNodes)),
              budget <- one_of([integer(0..1_500), constant(:infinity)])
            ) do
        assert {:ok, request} =
                 Resolve.operation(store, ref, op_id, for: :request, max_bytes: budget)

        assert {:ok, describe} =
                 Resolve.operation(store, ref, op_id, for: :describe, max_bytes: budget)

        assert Map.delete(describe, :responses) == request
      end
    end
  end

  # The old path's answer for one operation: dereference the whole document at
  # ingest, then extract. Computed from `Deref` rather than written out, so
  # what is asserted is the two paths' agreement (or their one documented
  # disagreement), not a copy of what the old path once did.
  defp deref_body(op_id) do
    {:ok, doc} = Parser.parse(@spec_json)

    doc
    |> Deref.dereference()
    |> Normalize.operations()
    |> Enum.find(&(&1.id == op_id))
    |> Map.fetch!(:request_body)
  end

  # One operation whose parameters name `count` distinct schema components, so
  # that a single breadth-first layer is wider than one fetch chunk.
  defp wide_store(count) do
    schemas =
      for n <- 0..(count - 1),
          into: %{},
          do: {"S#{String.pad_leading("#{n}", 2, "0")}", %{"type" => "integer", "minimum" => n}}

    parameters =
      for {name, _} <- Enum.sort(schemas),
          do: %{
            "name" => "p_#{name}",
            "in" => "query",
            "schema" => %{"$ref" => "#/components/schemas/#{name}"}
          }

    spec =
      Jason.encode!(%{
        "openapi" => "3.0.3",
        "info" => %{"title" => "Wide", "version" => "1"},
        "components" => %{"schemas" => schemas},
        "paths" => %{
          "/wide" => %{
            "get" => %{
              "operationId" => "wide",
              "parameters" => parameters,
              "responses" => %{"200" => %{"description" => "ok"}}
            }
          }
        }
      })

    {:ok, decomposed} = Ingest.decompose(spec)
    table = ETS.new()
    {:ok, ref} = ETS.put(table, decomposed)
    {CountingStore.new(table), ref}
  end

  defp schema_of(op, param_name) do
    Enum.find_value(op.parameters, fn param ->
      if param["name"] == param_name, do: param["schema"]
    end)
  end

  defp widget_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string"},
        "parts" => %{
          "type" => "array",
          "items" => %{"type" => "object", "properties" => %{"code" => %{"type" => "string"}}}
        }
      }
    }
  end
end
