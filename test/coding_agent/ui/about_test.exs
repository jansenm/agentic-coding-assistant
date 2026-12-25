# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.AboutTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Core.Session.Store
  alias CodingAgent.UI.About
  alias CodingAgent.UI.Breeze.Dialog

  test "formats injected environment facts as styled dialog lines" do
    facts = %{
      version: "1.2.3",
      build: "OTP release",
      runtime: "Elixir 1.20 · OTP 28 · x86_64",
      store: "/state/store.db",
      state_dir: "/state",
      config_global: "/config/coding-agent (config.toml)",
      config_project: "/work/.coding-agent (not present)",
      data_dir: "/data/coding-agent",
      log: "/state/tui.log",
      workspace: "demo@topic",
      workspace_root: "/work",
      gitspace: "/bin/gitspace · gitspace 1.0",
      sandbox: ":bwrap (available)",
      catalog: "/state/catalog.json · loaded · 2026-08-23 (10d)",
      search: "rg: /bin/rg · fd: /bin/fd"
    }

    lines = About.lines(facts: facts)
    text = Enum.map_join(lines, "\n", &Dialog.line_text/1)

    for {_key, value} <- facts do
      assert text =~ value
    end

    assert text =~ "application"
    assert text =~ "paths"
    assert text =~ "environment"
    assert Enum.all?(lines, &match?(%{spans: spans} when is_list(spans), &1))

    assert Enum.any?(lines, fn line ->
             Enum.any?(line.spans, &(&1.class == "bold text-primary"))
           end)
  end

  test "collect includes the real store and state paths" do
    facts = About.collect(workspace: "demo@topic", workspace_root: "/tmp/demo-workspace")

    assert facts.store == Store.path()
    assert facts.workspace == "demo@topic"
    assert facts.workspace_root == "/tmp/demo-workspace"
    assert facts.config_project =~ "/tmp/demo-workspace/.coding-agent"
    assert is_binary(facts.gitspace)
    assert is_binary(facts.sandbox)
    assert is_binary(facts.catalog)
  end
end
