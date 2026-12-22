defmodule OapiCodemodeTest do
  use ExUnit.Case, async: true

  test "ingest_and_register convenience" do
    reg = start_supervised!({OapiCodemode.Registry, name: nil})

    assert :ok =
             OapiCodemode.ingest_and_register(reg, "petstore", OapiCodemode.Fixtures.clean_3_1(),
               base_url: "https://petstore.example.com/v1"
             )

    assert {:ok, _} = OapiCodemode.Registry.lookup(reg, "petstore")
  end

  test "register/4 binds a spec already in a store, without re-parsing" do
    {:ok, registry} = OapiCodemode.Registry.start_link(name: nil)
    {store, ref} = OapiCodemode.StoreFixtures.store(OapiCodemode.Fixtures.clean_3_1())

    assert :ok =
             OapiCodemode.register(registry, "petstore", {store, ref},
               base_url: "https://api.example.com"
             )

    assert {:ok, %{store: ^store, ref: ^ref}} = OapiCodemode.Registry.lookup(registry, "petstore")
  end

  test "register/4 rejects unknown config options" do
    {:ok, registry} = OapiCodemode.Registry.start_link(name: nil)
    spec = OapiCodemode.StoreFixtures.store(OapiCodemode.Fixtures.clean_3_1())

    assert {:error, {:invalid_config_option, :base_urll}} =
             OapiCodemode.register(registry, "petstore", spec, base_urll: "x")
  end

  # A typo'd config key (e.g. `bas_url` instead of `base_url`) used to raise
  # a KeyError out of struct!/2 straight into the caller — a host wiring up
  # config from user input gets a crash instead of a value it can act on.
  test "ingest_and_register returns an error tuple for an unknown config option" do
    reg = start_supervised!({OapiCodemode.Registry, name: nil})

    assert {:error, {:invalid_config_option, :bas_url}} =
             OapiCodemode.ingest_and_register(reg, "petstore", OapiCodemode.Fixtures.clean_3_1(),
               bas_url: "https://petstore.example.com/v1"
             )

    assert {:error, :unknown_api} = OapiCodemode.Registry.lookup(reg, "petstore")
  end

  describe "operations/3" do
    setup do
      reg = start_supervised!({OapiCodemode.Registry, name: nil})

      spec =
        Jason.encode!(%{
          "openapi" => "3.1.0",
          "info" => %{"title" => "Pets"},
          "servers" => [%{"url" => "https://pets.example.com"}],
          "components" => %{
            "schemas" => %{
              "Name" => %{"type" => "string"},
              "Pet" => %{"properties" => %{"name" => %{"$ref" => "#/components/schemas/Name"}}}
            }
          },
          "paths" => %{
            "/a" => %{"get" => %{"operationId" => "listPets", "tags" => ["pets"]}},
            "/b/{id}" => %{
              "put" => %{
                "operationId" => "putPet",
                "description" => "Replaces a pet.",
                "parameters" => [
                  %{
                    "name" => "id",
                    "in" => "path",
                    "required" => true,
                    "schema" => %{"$ref" => "#/components/schemas/Name"}
                  }
                ],
                "requestBody" => %{
                  "content" => %{
                    "application/json" => %{
                      "schema" => %{"$ref" => "#/components/schemas/Pet"}
                    }
                  }
                }
              }
            }
          }
        })

      :ok = OapiCodemode.ingest_and_register(reg, "pets", spec, [])
      %{reg: reg}
    end

    test "answers every operation in document order with its refs resolved", %{reg: reg} do
      assert {:ok, [%{id: "listPets", tags: ["pets"]}, put]} =
               OapiCodemode.operations(reg, "pets")

      assert %{method: "put", segments: ["b", {:param, "id"}], description: "Replaces a pet."} =
               put

      assert [%{"name" => "id", "schema" => %{"type" => "string"}}] = put.parameters

      assert put.request_body["schema"] == %{
               "properties" => %{"name" => %{"type" => "string"}}
             }
    end

    test "bounds each operation, not the API", %{reg: reg} do
      assert {:ok, [%{id: "listPets"}, put]} = OapiCodemode.operations(reg, "pets", max_bytes: 1)
      assert put.request_body["schema"] == %{"$truncated" => true}
    end

    test "refuses an API nobody registered", %{reg: reg} do
      assert OapiCodemode.operations(reg, "nope") == {:error, :unknown_api}
    end
  end

  test "tools/1 delegates to Tools.definitions" do
    reg = start_supervised!({OapiCodemode.Registry, name: nil})

    defs =
      OapiCodemode.tools(
        registry: reg,
        executor: OapiCodemode.Executor.Mock,
        resolver: OapiCodemodeTest.NoopResolver
      )

    assert length(defs) == 2
  end

  defmodule NoopResolver do
    @behaviour OapiCodemode.Credentials
    @impl true
    def resolve(_, _, _, _), do: {:ok, :none}
  end
end
