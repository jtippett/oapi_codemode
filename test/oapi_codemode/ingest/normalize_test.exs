defmodule OapiCodemode.Ingest.NormalizeTest do
  use ExUnit.Case, async: true
  alias OapiCodemode.Ingest.{Parser, Deref, Normalize}
  alias OapiCodemode.Fixtures

  defp operations(fixture) do
    {:ok, spec} = Parser.parse(fixture)
    spec |> Deref.dereference() |> Normalize.operations()
  end

  test "keeps existing operationIds" do
    ops = operations(Fixtures.clean_3_1())
    assert Enum.any?(ops, &(&1.id == "listPets"))
    assert Enum.any?(ops, &(&1.id == "deletePet"))
  end

  test "derives ids from method + path when missing" do
    ops = operations(Fixtures.dirty_3_0())
    assert Enum.any?(ops, &(&1.id == "get_nodes_by_id"))
    assert Enum.any?(ops, &(&1.id == "post_nodes"))
  end

  test "parses path templates into segments" do
    ops = operations(Fixtures.clean_3_1())
    get_pet = Enum.find(ops, &(&1.id == "getPet"))
    assert get_pet.segments == ["pets", {:param, "petId"}]
    assert get_pet.method == "get"
  end

  test "captures parameters, request body schema, and tags" do
    ops = operations(Fixtures.clean_3_1())
    create = Enum.find(ops, &(&1.id == "createPet"))
    assert create.request_body["schema"]["type"] == "object"
    assert create.request_body["required"] == true
    assert create.tags == ["pets"]

    list = Enum.find(ops, &(&1.id == "listPets"))
    assert Enum.any?(list.parameters, &(&1["name"] == "limit" and &1["required"]))
  end

  describe "extract_body/1" do
    # Public so read-time resolution reaches the same shape: `Resolve`
    # resolves the stored `requestBody` node and calls this on the result,
    # instead of reimplementing the media-type choice.
    test "prefers a JSON media type and reports required and schema" do
      body = %{
        "required" => true,
        "content" => %{
          "text/plain" => %{"schema" => %{"type" => "string"}},
          "application/vnd.api+json" => %{"schema" => %{"type" => "object"}}
        }
      }

      assert Normalize.extract_body(body) == %{
               "required" => true,
               "content_type" => "application/vnd.api+json",
               "schema" => %{"type" => "object"}
             }
    end

    test "resolving a referenced body first yields the inline body's shape" do
      component = %{
        "required" => true,
        "content" => %{"application/json" => %{"schema" => %{"type" => "object"}}}
      }

      # The body a `$ref` resolves to, extracted: byte for byte what an inline
      # body of the same content produces. That equality is why `Resolve`
      # resolves and then calls this, rather than deciding either question
      # itself.
      assert Normalize.extract_body(component) == %{
               "required" => true,
               "content_type" => "application/json",
               "schema" => %{"type" => "object"}
             }
    end

    test "a missing or malformed body is nil" do
      assert Normalize.extract_body(nil) == nil
      assert Normalize.extract_body("nope") == nil
      assert Normalize.extract_body(%{"content" => "nope"}) == nil

      # A Reference Object is not a Request Body Object. Nothing hands this
      # function one any more — decomposition stores the node verbatim and
      # `Resolve` resolves before extracting — and a caller that got the
      # order wrong should see no body rather than a `$ref` masquerading as
      # one.
      assert Normalize.extract_body(%{"$ref" => "#/components/requestBodies/Thing"}) == nil
    end

    # OpenAPI's `content` is keyed by media type, and a media type always
    # holds a `/`. A key without one is the wreckage of a Reference Object
    # standing where the map of media types belongs, and no `Content-Type`
    # is invented from it.
    test "a content map with no media-type key names no content type" do
      for content <- [
            # The document's own `"content": {"$ref": …}`, unresolved.
            %{"$ref" => "#/components/requestBodies/Thing"},
            # …resolved, to a Request Body Object.
            %{"content" => %{"application/json" => %{"schema" => %{"type" => "object"}}}},
            # …resolved, to a single Media Type Object.
            %{"schema" => %{"type" => "object"}},
            # …unresolvable.
            %{"$unresolved" => "https://elsewhere.example.com/s.json#/Body"}
          ] do
        assert Normalize.extract_body(%{"required" => true, "content" => content}) ==
                 %{"required" => true, "content_type" => nil, "schema" => nil}
      end
    end

    test "a wildcard media type is still a media type" do
      body = %{"content" => %{"*/*" => %{"schema" => %{"type" => "string"}}}}

      assert Normalize.extract_body(body) == %{
               "required" => false,
               "content_type" => "*/*",
               "schema" => %{"type" => "string"}
             }
    end
  end

  describe "operations/2's :request_body option" do
    @body_spec %{
      "openapi" => "3.1.0",
      "paths" => %{
        "/things" => %{
          "post" => %{
            "operationId" => "postThing",
            "responses" => %{},
            "requestBody" => %{
              "required" => true,
              "content" => %{
                "application/json" => %{"schema" => %{"$ref" => "#/components/schemas/Thing"}}
              }
            }
          }
        }
      }
    }

    test ":extract (the default) chooses the media type now" do
      assert [op] = Normalize.operations(@body_spec)

      assert op.request_body == %{
               "required" => true,
               "content_type" => "application/json",
               "schema" => %{"$ref" => "#/components/schemas/Thing"}
             }
    end

    test ":verbatim keeps the node the document wrote" do
      assert [op] = Normalize.operations(@body_spec, request_body: :verbatim)
      assert op.request_body == @body_spec["paths"]["/things"]["post"]["requestBody"]
    end

    test ":verbatim still drops a requestBody that is not an object" do
      spec = put_in(@body_spec, ["paths", "/things", "post", "requestBody"], "nope")

      assert [op] = Normalize.operations(spec, request_body: :verbatim)
      assert op.request_body == nil
    end

    test "an unknown mode is refused" do
      assert_raise ArgumentError, fn ->
        Normalize.operations(@body_spec, request_body: :whatever)
      end
    end
  end

  test "operation-level parameter overrides a path-level parameter with the same name+in" do
    spec = %{
      "openapi" => "3.1.0",
      "paths" => %{
        "/things/{id}" => %{
          "parameters" => [
            %{"name" => "id", "in" => "path", "schema" => %{"type" => "string"}}
          ],
          "get" => %{
            "parameters" => [
              %{"name" => "id", "in" => "path", "schema" => %{"type" => "integer"}}
            ],
            "responses" => %{}
          }
        }
      }
    }

    ops = Normalize.operations(spec)
    [op] = ops
    id_params = Enum.filter(op.parameters, &(&1["name"] == "id" and &1["in"] == "path"))

    assert length(id_params) == 1
    assert hd(id_params)["schema"]["type"] == "integer"
  end

  test "deduplicates colliding ids with a numeric suffix" do
    spec = %{
      "openapi" => "3.1.0",
      "paths" => %{
        "/a" => %{"get" => %{"operationId" => "dup", "responses" => %{}}},
        "/b" => %{"get" => %{"operationId" => "dup", "responses" => %{}}}
      }
    }

    ops = Normalize.operations(spec)
    assert Enum.map(ops, & &1.id) |> Enum.sort() == ["dup", "dup_2"]
  end

  # Specs in the wild are dirty (tenant-uploaded, not authored by us): a
  # field with the wrong JSON shape must never crash ingest. Policy is
  # lenient-ignore, same as the existing `info_map` handling in Ingest —
  # a malformed value is treated as absent, not as an error.
  describe "malformed spec shapes are ignored, not raised" do
    test "path-level parameters that isn't a list is ignored" do
      spec = %{
        "openapi" => "3.1.0",
        "paths" => %{
          "/things" => %{
            "parameters" => "nope",
            "get" => %{"responses" => %{}}
          }
        }
      }

      assert [op] = Normalize.operations(spec)
      assert op.parameters == []
    end

    test "operation-level parameters that isn't a list is ignored" do
      spec = %{
        "openapi" => "3.1.0",
        "paths" => %{
          "/things" => %{
            "get" => %{"responses" => %{}, "parameters" => "nope"}
          }
        }
      }

      assert [op] = Normalize.operations(spec)
      assert op.parameters == []
    end

    test "operation tags that isn't a list is ignored" do
      spec = %{
        "openapi" => "3.1.0",
        "paths" => %{
          "/things" => %{
            "get" => %{"responses" => %{}, "tags" => "nope"}
          }
        }
      }

      assert [op] = Normalize.operations(spec)
      assert op.tags == []
    end

    test "requestBody.content that isn't a map is ignored (no body)" do
      spec = %{
        "openapi" => "3.1.0",
        "paths" => %{
          "/things" => %{
            "get" => %{"responses" => %{}, "requestBody" => %{"content" => "nope"}}
          }
        }
      }

      assert [op] = Normalize.operations(spec)
      assert op.request_body == nil
    end

    test "top-level paths that isn't a map is ignored (no operations)" do
      assert Normalize.operations(%{"openapi" => "3.1.0", "paths" => "nope"}) == []
    end

    test "top-level paths that is a list is ignored (no operations)" do
      assert Normalize.operations(%{"openapi" => "3.1.0", "paths" => ["nope"]}) == []
    end

    # Reviewer-reported (2nd pass, FEEDBACK.md 2026-08-16): a `parameters`
    # list can pass the list-shape guard above yet still contain non-map
    # elements, which crashed `param_key/1` reading `param["name"]`. The
    # malformed element is dropped; well-formed siblings are kept.
    test "a list of non-map parameter elements is ignored (path-level)" do
      spec = %{
        "openapi" => "3.1.0",
        "paths" => %{
          "/things" => %{
            "parameters" => ["nope"],
            "get" => %{"responses" => %{}}
          }
        }
      }

      assert [op] = Normalize.operations(spec)
      assert op.parameters == []
    end

    test "a list of non-map parameter elements is ignored (operation-level)" do
      spec = %{
        "openapi" => "3.1.0",
        "paths" => %{
          "/things" => %{
            "get" => %{"responses" => %{}, "parameters" => ["nope"]}
          }
        }
      }

      assert [op] = Normalize.operations(spec)
      assert op.parameters == []
    end

    test "non-map elements are dropped from an otherwise-valid parameter list" do
      spec = %{
        "openapi" => "3.1.0",
        "paths" => %{
          "/things" => %{
            "get" => %{
              "responses" => %{},
              "parameters" => ["nope", %{"name" => "id", "in" => "query"}]
            }
          }
        }
      }

      assert [op] = Normalize.operations(spec)
      assert [%{"name" => "id", "in" => "query"}] = op.parameters
    end

    # Reviewer-reported: a media object under `requestBody.content` (a
    # non-map value keyed by content-type) crashed reading `media["schema"]`.
    test "a non-map media object under requestBody.content is ignored (no schema)" do
      spec = %{
        "openapi" => "3.1.0",
        "paths" => %{
          "/things" => %{
            "post" => %{
              "responses" => %{},
              "requestBody" => %{"content" => %{"application/json" => "nope"}}
            }
          }
        }
      }

      assert [op] = Normalize.operations(spec)
      assert op.request_body["schema"] == nil
      assert op.request_body["content_type"] == "application/json"
      assert op.request_body["required"] == false
    end
  end
end
