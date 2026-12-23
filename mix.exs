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

  # One release, one target: the host. `Burrito.wrap/1` is one build step, so
  # deleting it leaves an ordinary `mix release` tarball (ADR 048).
  defp releases do
    [
      coding_agent: [
        steps: [:assemble, &Burrito.wrap/1],
        burrito: [
          targets: [
            linux: [
              os: :linux,
              cpu: :x86_64,
              # We build natively on the host. Burrito treats EVERY Linux
              # target as a cross-build and recompiles NIFs with
              # `zig cc ... -shared`; that link also leaves an unversioned
              # `NEEDED libc.so` behind, which a glibc ERTS cannot load.
              # Keep the NIFs the host build produced.
              skip_nifs: true,
              # Burrito's own ERTS is musl, and ex_ratatui (Rust, ADR 035)
              # and exqlite are glibc. Use the ERTS this build runs under:
              # the OTP root holds several `erts-*` directories and Burrito
              # takes the first. `BURRITO_CUSTOM_ERTS` overrides for a build
              # that packages a different (glibc) ERTS.
              custom_erts: custom_erts()
            ]
          ]
        ]
      ]
    ]
  end

  defp custom_erts do
    System.get_env("BURRITO_CUSTOM_ERTS") ||
      Path.join(to_string(:code.root_dir()), "erts-#{:erlang.system_info(:version)}")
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
      # Breeze TUI stack (ADR 056, phase 01 migration): pure BEAM, no NIFs.
      # ex_ratatui/rustler stay only until the Breeze-native TUI reaches
      # feature parity and is cut over.
      {:breeze, "~> 0.6.0"},
      {:termite, "~> 0.4.5"},
      {:back_breeze, "~> 0.4.5"},
      {:ex_ratatui, "~> 0.20"},
      # ex_ratatui's NIF is built from source, not the precompiled
      # artifact: the shipped v0.13.1 binary crashes (SIGSEGV through a
      # null pointer in the render NIF, 4x — see ADR 035). Forcing a
      # source build needs `:rustler` declared here explicitly; it is an
      # optional dep of ex_ratatui and optional deps are not fetched
      # transitively.
      {:rustler, "~> 0.38"},
      # YAML frontmatter for agent definitions (ADR 017/019). Pure Erlang,
      # no NIF; used directly (not via yaml_elixir, which only wraps it).
      {:yamerl, "~> 0.10"},
      # The single-binary wrapper (ADR 048). Build-time only: the app reads
      # its arguments from `:init.get_plain_arguments/0`, not from Burrito.
      {:burrito, "~> 1.5.0", runtime: false},
      # Session storage engine (ADR 020/023). SQLite has no pure-BEAM
      # driver; this is the one core-path NIF, isolated behind
      # Core.Session.Store. We use its raw `Exqlite.Sqlite3` API (not
      # ecto_sqlite3) — ADR 020 chose SQL directly, no Ecto.
      {:exqlite, "~> 0.43"}
    ]
  end
end
