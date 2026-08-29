defmodule OapiCodemode.SpecStore.ETSConformanceTest do
  use OapiCodemode.SpecStoreCase, async: true

  alias OapiCodemode.SpecStore.ETS

  defp store_fixture, do: {ETS, ETS.new()}
end
