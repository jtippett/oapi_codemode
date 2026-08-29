defmodule OapiCodemode.ResolveParityTest do
  @moduledoc """
  `Resolve` against the path it replaces, operation by operation.

  The old path dereferenced the whole document at ingest
  (`Deref.dereference/1`) and then extracted operations from the resolved
  tree (`Normalize.operations/1`). The new path stores the document with its
  `$ref`s intact and resolves one operation at read time. This file asserts
  the two produce the same `parameters`, `request_body`, `responses` and
  `security` for **every** operation of every fixture spec, and of a
  generated 5,000-operation spec built to exercise every kind of ref a
  document can write.

  It exists to pin behaviour *before* the proxy is rewired onto the store, so
  that a later regression there is a failure here rather than a wrong request
  in production.

  One divergence is permitted, in one direction only. `Deref` walked maps
  only, so a ref needing an array index (`#/x-shared/1/schema`) was
  `$unresolved`; `SpecStore.pointer/4` walks arrays, so `Resolve` resolves
  it. The comparison accepts `$unresolved` on the old side against anything
  on the new side **only** for refs that maps-only resolution genuinely could
  not reach and array-aware resolution can — computed per document, not
  asserted by hand. Every other position must be equal.
  """

  use ExUnit.Case, async: true

  alias OapiCodemode.{Fixtures, Ingest, Pointer, Resolve}
  alias OapiCodemode.Ingest.{Deref, Normalize, Parser}
  alias OapiCodemode.SpecStore.ETS

  @compared_fields [:parameters, :request_body, :responses, :security]

  for fixture <- [:clean_3_1, :dirty_3_0, :x_api] do
    test "every operation of #{fixture} resolves exactly as Deref did" do
      lenient = assert_parity(Fixtures.unquote(fixture)())

      assert lenient == [],
             "#{unquote(fixture)} was expected to hold no array-indexed refs, got: " <>
               inspect(lenient)
    end
  end

  describe "a generated 5,000-operation spec" do
    @describetag timeout: 300_000

    test "resolves exactly as Deref did, bar the array-pointer divergence" do
      raw = synthetic_spec()

      {:ok, decomposed} = Ingest.decompose(raw)
      assert decomposed.projection.operation_count == 5_000

      lenient = assert_parity(raw)

      # The divergence is real and exercised, not hypothetical: these are the
      # refs `Deref` left `$unresolved` and `Resolve` now resolves. Nothing
      # else in a 5,000-operation document full of every other ref shape
      # diverges at all.
      assert lenient == [
               "#/x-shared/0/schema",
               "#/x-shared/1/schema",
               "#/x-shared/2/schema"
             ]
    end
  end

  ## The comparison

  # Returns the document's lenient refs, so a caller can assert whether the
  # divergence was in play at all.
  defp assert_parity(raw) do
    {:ok, doc} = Parser.parse(raw)
    lenient = lenient_refs(doc)
    lenient_set = MapSet.new(lenient)

    was = doc |> Deref.dereference() |> Normalize.operations() |> Map.new(&{&1.id, &1})
    {:ok, decomposed} = Ingest.decompose(raw)

    table = ETS.new()
    {:ok, ref} = ETS.put(table, decomposed)
    store = {ETS, table}

    ids = Enum.map(decomposed.operations, & &1.id)
    assert Enum.sort(ids) == was |> Map.keys() |> Enum.sort()

    for id <- ids do
      assert {:ok, resolved} =
               Resolve.operation(store, ref, id, for: :describe, max_bytes: :infinity)

      for field <- @compared_fields do
        old = Map.fetch!(Map.fetch!(was, id), field)
        new = Map.fetch!(resolved, field)

        if not parity?(old, new, lenient_set) do
          flunk("""
          #{id} diverged on #{field}

          Deref:   #{inspect(old, limit: 30, printable_limit: 400)}
          Resolve: #{inspect(new, limit: 30, printable_limit: 400)}
          """)
        end
      end
    end

    lenient
  end

  # Equality, with the one licensed asymmetry: where `Deref` gave up on a ref
  # it could not walk to and `Resolve` can, anything is acceptable on the new
  # side. Everywhere else, structural equality.
  defp parity?(%{"$unresolved" => r} = old, new, lenient) when map_size(old) == 1,
    do: MapSet.member?(lenient, r) or new == old

  defp parity?(old, new, lenient) when is_map(old) and is_map(new) do
    Map.keys(old) == Map.keys(new) and
      Enum.all?(old, fn {k, v} -> parity?(v, Map.fetch!(new, k), lenient) end)
  end

  defp parity?(old, new, lenient) when is_list(old) and is_list(new) do
    length(old) == length(new) and
      old |> Enum.zip(new) |> Enum.all?(fn {o, n} -> parity?(o, n, lenient) end)
  end

  defp parity?(old, new, _lenient), do: old === new

  # The refs a maps-only walk cannot reach and an array-aware walk can — the
  # documented divergence, derived from the document rather than listed.
  defp lenient_refs(doc) do
    doc
    |> all_refs()
    |> Enum.filter(fn r ->
      Pointer.resolve(doc, r) == :error and
        match?({:ok, _}, Pointer.resolve(doc, r, arrays: true))
    end)
    |> Enum.sort()
  end

  defp all_refs(node) do
    node |> collect_refs() |> Enum.uniq() |> Enum.sort()
  end

  defp collect_refs(%{"$ref" => r} = map) when is_binary(r),
    do: [r | Enum.flat_map(Map.delete(map, "$ref"), fn {_k, v} -> collect_refs(v) end)]

  defp collect_refs(map) when is_map(map),
    do: Enum.flat_map(map, fn {_k, v} -> collect_refs(v) end)

  defp collect_refs(list) when is_list(list), do: Enum.flat_map(list, &collect_refs/1)
  defp collect_refs(_scalar), do: []

  ## The generated spec

  # Wide, not deep: 150 schemas in three layers with a fan-out of two, so the
  # inlined form `Deref` produces stays small, plus three explicit cycles. A
  # random deep graph would inline exponentially and the test would measure
  # the generator instead of the resolver.
  @leaves 50
  @mids 50
  @tops 50
  @params 20
  @bodies 10
  @responses 10
  @examples 5
  @shared 3
  @paths 1_250
  @methods ~w(get post put delete)

  # Every operation is resolved and compared; the *exotic* refs are spread
  # thinly on purpose. `SpecStore.ETS.pointer/4` decodes the whole canonical
  # document per call — the documented slow path — so putting a pointer ref in
  # all 5,000 operations would turn this into a benchmark of that decode
  # rather than a test of parity. One operation in `@flavour_stride` draws a
  # flavour, which still gives each of the twelve twenty independent
  # exercises; the rest reference a component schema.
  @flavours 12
  @flavour_stride 250

  defp synthetic_spec do
    :rand.seed(:exsss, {2026, 8, 30})

    %{
      "openapi" => "3.0.3",
      "info" => %{"title" => "Synthetic", "version" => "1.0.0"},
      "servers" => [%{"url" => "https://synthetic.example.com"}],
      "security" => [%{"apiKeyAuth" => []}],
      "x-shared" => shared_extension(),
      "components" => components(),
      "paths" => paths()
    }
    |> Jason.encode!()
  end

  # A top-level extension holding an array, so that `#/x-shared/<i>/schema`
  # needs an array index to resolve. This is the divergence's home.
  defp shared_extension do
    for n <- 0..(@shared - 1),
        do: %{
          "name" => "shared#{n}",
          "schema" => %{"type" => Enum.at(~w(string integer boolean), n)}
        }
  end

  defp components do
    %{
      "securitySchemes" => %{
        "apiKeyAuth" => %{"type" => "apiKey", "in" => "header", "name" => "X-Key"}
      },
      "schemas" => schemas(),
      "parameters" => parameter_components(),
      "requestBodies" => body_components(),
      "responses" => response_components(),
      # Not a stored kind: refs into it must go the `pointer/4` way.
      "examples" => example_components(),
      # Dropped entirely at decompose time: same slow path.
      "x-extra" => %{"Thing" => %{"type" => "number", "minimum" => 0}}
    }
  end

  defp schemas do
    leaves =
      for n <- 0..(@leaves - 1),
          into: %{},
          do: {"Leaf#{n}", %{"type" => "string", "description" => "leaf #{n}"}}

    mids =
      for n <- 0..(@mids - 1),
          into: %{},
          do:
            {"Mid#{n}",
             %{
               "type" => "object",
               "properties" => %{"a" => schema_ref(:leaf), "b" => schema_ref(:leaf)}
             }}

    tops =
      for n <- 0..(@tops - 1),
          into: %{},
          do:
            {"Top#{n}",
             %{
               "type" => "object",
               "required" => ["a"],
               "properties" => %{"a" => schema_ref(:mid), "b" => schema_ref(:mid)}
             }}

    cycles = %{
      "SelfNode" => %{
        "type" => "object",
        "properties" => %{"child" => ref("schemas", "SelfNode"), "leaf" => schema_ref(:leaf)}
      },
      "MutualA" => %{"type" => "object", "properties" => %{"b" => ref("schemas", "MutualB")}},
      "MutualB" => %{"type" => "object", "properties" => %{"a" => ref("schemas", "MutualA")}}
    }

    leaves |> Map.merge(mids) |> Map.merge(tops) |> Map.merge(cycles)
  end

  defp parameter_components do
    for n <- 0..(@params - 1),
        into: %{},
        do:
          {"P#{n}",
           %{
             "name" => "p#{n}",
             "in" => "query",
             "required" => rem(n, 3) == 0,
             "schema" => schema_ref(:leaf)
           }}
  end

  defp body_components do
    for n <- 0..(@bodies - 1),
        into: %{},
        do:
          {"RB#{n}",
           %{
             "required" => rem(n, 2) == 0,
             "content" => %{"application/json" => %{"schema" => schema_ref(:top)}}
           }}
  end

  defp response_components do
    for n <- 0..(@responses - 1),
        into: %{},
        do:
          {"R#{n}",
           %{
             "description" => "response #{n}",
             "content" => %{"application/json" => %{"schema" => schema_ref(:mid)}}
           }}
  end

  defp example_components do
    for n <- 0..(@examples - 1),
        into: %{},
        do: {"Ex#{n}", %{"summary" => "example #{n}", "value" => %{"type" => "string"}}}
  end

  defp paths do
    for i <- 0..(@paths - 1), into: %{} do
      {"/p#{i}", Map.new(@methods, fn method -> {method, operation(i, method)} end)}
    end
  end

  defp operation(i, method) do
    slot = rem(i * length(@methods) + Enum.find_index(@methods, &(&1 == method)), @flavour_stride)

    base = %{
      "operationId" => "op#{i}_#{method}",
      "summary" => "operation #{i} #{method}",
      "tags" => ["tag#{rem(i, 20)}"],
      "parameters" => [
        ref("parameters", "P#{rem(i, @params)}"),
        %{"name" => "flavour", "in" => "query", "schema" => param_schema(slot, i)}
      ],
      "responses" => %{
        "200" => ref("responses", "R#{rem(i, @responses)}"),
        "default" => %{
          "description" => "fallback",
          "content" => %{"application/json" => %{"schema" => schema_ref(:mid)}}
        }
      }
    }

    base
    |> maybe_put_body(method, i)
    |> maybe_put_security(i)
  end

  defp param_schema(slot, i) when slot < @flavours, do: flavour_schema(slot, i)
  defp param_schema(_ordinary_slot, _i), do: schema_ref(:top)

  # Every shape of ref a document can write, spread deterministically across
  # the 5,000 operations. The three `x-shared` entries get a flavour each
  # rather than sharing one, so the array-pointer divergence is exercised at
  # every index by construction instead of by arithmetic coincidence.
  defp flavour_schema(0, _i), do: schema_ref(:top)
  defp flavour_schema(1, i), do: %{"$ref" => "#/components/examples/Ex#{rem(i, @examples)}/value"}
  defp flavour_schema(2, _i), do: %{"$ref" => "#/components/x-extra/Thing"}
  defp flavour_schema(3, _i), do: %{"$ref" => "#/x-shared/0/schema"}
  defp flavour_schema(4, _i), do: %{"$ref" => "#/x-shared/1/schema"}
  defp flavour_schema(5, _i), do: %{"$ref" => "#/x-shared/2/schema"}
  defp flavour_schema(6, _i), do: %{"$ref" => "#/paths/~1p0/get/responses/default"}
  defp flavour_schema(7, _i), do: %{"$ref" => "#/components/schemas/NoSuchSchema"}
  defp flavour_schema(8, _i), do: %{"$ref" => "https://elsewhere.example.com/s.json#/Thing"}
  defp flavour_schema(9, _i), do: ref("schemas", "SelfNode")
  defp flavour_schema(10, _i), do: ref("schemas", "MutualA")

  defp flavour_schema(11, i),
    do: %{"$ref" => "#/components/schemas/Top#{rem(i, @tops)}/properties/a"}

  defp maybe_put_body(op, method, i) when method in ~w(post put) do
    body =
      if rem(i, 2) == 0 do
        ref("requestBodies", "RB#{rem(i, @bodies)}")
      else
        %{
          "required" => true,
          "content" => %{"application/json" => %{"schema" => schema_ref(:top)}}
        }
      end

    Map.put(op, "requestBody", body)
  end

  defp maybe_put_body(op, _method, _i), do: op

  defp maybe_put_security(op, i) when rem(i, 7) == 0,
    do: Map.put(op, "security", [%{"apiKeyAuth" => ["scope#{rem(i, 3)}"]}])

  defp maybe_put_security(op, _i), do: op

  defp schema_ref(:leaf), do: ref("schemas", "Leaf#{:rand.uniform(@leaves) - 1}")
  defp schema_ref(:mid), do: ref("schemas", "Mid#{:rand.uniform(@mids) - 1}")
  defp schema_ref(:top), do: ref("schemas", "Top#{:rand.uniform(@tops) - 1}")

  defp ref(kind, name), do: %{"$ref" => "#/components/#{kind}/#{name}"}
end
