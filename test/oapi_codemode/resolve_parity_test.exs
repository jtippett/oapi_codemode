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
  it. The comparison licenses `$unresolved` on the old side **only** for refs
  that maps-only resolution genuinely could not reach and array-aware
  resolution can — computed per document, not asserted by hand — and even
  there it demands one specific value, not any value: the ref's target,
  expanded by `Deref` itself against the same document. "More resolution,
  never less" is checked, not assumed.

  The fixtures alone would not earn this file's keep: `clean_3_1` writes one
  `$ref` and `dirty_3_0` three. They are here because a real document's shape
  is not something a generator thinks of. The work is done by `x_api`
  (~1,500 ref occurrences, ~560 distinct) and by the generated spec below,
  which writes every ref shape a document can — into arrays, into `paths`,
  into unstored component kinds, partway into a component, at a Media Type
  Object, at the `content` map, at a Path Item, with siblings, dangling,
  external, and around three kinds of cycle.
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

    # The flavours are spread by arithmetic over 1,250 paths. A stride edited
    # without arithmetic in mind could take one to zero operations, and the
    # parity test above would still pass — over a document that no longer
    # writes the shape. So the shapes are counted, here, once.
    test "writes every ref shape the comparison exists for" do
      {:ok, doc} = Parser.parse(synthetic_spec())

      assert Enum.count(doc["paths"], fn {_path, item} -> Map.has_key?(item, "$ref") end) == 10
      assert map_size(doc["components"]["pathItems"]) == 10

      ops = generated_operations(doc)
      assert length(ops) == 5_000

      bodies = for op <- ops, body = op["requestBody"], do: body
      assert Enum.count(bodies, &get_in(&1, ["content", "application/json", "$ref"])) == 10
      assert Enum.count(bodies, &match?(%{"content" => %{"$ref" => _}}, &1)) == 26

      flavours =
        for op <- ops, param <- op["parameters"], param["name"] == "flavour", do: param["schema"]

      # A `$ref` with something beside it.
      assert Enum.count(flavours, &(Map.has_key?(&1, "$ref") and map_size(&1) > 1)) == 20

      refs = flavours |> Enum.flat_map(&List.wrap(&1["$ref"])) |> MapSet.new()

      for expected <- [
            "#/x-shared/0/schema",
            "#/x-shared/1/schema",
            "#/x-shared/2/schema",
            "#/components/x-extra/Thing",
            "#/paths/~1p0/get/responses/default",
            "#/components/schemas/NoSuchSchema",
            "#/components/schemas/SelfNode",
            "#/components/schemas/MutualA",
            "https://elsewhere.example.com/s.json#/Thing"
          ] do
        assert MapSet.member?(refs, expected), "no operation writes #{expected}"
      end

      # Which component these two land on is `rem/2` of the operation index, so
      # they are matched by shape rather than by name.
      for pattern <- [
            ~r{^#/components/examples/Ex\d+/value$},
            ~r{^#/components/schemas/Top\d+/properties/a$}
          ] do
        assert Enum.any?(refs, &(&1 =~ pattern)), "no operation writes #{inspect(pattern)}"
      end
    end
  end

  ## The comparison

  # Where the licensed refs' targets ride into the dereference. A key no
  # OpenAPI document would write, and `Normalize` ignores anything but `paths`.
  @probe_key "x-parity-probe"

  # Returns the document's lenient refs, so a caller can assert whether the
  # divergence was in play at all.
  defp assert_parity(raw) do
    {:ok, doc} = Parser.parse(raw)
    lenient = lenient_refs(doc)

    # The lenient refs' targets are spliced into the document under one extra
    # key and dereferenced along with everything else: `Deref`'s own walk,
    # against the same root, so what `Resolve` is held to at a licensed
    # position is *the target, expanded* — computed here rather than waved
    # through. One dereference does both jobs, and the extra key is invisible
    # to `Normalize.operations/1`, which reads `paths`.
    expanded = doc |> Map.put(@probe_key, probes(doc, lenient)) |> Deref.dereference()
    expectations = Map.fetch!(expanded, @probe_key)

    was = expanded |> Normalize.operations() |> Map.new(&{&1.id, &1})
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

        if not parity?(old, new, expectations) do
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
  # it could not walk to and `Resolve` can, the new side must hold that ref's
  # expansion — the one value the old side would have had if its walk had
  # reached it. A ref with no expectation is not licensed and must be equal.
  defp parity?(%{"$unresolved" => r} = old, new, expectations) when map_size(old) == 1 do
    case Map.fetch(expectations, r) do
      {:ok, expected} -> new == expected
      :error -> new == old
    end
  end

  defp parity?(old, new, expectations) when is_map(old) and is_map(new) do
    Map.keys(old) == Map.keys(new) and
      Enum.all?(old, fn {k, v} -> parity?(v, Map.fetch!(new, k), expectations) end)
  end

  defp parity?(old, new, expectations) when is_list(old) and is_list(new) do
    length(old) == length(new) and
      old |> Enum.zip(new) |> Enum.all?(fn {o, n} -> parity?(o, n, expectations) end)
  end

  defp parity?(old, new, _expectations), do: old === new

  # Every licensed ref resolves array-aware by construction (`lenient_refs/1`
  # selected them for it), so the match is total. The target goes in raw and
  # comes out expanded, with one caveat worth naming: expansion starts from an
  # empty ref stack here, where `Resolve` reaches the same target with the
  # enclosing refs on its stack. A licensed ref whose target cycled back
  # through its own call site would need to be compared in place instead. None
  # does — cycles here are between components, which `Deref` reached fine.
  defp probes(doc, lenient) do
    Map.new(lenient, fn r ->
      {:ok, target} = Pointer.resolve(doc, r, arrays: true)
      {r, target}
    end)
  end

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
  @flavours 13
  @flavour_stride 250

  # How many of the paths are written as Path Item Reference Objects rather
  # than as path items. Their operations live in `components/pathItems`, four
  # to a path item as everywhere else, so the operation count and every id are
  # unchanged by moving them.
  @ref_path_items 10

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
      "pathItems" => path_item_components(),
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

  # The last `@ref_path_items` paths are Reference Objects, and sibling-free
  # ones: a sibling beside a Path Item `$ref` is the *documented* divergence
  # (decompose merges it over the target, `Deref` drops it), and this file
  # asserts agreement. With nothing beside the ref the two rules describe the
  # same document, which is worth pinning — path-item refs decide which
  # operations exist at all.
  defp paths do
    for i <- 0..(@paths - 1), into: %{} do
      if ref_path_item?(i) do
        {"/p#{i}", %{"$ref" => "#/components/pathItems/PI#{i}"}}
      else
        {"/p#{i}", path_item(i)}
      end
    end
  end

  defp path_item_components do
    for i <- 0..(@paths - 1), ref_path_item?(i), into: %{}, do: {"PI#{i}", path_item(i)}
  end

  defp ref_path_item?(i), do: i >= @paths - @ref_path_items

  # Every operation the document declares, whether its path item is written in
  # place or referenced.
  defp generated_operations(doc) do
    doc["paths"]
    |> Map.values()
    |> Enum.map(fn
      %{"$ref" => "#/components/pathItems/" <> name} -> doc["components"]["pathItems"][name]
      item -> item
    end)
    |> Enum.flat_map(&(&1 |> Map.take(@methods) |> Map.values()))
  end

  defp path_item(i), do: Map.new(@methods, fn method -> {method, operation(i, method)} end)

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

  # A `$ref` with siblings beside it. Both paths drop them — `Deref` replaces
  # the whole node with the target, and the substitute pass matches on `$ref`
  # before it walks a map's keys — so the two agree, which is the point of
  # writing it down.
  defp flavour_schema(12, i),
    do: Map.merge(schema_ref(:top), %{"description" => "beside the ref", "title" => "t#{i}"})

  defp maybe_put_body(op, method, i) when method in ~w(post put),
    do: Map.put(op, "requestBody", body(i))

  defp maybe_put_body(op, _method, _i), do: op

  # A Media Type Object written as a Reference Object: legal, and the shape
  # that decided bodies are stored verbatim rather than extracted at decompose
  # time. It resolves through `pointer/4` — one whole-document decode per call
  # — so it is spread as thinly as the schema flavours.
  defp body(i) when rem(i, @flavour_stride) == 0 do
    %{
      "required" => true,
      "content" => %{
        "application/json" => %{
          "$ref" => "#/components/requestBodies/RB#{rem(i, @bodies)}/content/application~1json"
        }
      }
    }
  end

  # `content` itself a Reference Object: malformed — OpenAPI has no ref there.
  # Both paths resolve it and then find no media type to name, so both answer
  # `"content_type" => nil`; the parity assertion is what says so.
  defp body(i) when rem(i, 100) == 1,
    do: %{"required" => true, "content" => ref("requestBodies", "RB#{rem(i, @bodies)}")}

  defp body(i) when rem(i, 2) == 0, do: ref("requestBodies", "RB#{rem(i, @bodies)}")

  defp body(_i),
    do: %{
      "required" => true,
      "content" => %{"application/json" => %{"schema" => schema_ref(:top)}}
    }

  defp maybe_put_security(op, i) when rem(i, 7) == 0,
    do: Map.put(op, "security", [%{"apiKeyAuth" => ["scope#{rem(i, 3)}"]}])

  defp maybe_put_security(op, _i), do: op

  defp schema_ref(:leaf), do: ref("schemas", "Leaf#{:rand.uniform(@leaves) - 1}")
  defp schema_ref(:mid), do: ref("schemas", "Mid#{:rand.uniform(@mids) - 1}")
  defp schema_ref(:top), do: ref("schemas", "Top#{:rand.uniform(@tops) - 1}")

  defp ref(kind, name), do: %{"$ref" => "#/components/#{kind}/#{name}"}
end
