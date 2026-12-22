defmodule OapiCodemode.MixProject do
  use Mix.Project

  @version "0.6.0"
  @source_url "https://github.com/jtippett/oapi_codemode"

  def project do
    [
      app: :oapi_codemode,
      version: @version,
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "OpenAPI search-and-execute tools for LLM agents, Cloudflare " <>
          "code-mode style — the sandbox never sees your credentials",
      package: package(),
      source_url: @source_url,
      homepage_url: @source_url,
      docs: docs()
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md"],
      source_ref: "v#{@version}"
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:yaml_elixir, "~> 2.11"},
      {:jason, "~> 1.4"},
      {:req, "~> 0.5"},
      {:telemetry, "~> 1.2"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:plug, "~> 1.16", only: :test},
      {:stream_data, "~> 1.1", only: [:dev, :test]},
      # Optional: only needed for OapiCodemode.Executor.SafeJS (QuickJS-NG,
      # our hard fork of quicksand). Optional deps aren't pulled in by
      # consumers automatically — add ex_safejs alongside this library to
      # use SafeJS.
      {:ex_safejs, "~> 0.3.1", optional: true}
    ] ++ local_engine_deps()
  end

  # Path dep until the hardened ex_zapcode ships to hex (needs zapcode branch
  # harden/sandbox-untrusted-code pushed + rev-pinned first); then pin
  # {:ex_zapcode, "~> 0.2", optional: true}. Guarded so checkouts without the
  # local repo (CI, other machines) still compile — ZapCode tests skip there.
  defp local_engine_deps do
    zapcode = "/Users/james/Desktop/lib/ex_zapcode"

    if File.dir?(zapcode) do
      [
        {:ex_zapcode, path: zapcode, only: [:dev, :test]},
        # Forces the local NIF build for the path dep; goes away with the
        # hex pin above.
        {:rustler, ">= 0.0.0", only: [:dev, :test]}
      ]
    else
      []
    end
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      # Spelled out rather than left to hex's defaults: `lib` ships
      # `OapiCodemode.SpecStoreCase` and `Executor.Mock` on purpose (hosts run
      # the conformance suite and the mock executor against their own code),
      # while `test/support` — which `elixirc_paths/1` compiles in :test — must
      # not ship, and neither must `docs/`.
      files: ["lib", "priv", "mix.exs", "README.md", "CHANGELOG.md", "LICENSE"]
    ]
  end
end
