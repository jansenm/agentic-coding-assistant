# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.BreezeSidebarTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Core.Session.{Timing, Usage}
  alias CodingAgent.UI.Breeze.Sidebar
  alias CodingAgent.UI.Format

  test "short_path compacts long paths from the left while keeping the tail" do
    assert Format.short_path("/home/u/work/demo", 80, "/home/u") == "~/work/demo"
    assert Format.short_path("/home/u", 80, "/home/u") == "~"
    assert Format.short_path(nil, 10, "/home/u") == "-"

    short =
      Format.short_path(
        "/home/u/work/agent-workspace/workspace-integration/gitspace",
        25,
        "/home/u"
      )

    assert String.length(short) <= 25
    assert String.starts_with?(short, "…")
    assert String.ends_with?(short, "gitspace")
  end

  test "fallback directory sessions show cwd instead of a fake project/topic" do
    panel =
      Sidebar.new(
        workspace: "gitspace",
        workspace_kind: :directory,
        workspace_root: "/tmp/agent-workspace/workspace-integration/gitspace",
        session_id: "session-1",
        next_agent: "build",
        model: "openai:gpt-4o",
        width: 38
      )

    lines = Sidebar.lines(panel)
    text = Enum.join(lines, "\n")

    assert hd(lines) =~ ~r/^cwd\s+/
    refute text =~ ~r/^project\s/m
    refute text =~ ~r/^topic\s/m
    assert text =~ "gitspace"

    assert Enum.all?(lines, fn line ->
             BackBreeze.Utils.string_length(line) <= 36
           end)
  end

  test "orders identity, live blocks, figures and hints" do
    panel =
      Sidebar.new(
        workspace: "demo@topic",
        sandbox: "alpha",
        session_id: "session-1234567890",
        running_agent: "plan",
        next_agent: "build",
        busy?: true,
        model: "openai:gpt-4o",
        effort: :high,
        usage: %Usage{
          input_tokens: 12_345,
          output_tokens: 678,
          cached_tokens: 500,
          last_input_tokens: 12_345,
          cost: 0.012
        },
        window: 128_000,
        soft: 64_000,
        hard: 96_000,
        window_source: :catalog,
        timing: %Timing{last: %{llm_ms: 800, tool_ms: 200}},
        todos: [%{"content" => "ship it", "status" => "in_progress"}],
        subagents: %{
          "child-1" => %{agent: "explore", model: "openai:gpt-4o", finished?: false}
        },
        active_tab: "child-1",
        provider_down?: true
      )

    lines = Sidebar.lines(panel)
    text = Enum.join(lines, "\n")

    assert hd(lines) =~ ~r/^project\s+demo$/
    assert text =~ ~r/topic\s+topic/
    refute text =~ "◆"
    refute text =~ ~r/root\s+\/work/
    assert text =~ ~r/sandbox\s+alpha/
    assert text =~ "plan running"
    assert text =~ "build next"
    assert text =~ ~r/model\s+gpt-4o/
    assert text =~ ~r/provider\s+openai/
    assert text =~ "health     ✖ unavailable"
    assert text =~ "▸ explore · openai:gpt-4o"
    assert text =~ "◐ ship it"
    assert text =~ "effort     high"
    assert text =~ ~r/tokens in\s+12\.3k/
    assert text =~ ~r/tokens out\s+678/
    assert text =~ ~r/context\s+12\.3k \(9% win\)/
    assert text =~ "soft at    64.0k tok"
    assert text =~ "hard at    96.0k tok"
    assert text =~ "last round 800 ms + 200 ms"
    assert text =~ ~r/cost\s+\$0\.0120/
    assert text =~ "/sidebar hides"

    assert index(lines, "subagents") < index(lines, "todo")
    assert index(lines, "todo") < index(lines, "effort")
    assert index(lines, "effort") < index(lines, "catalog")
    assert index(lines, "catalog") < index(lines, "tokens in")
    assert index(lines, "tokens in") < index(lines, "last round")
    assert index(lines, "last round") < index(lines, "cost")
    assert index(lines, "cost") < index(lines, "/sidebar hides")
    refute text =~ "CTRL-T Tools"
  end

  test "width_for/1 clamps the responsive sidebar width" do
    assert Sidebar.width_for(64) == 38
    assert Sidebar.width_for(100) == 38
    assert Sidebar.width_for(120) == 42
    assert Sidebar.width_for(140) == 49
    assert Sidebar.width_for(160) == 56
    assert Sidebar.width_for(220) == 56
  end

  test "layout_widths/2 is the single source of the sidebar/content split" do
    # Wide enough: the sidebar takes its clamped share, the rest is content.
    assert Sidebar.layout_widths(160, true) == %{
             sidebar?: true,
             sidebar: 56,
             content: 104
           }

    # The user hid it: content takes everything, the width never drops out.
    assert Sidebar.layout_widths(160, false) == %{
             sidebar?: false,
             sidebar: 0,
             content: 160
           }

    # Below the 64-column threshold the panel goes away even when asked for.
    assert Sidebar.layout_widths(63, true) == %{sidebar?: false, sidebar: 0, content: 63}

    # Exactly at the threshold it is shown.
    assert %{sidebar?: true, sidebar: 38, content: 26} = Sidebar.layout_widths(64, true)

    # The content column has a floor so a narrow terminal still renders.
    assert %{content: 40} = Sidebar.layout_widths(40, false)
    assert %{content: 20} = Sidebar.layout_widths(10, false)

    # An unknown terminal size falls back to the threshold, never crashes.
    assert %{sidebar?: true, sidebar: 38} = Sidebar.layout_widths(nil, true)
  end

  test "project/topic split and long values wrap instead of being truncated" do
    long_sandbox = "agentic-coding-assistant-with-a-long-sandbox-name"

    panel =
      Sidebar.new(
        workspace: "agent-workspace@workspace-integration",
        sandbox: long_sandbox,
        session_id: "tui-00MY1VA1KS5UW89CCG",
        next_agent: "build",
        model: "ollama_cloud:deepseek-v4.1-flash",
        effort: :high,
        usage: %Usage{input_tokens: 9_000, output_tokens: 47, last_input_tokens: 9_000},
        window: 300_000,
        soft: 300_000,
        hard: 450_000,
        window_source: :catalog,
        timing: %Timing{last: %{llm_ms: 874, tool_ms: 0}},
        width: Sidebar.width_for(100)
      )

    lines = Sidebar.lines(panel)
    assert Enum.all?(lines, &(BackBreeze.Utils.string_length(&1) <= 36))

    joined = lines |> Enum.map(&String.trim/1) |> Enum.join("")
    assert joined =~ "agent-workspace"
    assert joined =~ "workspace-integration"
    assert joined =~ long_sandbox
    assert joined =~ "deepseek-v4.1-flash"
    refute joined =~ "/home/mjansen"

    assert index(lines, "project") < index(lines, "topic")
    assert index(lines, "topic") < index(lines, "sandbox")
    assert index(lines, "effort") < index(lines, "catalog")
    assert index(lines, "catalog") < index(lines, "tokens in")
  end

  test "panel_lines/2 anchors the measurement block at the bottom" do
    panel =
      Sidebar.new(
        workspace: "demo@topic",
        session_id: "session-1",
        next_agent: "build",
        model: "openai:gpt-4o",
        effort: :high,
        usage: %Usage{input_tokens: 12_345, output_tokens: 678, last_input_tokens: 12_345},
        window: 128_000,
        soft: 64_000,
        hard: 96_000,
        window_source: :catalog,
        timing: %Timing{last: %{llm_ms: 800, tool_ms: 200}},
        width: Sidebar.width_for(100)
      )

    lines = Sidebar.panel_lines(panel, 30)
    assert length(lines) == 30
    assert hd(lines) =~ ~r/^project\s+demo$/
    assert index(lines, "project") < index(lines, "topic")
    assert List.last(lines) == "/sidebar hides"
    assert index(lines, "effort") < index(lines, "catalog")
    assert index(lines, "catalog") < index(lines, "tokens in")
    assert index(lines, "tokens in") > 15
  end

  test "renders sandbox badges with branch and read-only state for multi-repo workspaces" do
    panel =
      Sidebar.new(
        workspace: "demo@topic",
        sandboxes: [
          %{id: "alpha", repo: "alpha", branch: "main", read_only: false},
          %{id: "beta", repo: "beta", branch: "dev", read_only: true}
        ],
        session_id: "session-1",
        next_agent: "build",
        model: "openai:gpt-4o"
      )

    text = panel |> Sidebar.lines() |> Enum.join("\n")
    assert text =~ ~r/sandboxes\s+2 repos/
    assert text =~ "  alpha (rw)"
    assert text =~ "  beta (ro)"
    refute text =~ "@main"
    refute text =~ "@dev"
  end

  test "marks an assumed window and omits empty optional rows" do
    panel =
      Sidebar.new(
        workspace: "demo@topic",
        session_id: "session-1",
        next_agent: "build",
        model: "ollama:test-model",
        window: 500_000,
        soft: 250_000,
        hard: 436_000,
        window_source: :fallback
      )

    text = panel |> Sidebar.lines() |> Enum.join("\n")

    assert text =~ "soft at    250.0k tok (assumed)"
    refute text =~ "subagents"
    refute text =~ "todo"
    refute text =~ "cost"
    refute text =~ "cached in"
  end

  test "styled_lines/1 separates sidebar titles from values" do
    panel =
      Sidebar.new(
        workspace: "demo@topic",
        sandbox: "alpha",
        session_id: "session-1",
        next_agent: "build",
        model: "openai:gpt-4o",
        effort: :high,
        width: Sidebar.width_for(100)
      )

    styled = Sidebar.styled_lines(panel)

    project =
      Enum.find(
        styled,
        &(Enum.map(&1.parts, fn p -> p.text end) |> Enum.join() |> String.starts_with?("project"))
      )

    assert Enum.any?(project.parts, &(&1.class == "text-primary" and &1.text =~ "project"))
    assert Enum.any?(project.parts, &(&1.class == "text-muted" and &1.text == "demo"))

    section =
      Enum.find(styled, &Enum.any?(&1.parts, fn p -> String.trim(p.text) == "effort" end))

    assert Enum.any?(section.parts, &(&1.class == "text-muted" and &1.text == "high"))

    help = List.last(styled)
    assert Enum.any?(help.parts, &(&1.class == "text-accent bold" and &1.text == "/sidebar"))
    assert Enum.any?(help.parts, &(&1.class == "text" and &1.text =~ "hides"))
  end

  defp index(lines, needle) do
    Enum.find_index(lines, &(&1 =~ needle)) ||
      flunk("missing sidebar line containing #{inspect(needle)} in #{inspect(lines)}")
  end
end
