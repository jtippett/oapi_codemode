defmodule OapiCodemode.Ingest.DecomposeTest do
  use ExUnit.Case, async: true

  alias OapiCodemode.{Decomposed, Ingest}
  alias OapiCodemode.Fixtures

  defp decompose!(raw) do
    assert {:ok, %Decomposed{} = decomposed} = Ingest.decompose(raw)
    decomposed
  end

  defp json(map), do: Jason.encode!(map)

  defp op(decomposed, id), do: Enum.find(decomposed.operations, &(&1.id == id))

  # A minimal valid 3.x document with the given paths/components merged in.
  defp spec(overrides) do
    Map.merge(
      %{
        "openapi" => "3.1.0",
        "info" => %{"title" => "T", "version" => "1"},
        "paths" => %{}
      },
      overrides
    )
  end

  describe "canonical form and hash" do
    test "keys are sorted at every level and the encoding is minified" do
      decomposed =
        decompose!(
          json(%{
            "openapi" => "3.1.0",
            "paths" => %{},
            "info" => %{"version" => "1", "title" => "T"}
          })
        )

      assert decomposed.canonical ==
               ~s({"info":{"title":"T","version":"1"},"openapi":"3.1.0","paths":{}})
    end

    test "content_hash is the lowercase hex sha256 of the canonical form" do
      decomposed = decompose!(Fixtures.clean_3_1())

      assert decomposed.content_hash ==
               :crypto.hash(:sha256, decomposed.canonical) |> Base.encode16(case: :lower)
    end

    test "is stable across source key order" do
      a = decompose!(json(spec(%{"paths" => %{"/a" => %{"get" => %{"responses" => %{}}}}})))

      b =
        decompose!(
          json(%{
            "paths" => %{"/a" => %{"get" => %{"responses" => %{}}}},
            "info" => %{"version" => "1", "title" => "T"},
            "openapi" => "3.1.0"
          })
        )

      assert a.canonical == b.canonical
      assert a.content_hash == b.content_hash
    end

    test "is stable across JSON and YAML sources of the same document" do
      from_json =
        decompose!(
          json(%{
            "openapi" => "3.1.0",
            "info" => %{"title" => "T", "version" => "1"},
            "paths" => %{
              "/things" => %{
                "get" => %{
                  "operationId" => "getThings",
                  "responses" => %{"200" => %{"description" => "ok"}}
                }
              }
            }
          })
        )

      from_yaml =
        decompose!("""
        openapi: "3.1.0"
        paths:
          /things:
            get:
              responses:
                "200":
                  description: ok
              operationId: getThings
        info:
          version: "1"
          title: T
        """)

      assert from_json.canonical == from_yaml.canonical
      assert from_json.content_hash == from_yaml.content_hash
    end

    test "re-decomposing the canonical form reproduces the same interpretation" do
      # The store keeps `canonical` as the evidence and rebuilds projections
      # from it, so decomposing it again must be a fixed point.
      for raw <- [Fixtures.clean_3_1(), Fixtures.dirty_3_0(), Fixtures.x_api()] do
        first = decompose!(raw)
        again = decompose!(first.canonical)

        assert again.canonical == first.canonical
        assert again.content_hash == first.content_hash
        assert again.spec == first.spec
        assert again.projection == first.projection
        assert again.operations == first.operations
        assert again.components == first.components
      end
    end

    test "keys are sorted inside objects nested in arrays" do
      # Sorting has to recurse *through* lists, not stop at them: an array of
      # parameter objects is the commonest place a spec's key order varies.
      decomposed =
        decompose!(
          json(
            spec(%{
              "paths" => %{
                "/a" => %{
                  "get" => %{
                    "responses" => %{},
                    "parameters" => [
                      %{"schema" => %{"type" => "string"}, "name" => "q", "in" => "query"},
                      %{"required" => true, "name" => "z", "in" => "path"}
                    ]
                  }
                }
              }
            })
          )
        )

      assert decomposed.canonical =~
               ~s("parameters":[{"in":"query","name":"q","schema":{"type":"string"}},) <>
                 ~s({"in":"path","name":"z","required":true}])
    end

    test "numbers, booleans and null have a stable canonical form" do
      # Scalars go through Jason so escaping and float formatting are not
      # reimplemented — this pins the forms the hash is taken over.
      raw = """
      {"openapi":"3.1.0","info":{"title":"T","version":"1"},"paths":{},
       "components":{"schemas":{"N":{"exp":1e3,"negzero":-0.0,
       "big":123456789012345678901234567890,"small":-1.5e-7,
       "yes":true,"no":false,"nothing":null}}}}
      """

      first = decompose!(raw)

      assert first.canonical =~
               ~s({"big":123456789012345678901234567890,"exp":1.0e3,"negzero":-0.0,) <>
                 ~s("no":false,"nothing":null,"small":-1.5e-7,"yes":true})

      again = decompose!(first.canonical)

      assert again.canonical == first.canonical
      assert again.content_hash == first.content_hash
    end

    test "non-ASCII keys and values are hash-stable across re-decompose" do
      first =
        decompose!(
          json(
            spec(%{
              "components" => %{"schemas" => %{"Ω" => %{"naïve" => "café"}}},
              "paths" => %{
                "/héllo/{ünïcode}" => %{
                  "get" => %{"summary" => "日本語 ✓ — ok", "responses" => %{}}
                }
              }
            })
          )
        )

      again = decompose!(first.canonical)

      assert first.canonical =~ "日本語 ✓ — ok"
      assert again.canonical == first.canonical
      assert again.content_hash == first.content_hash
      assert again.operations == first.operations
      assert again.components == first.components
    end

    test "hash changes when content changes" do
      a = decompose!(json(spec(%{})))
      b = decompose!(json(spec(%{"info" => %{"title" => "T", "version" => "2"}})))

      refute a.content_hash == b.content_hash
    end
  end

  describe "spec fields" do
    test "carry the document's own values verbatim" do
      decomposed = decompose!(Fixtures.clean_3_1())

      assert decomposed.spec.title == "Petstore"
      assert decomposed.spec.version == "1.0.0"
      assert decomposed.spec.openapi == "3.1.0"
      assert decomposed.spec.servers == [%{"url" => "https://petstore.example.com/v1"}]
      assert decomposed.spec.security == [%{"bearerAuth" => []}]
    end

    test "non-string title and version become nil" do
      decomposed = decompose!(json(spec(%{"info" => %{"title" => 42, "version" => ["1"]}})))

      assert decomposed.spec.title == nil
      assert decomposed.spec.version == nil
    end

    test "a malformed info object is tolerated" do
      decomposed = decompose!(json(spec(%{"info" => "nope"})))

      assert decomposed.spec.title == nil
      assert decomposed.spec.version == nil
    end

    test "servers entries without a string url are dropped" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "servers" => [
                %{"url" => 7},
                "nope",
                %{"url" => "https://ok.example.com"}
              ]
            })
          )
        )

      assert decomposed.spec.servers == [%{"url" => "https://ok.example.com"}]
    end

    test "a non-list servers field becomes an empty list" do
      decomposed = decompose!(json(spec(%{"servers" => "https://nope.example.com"})))

      assert decomposed.spec.servers == []
    end
  end

  describe "projection" do
    test "counts operations, unions tags and records the decomposer version" do
      decomposed = decompose!(Fixtures.clean_3_1())

      assert decomposed.projection.operation_count == 4
      assert decomposed.projection.tags == ["pets"]
      assert decomposed.projection.decomposer_version == Ingest.decomposer_version()
      assert decomposed.projection.decomposer_version == 1
    end

    test "index_bytes is the encoded size of the slim index entries" do
      # Measured through `index_entry/1` on purpose: that function is the
      # single source of the entry shape, so what the registry splices and
      # what was measured here cannot drift apart.
      decomposed = decompose!(Fixtures.clean_3_1())

      expected =
        decomposed.operations
        |> Enum.map(&Ingest.index_entry/1)
        |> Jason.encode!()
        |> byte_size()

      assert decomposed.projection.index_bytes == expected
    end

    test "index_entry carries exactly the slim-index fields" do
      decomposed = decompose!(Fixtures.clean_3_1())
      operation = hd(decomposed.operations)

      assert Ingest.index_entry(operation) == %{
               "id" => operation.id,
               "method" => operation.method,
               "path" => operation.path,
               "summary" => operation.summary,
               "tags" => operation.tags,
               "params" => operation.param_index
             }
    end

    test "security schemes have their Reference Objects resolved" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "components" => %{
                "securitySchemes" => %{
                  "bearerAuth" => %{"$ref" => "#/components/x-shared/bearer"},
                  "keyAuth" => %{"type" => "apiKey", "in" => "header", "name" => "X-Key"}
                },
                "x-shared" => %{"bearer" => %{"type" => "http", "scheme" => "bearer"}}
              }
            })
          )
        )

      assert decomposed.projection.security_schemes == %{
               "bearerAuth" => %{"type" => "http", "scheme" => "bearer"},
               "keyAuth" => %{"type" => "apiKey", "in" => "header", "name" => "X-Key"}
             }
    end

    test "an unresolvable security scheme reference is marked, not raised" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "components" => %{"securitySchemes" => %{"a" => %{"$ref" => "#/nope/nope"}}}
            })
          )
        )

      assert decomposed.projection.security_schemes == %{"a" => %{"$unresolved" => "#/nope/nope"}}
    end

    test "a self-referential security scheme is marked $unresolved, not $circular" do
      # The documented divergence from `Deref` (see `resolved_security_schemes`):
      # this walk bounds hops instead of tracking a visited set, so a cycle
      # exhausts the hops and lands on `$unresolved`.
      decomposed =
        decompose!(
          json(
            spec(%{
              "components" => %{
                "securitySchemes" => %{"a" => %{"$ref" => "#/components/securitySchemes/a"}}
              }
            })
          )
        )

      assert decomposed.projection.security_schemes == %{
               "a" => %{"$unresolved" => "#/components/securitySchemes/a"}
             }
    end

    test "a malformed securitySchemes field is tolerated" do
      decomposed = decompose!(json(spec(%{"components" => %{"securitySchemes" => "nope"}})))

      assert decomposed.projection.security_schemes == %{}
    end

    test "tags keeps only string tags, sorted and deduped" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "paths" => %{
                "/a" => %{"get" => %{"tags" => ["z", 7, "a"], "responses" => %{}}},
                "/b" => %{"get" => %{"tags" => ["a"], "responses" => %{}}}
              }
            })
          )
        )

      assert decomposed.projection.tags == ["a", "z"]
    end
  end

  describe "operations" do
    test "carry description, responses and deprecated" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "paths" => %{
                "/a" => %{
                  "get" => %{
                    "operationId" => "getA",
                    "summary" => "Get A",
                    "description" => "The long story",
                    "deprecated" => true,
                    "responses" => %{"200" => %{"description" => "ok"}}
                  }
                }
              }
            })
          )
        )

      operation = op(decomposed, "getA")

      assert operation.summary == "Get A"
      assert operation.description == "The long story"
      assert operation.deprecated == true
      assert operation.responses == %{"200" => %{"description" => "ok"}}
    end

    test "deprecated is only true for a literal true" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "paths" => %{
                "/a" => %{
                  "get" => %{"operationId" => "getA", "deprecated" => "yes", "responses" => %{}}
                },
                "/b" => %{"get" => %{"operationId" => "getB", "responses" => %{}}}
              }
            })
          )
        )

      assert op(decomposed, "getA").deprecated == false
      assert op(decomposed, "getB").deprecated == false
    end

    test "a non-string operationId is treated as absent and the id is derived" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "paths" => %{"/things" => %{"get" => %{"operationId" => 12, "responses" => %{}}}}
            })
          )
        )

      assert [operation] = decomposed.operations
      assert operation.id == "get_things"
    end

    test "non-string summary and description become nil" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "paths" => %{
                "/a" => %{
                  "get" => %{
                    "operationId" => "getA",
                    "summary" => %{},
                    "description" => 3,
                    "responses" => %{}
                  }
                }
              }
            })
          )
        )

      operation = op(decomposed, "getA")

      assert operation.summary == nil
      assert operation.description == nil
    end

    test "summary falls back to a string description" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "paths" => %{
                "/a" => %{
                  "get" => %{
                    "operationId" => "getA",
                    "description" => "Only this",
                    "responses" => %{}
                  }
                }
              }
            })
          )
        )

      assert op(decomposed, "getA").summary == "Only this"
    end

    test "tags keeps only its string elements" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "paths" => %{
                "/a" => %{
                  "get" => %{
                    "operationId" => "getA",
                    "tags" => ["ok", 1, nil, %{}],
                    "responses" => %{}
                  }
                }
              }
            })
          )
        )

      assert op(decomposed, "getA").tags == ["ok"]
    end

    test "a non-map responses field becomes nil" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "paths" => %{"/a" => %{"get" => %{"operationId" => "getA", "responses" => "ok"}}}
            })
          )
        )

      assert op(decomposed, "getA").responses == nil
    end
  end

  describe "parameter references" do
    @param_spec %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "T", "version" => "1"},
      "components" => %{
        "parameters" => %{
          "Id" => %{
            "name" => "id",
            "in" => "path",
            "required" => true,
            "schema" => %{"type" => "string"}
          },
          "Verbose" => %{"name" => "verbose", "in" => "query", "schema" => %{"type" => "boolean"}}
        }
      },
      "paths" => %{
        "/things/{id}" => %{
          "parameters" => [%{"$ref" => "#/components/parameters/Id"}],
          "get" => %{
            "operationId" => "getThing",
            "parameters" => [%{"$ref" => "#/components/parameters/Verbose"}],
            "responses" => %{}
          }
        }
      }
    }

    test "param_index records name, in and required from the referenced parameter" do
      decomposed = decompose!(json(@param_spec))
      operation = op(decomposed, "getThing")

      assert operation.param_index == [
               %{"name" => "id", "in" => "path", "required" => true},
               %{"name" => "verbose", "in" => "query", "required" => false}
             ]
    end

    test "the $ref itself is kept in parameters — nothing is inlined" do
      decomposed = decompose!(json(@param_spec))

      assert op(decomposed, "getThing").parameters == [
               %{"$ref" => "#/components/parameters/Id"},
               %{"$ref" => "#/components/parameters/Verbose"}
             ]
    end

    test "an operation-level $ref overrides a path-level parameter with the same name and in" do
      spec =
        put_in(@param_spec, ["paths", "/things/{id}", "get", "parameters"], [
          %{"$ref" => "#/components/parameters/Id"}
        ])

      decomposed = decompose!(json(spec))
      operation = op(decomposed, "getThing")

      assert operation.parameters == [%{"$ref" => "#/components/parameters/Id"}]
      assert operation.param_index == [%{"name" => "id", "in" => "path", "required" => true}]
    end

    test "a path-level $ref is overridden by an inline operation-level parameter" do
      spec =
        put_in(@param_spec, ["paths", "/things/{id}", "get", "parameters"], [
          %{
            "name" => "id",
            "in" => "path",
            "required" => true,
            "schema" => %{"type" => "integer"}
          }
        ])

      decomposed = decompose!(json(spec))
      operation = op(decomposed, "getThing")

      assert operation.parameters == [
               %{
                 "name" => "id",
                 "in" => "path",
                 "required" => true,
                 "schema" => %{"type" => "integer"}
               }
             ]

      assert operation.param_index == [%{"name" => "id", "in" => "path", "required" => true}]
    end

    # Lenient-ignore, and then kept out of the index: the identity is
    # unknowable, so there is nothing for the model to search for or the proxy
    # to match on. The `$ref` survives in `parameters` for a resolve that has
    # the target.
    test "a dangling parameter $ref does not raise, and is not indexed" do
      spec =
        put_in(@param_spec, ["paths", "/things/{id}", "get", "parameters"], [
          %{"$ref" => "#/components/parameters/Missing"}
        ])

      decomposed = decompose!(json(spec))
      operation = op(decomposed, "getThing")

      # Dropped where the row is built, not on the way out: `param_index` is
      # already the filtered list, so `index_entry/1` stays a pure projection
      # and a store can hand `param_index` straight back.
      refute Enum.any?(operation.param_index, &is_nil(&1["name"]))
      assert %{"$ref" => "#/components/parameters/Missing"} in operation.parameters

      assert Ingest.index_entry(operation)["params"] == [
               %{"name" => "id", "in" => "path", "required" => true}
             ]
    end
  end

  describe "payload refs stay lazy" do
    # The whole `requestBody` node is stored as the document wrote it — the
    # media type is chosen at read time, once, for every shape of body alike
    # (`Normalize.operations/2`, `Resolve`).
    test "the requestBody node is stored verbatim, refs and all" do
      decomposed = decompose!(Fixtures.clean_3_1())
      create = op(decomposed, "createPet")

      assert create.request_body == %{
               "required" => true,
               "content" => %{
                 "application/json" => %{"schema" => %{"$ref" => "#/components/schemas/Pet"}}
               }
             }
    end

    test "a requestBody that is itself a Reference Object is kept verbatim" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "components" => %{
                "requestBodies" => %{
                  "Thing" => %{
                    "content" => %{"application/json" => %{"schema" => %{"type" => "object"}}}
                  }
                }
              },
              "paths" => %{
                "/a" => %{
                  "post" => %{
                    "operationId" => "postA",
                    "requestBody" => %{"$ref" => "#/components/requestBodies/Thing"},
                    "responses" => %{}
                  }
                }
              }
            })
          )
        )

      assert op(decomposed, "postA").request_body == %{
               "$ref" => "#/components/requestBodies/Thing"
             }
    end

    test "a self-referential schema is not expanded" do
      decomposed = decompose!(Fixtures.dirty_3_0())
      create = op(decomposed, "post_nodes")

      assert get_in(create.request_body, ["content", "application/json", "schema"]) ==
               %{"$ref" => "#/components/schemas/Node"}

      assert decomposed.components["schemas"]["Node"]["properties"]["parent"] == %{
               "$ref" => "#/components/schemas/Node"
             }
    end
  end

  describe "components" do
    test "the standard kinds are kept verbatim" do
      decomposed = decompose!(Fixtures.clean_3_1())

      assert decomposed.components["schemas"]["Pet"]["type"] == "object"

      assert decomposed.components["securitySchemes"]["bearerAuth"] == %{
               "type" => "http",
               "scheme" => "bearer"
             }
    end

    test "examples and x-* extension keys under components are dropped" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "components" => %{
                "schemas" => %{"A" => %{"type" => "string"}},
                "examples" => %{"E" => %{"value" => 1}},
                "x-shared" => %{"S" => %{"type" => "string"}},
                "notAKind" => %{"N" => %{}}
              }
            })
          )
        )

      assert Map.keys(decomposed.components) == ["schemas"]
    end

    test "a malformed components field is tolerated" do
      decomposed = decompose!(json(spec(%{"components" => "nope"})))

      assert decomposed.components == %{}
    end

    test "a null component is dropped, a boolean schema is kept" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "components" => %{
                "schemas" => %{
                  "Bad" => nil,
                  "Anything" => true,
                  "Nothing" => false,
                  "Pet" => %{"type" => "object"}
                },
                "responses" => %{"Gone" => nil}
              }
            })
          )
        )

      # `null` has nothing a `$ref` could resolve to, and a store's component
      # value is not nullable — so the entry goes, and a kind left empty by the
      # drop goes with it.
      assert Map.keys(decomposed.components) == ["schemas"]
      assert Map.keys(decomposed.components["schemas"]) |> Enum.sort() == ~w(Anything Nothing Pet)

      # `true`/`false` are legal JSON Schemas in 3.1, not holes.
      assert decomposed.components["schemas"]["Anything"] == true
      assert decomposed.components["schemas"]["Nothing"] == false
    end
  end

  describe "path item references" do
    test "a Path Item $ref is resolved so its operations become rows" do
      decomposed =
        decompose!(
          json(
            spec(%{
              "components" => %{
                "pathItems" => %{
                  "Things" => %{
                    "get" => %{"operationId" => "listThings", "responses" => %{}},
                    "parameters" => [%{"name" => "page", "in" => "query"}]
                  }
                }
              },
              "paths" => %{"/things" => %{"$ref" => "#/components/pathItems/Things"}}
            })
          )
        )

      operation = op(decomposed, "listThings")

      assert operation.method == "get"
      assert operation.path == "/things"
      assert operation.param_index == [%{"name" => "page", "in" => "query", "required" => false}]
    end

    test "an unresolvable Path Item $ref contributes no operations" do
      decomposed =
        decompose!(
          json(spec(%{"paths" => %{"/things" => %{"$ref" => "#/components/pathItems/Gone"}}}))
        )

      assert decomposed.operations == []
      assert decomposed.projection.operation_count == 0
    end
  end

  describe "per-node size cap" do
    @big String.duplicate("a", 1_100_000)

    test "an operation whose row exceeds 1 MB is rejected with a pointer" do
      raw =
        json(
          spec(%{
            "paths" => %{
              "/things" => %{
                "get" => %{
                  "operationId" => "getThings",
                  "parameters" => [%{"name" => "q", "in" => "query", "description" => @big}],
                  "responses" => %{}
                }
              }
            }
          })
        )

      assert {:error, {:node_too_large, "#/paths/~1things/get"}} = Ingest.decompose(raw)
    end

    test "a component that exceeds 1 MB is rejected with a pointer" do
      raw =
        json(
          spec(%{
            "components" => %{
              "schemas" => %{"Big/Name" => %{"type" => "string", "description" => @big}}
            }
          })
        )

      assert {:error, {:node_too_large, "#/components/schemas/Big~1Name"}} = Ingest.decompose(raw)
    end

    test "fields the row does not carry are dropped before measuring" do
      # The cap measures the *stored row*, not the source node (see the
      # relational spec-store design doc): an operation's `x-` extensions and
      # `callbacks` never reach a column, so a document can carry megabytes
      # of them and still be storable. A component, which is stored whole,
      # gets no such reprieve.
      accepted =
        json(
          spec(%{
            "paths" => %{
              "/things" => %{
                "get" => %{
                  "operationId" => "getThings",
                  "x-huge" => @big,
                  "callbacks" => %{
                    "onEvent" => %{
                      "{$request.body#/url}" => %{
                        "post" => %{"description" => @big, "responses" => %{}}
                      }
                    }
                  },
                  "responses" => %{}
                }
              }
            }
          })
        )

      decomposed = decompose!(accepted)

      assert [operation] = decomposed.operations
      assert operation.id == "getThings"
      # Dropped from the row, not from the evidence.
      assert byte_size(decomposed.canonical) > 2 * byte_size(@big)

      rejected =
        json(
          spec(%{
            "components" => %{"schemas" => %{"Big" => %{"description" => @big}}}
          })
        )

      assert {:error, {:node_too_large, "#/components/schemas/Big"}} = Ingest.decompose(rejected)
    end

    test "a large document made of small nodes is accepted" do
      paths =
        for i <- 1..200, into: %{} do
          {"/things/#{i}",
           %{
             "get" => %{
               "operationId" => "get#{i}",
               "description" => String.duplicate("b", 20_000),
               "responses" => %{}
             }
           }}
        end

      decomposed = decompose!(json(spec(%{"paths" => paths})))

      assert decomposed.projection.operation_count == 200
    end
  end

  describe "malformed input" do
    test "a non-3.x document is rejected by the parser" do
      assert {:error, {:invalid_spec, _}} = Ingest.decompose(json(%{"swagger" => "2.0"}))
    end

    test "unparseable bytes are rejected" do
      assert {:error, {:parse_error, _}} = Ingest.decompose("{oops")
    end

    test "an unguarded raise is downgraded to {:error, {:malformed_spec, _}}" do
      assert {:error, {:malformed_spec, message}} = Ingest.decompose(collection_key_yaml("1"))
      assert is_binary(message)
      assert message =~ "cannot convert the given list to a string"
    end

    # An exception message can embed `inspect/1` of the offending value, and
    # that value is tenant-uploaded spec content: it must never be returned
    # whole.
    test "an oversized exception message is truncated, not returned whole" do
      huge = String.duplicate("a", 10_000)

      assert {:error, {:malformed_spec, message}} = Ingest.decompose(collection_key_yaml(huge))
      assert String.length(message) < 1_000
      assert String.ends_with?(message, "... (truncated)")
    end
  end

  # A YAML mapping whose *key* is itself a collection (`? {a: 1}`), which
  # `Parser.stringify_keys/1` hands to `to_string/1` — no `String.Chars`
  # implementation covers a nested collection, so it raises. Not a site
  # covered by any of the targeted lenient-ignore guards (key shape isn't
  # validated anywhere) — exactly the kind of "next unaudited crash site"
  # the backstop exists for.
  defp collection_key_yaml(key_value) do
    """
    openapi: "3.1.0"
    paths:
      ? {a: #{key_value}}
      : get:
          responses: {}
    """
  end
end
