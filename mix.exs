# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.MixProject do
  use Mix.Project

  def project do
    [
      app: :coding_agent,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      releases: releases(),
      deps: deps(),
      test_coverage: test_coverage()
    ]
  end

  # `mix test --cover` gate. The live-LLM seams (Request/ProviderHealth)
  # and the CLI entry points (Mix.Tasks.*) run only against a provider or
  # a tty and stay near 0% by design; 75% guards against broad regression
  # without pretending those modules are unit-testable.
  defp test_coverage do
    [summary: [threshold: 75]]
  end

  # One release, one target: the host. Breeze/Termite are pure BEAM, so
  # the OTP release carries ERTS and the app without a Burrito wrapper
  # (ADR 056). exqlite remains the only NIF.
  defp releases do
    [
      coding_agent: [
        include_erts: true,
        # Mix's generated start script drops args after `start`; forward
        # them as plain args so the release accepts the CLI flags/prompt.
        steps: [:assemble, &CodingAgent.Release.patch_release_start/1]
      ]
    ]
  end

  # Test-only support modules (test/support) compile into the test env:
  # shared synchronization helpers that keep the suite sleep-free.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger],
      mod: {CodingAgent.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:req_llm, "~> 1.30"},
      {:dotenvy, "~> 1.2"},
      # Breeze TUI stack (ADR 056): pure BEAM, no NIFs. Pinned to our fork
      # because the two commits we depend on are not upstream yet: the
      # ChildServer no-op-invalidation skip and the Server child-invalidation
      # coalescing (render train on subagent deltas). A `path:` dependency
      # would make devel build only on the machine that has the clone.
      {:breeze, github: "jansenm/breeze", ref: "a4b23dfe3ba94dd82e92eba9099c1404f232418f"},
      {:termite, "~> 0.4.5"},
      {:back_breeze, "~> 0.4.5"},
      # YAML frontmatter for agent definitions (ADR 017/019). Pure Erlang,
      # no NIF; used directly (not via yaml_elixir, which only wraps it).
      {:yamerl, "~> 0.10"},
      # Session storage engine (ADR 020/023). SQLite has no pure-BEAM
      # driver; this is the one core-path NIF, isolated behind
      # Core.Session.Store. We use its raw `Exqlite.Sqlite3` API (not
      # ecto_sqlite3) — ADR 020 chose SQL directly, no Ecto.
      {:exqlite, "~> 0.43"}
    ]
  end
end
