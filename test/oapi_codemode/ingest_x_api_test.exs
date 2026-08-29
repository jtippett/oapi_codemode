defmodule OapiCodemode.IngestXApiTest do
  @moduledoc """
  Real-world-scale ingest fixture: the X (Twitter) API v2 OpenAPI spec
  (~856KB, OpenAPI 3.0.0, 178 operations, 1491 `$ref`s — all same-document).

  This is the "tolerate dirty real specs" proof: unlike the synthetic
  clean/dirty fixtures, this is an actual vendor spec pulled from the wild,
  exercising decomposition at production scale (id derivation/dedup, the
  slim index, matcher lookups against it) end to end.
  """

  use ExUnit.Case, async: true

  @moduletag :fixture_heavy

  alias OapiCodemode.{Decomposed, Fixtures, Ingest, SpecStore, StoreFixtures}
  alias OapiCodemode.Proxy.Matcher
  alias OapiCodemode.SpecStore.OperationSummary

  @methods ~w(get post put patch delete head options)

  setup_all do
    {store, ref} = StoreFixtures.store(Fixtures.x_api())
    {:ok, meta} = SpecStore.meta(store, ref)
    {:ok, index} = SpecStore.index(store, ref)
    %{store: store, ref: ref, meta: meta, index: index}
  end

  test "decomposes without raising" do
    assert {:ok, %Decomposed{}} = Ingest.decompose(Fixtures.x_api())
  end

  test "operation count is pinned", %{meta: meta} do
    # Pinned after a first run against test/fixtures/specs/x_api.json.
    # Re-pin deliberately if the vendored spec is ever updated.
    assert meta.operation_count == 178
  end

  test "every operation has a valid id, method, and segments; ids are unique", %{index: index} do
    ids = Enum.map(index, & &1.id)

    assert length(Enum.uniq(ids)) == length(ids)

    for op <- index do
      assert is_binary(op.id) and op.id != ""
      assert op.method in @methods
      assert op.path == "/" or op.segments != []
    end
  end

  # The point of the slim index: what reaches the sandbox is a fraction of
  # the document, and it carries no refs to follow.
  test "the slim index is small, ref-free, and the size meta reported", %{
    meta: meta,
    index: index
  } do
    json = Jason.encode!(Enum.map(index, &OperationSummary.index_entry/1))

    assert byte_size(json) == meta.index_bytes
    assert meta.index_bytes < byte_size(Fixtures.x_api()) / 10
    refute json =~ ~s("$ref")
  end

  test "default base URL is the spec's server URL", %{meta: meta} do
    assert meta.default_base_url == "https://api.x.com"
  end

  test "security schemes are projected", %{meta: meta} do
    assert Map.keys(meta.security_schemes) |> Enum.sort() ==
             ["BearerToken", "OAuth2UserToken", "UserToken"]

    assert meta.security_schemes["BearerToken"]["type"] == "http"
    assert meta.security_schemes["BearerToken"]["scheme"] == "bearer"
    assert meta.security_schemes["OAuth2UserToken"]["type"] == "oauth2"
  end

  test "full decomposition completes comfortably under 5 seconds" do
    raw = Fixtures.x_api()
    t0 = System.monotonic_time()
    assert {:ok, _decomposed} = Ingest.decompose(raw)
    t1 = System.monotonic_time()

    ms = System.convert_time_unit(t1 - t0, :native, :millisecond)

    # Decomposition inlines nothing, so the 1491 same-document $refs are the
    # reader's problem, not this pass's.
    assert ms < 5_000
  end

  test "matcher finds GET /2/tweets/{id} with bound params", %{index: index} do
    assert {:ok, op, %{"id" => "12345"}} = Matcher.match(index, "get", "/2/tweets/12345")

    assert op.id == "getPostsById"
    assert op.path == "/2/tweets/{id}"
  end

  # At scale the proxy's per-request read is one operation, resolved: the
  # refs the document wrote are followed here, not at decompose time.
  test "the matched operation resolves for a request", %{store: store, ref: ref} do
    op = StoreFixtures.resolved(store, ref, "getPostsById")

    assert op.method == "get"
    refute op.parameters |> Jason.encode!() =~ ~s("$ref")
  end
end
