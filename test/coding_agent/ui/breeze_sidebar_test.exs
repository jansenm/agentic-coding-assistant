# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.BreezeSidebarTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Core.Session.{Timing, Usage}
  alias CodingAgent.UI.Breeze.Sidebar

  test "orders identity, live blocks, figures and hints" do
    panel =
      Sidebar.new(
        scope_root: "/work/demo@topic",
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

    assert hd(lines) =~ "◆ demo@topic"
    assert text =~ ~r/workspace\s+demo@topic/
    assert text =~ ~r/root\s+\/work\/demo@topic/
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
    assert index(lines, "effort") < index(lines, "tokens in")
    assert index(lines, "tokens in") < index(lines, "ctrl-t tools")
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

  defp index(lines, needle) do
    Enum.find_index(lines, &(&1 =~ needle)) ||
      flunk("missing sidebar line containing #{inspect(needle)} in #{inspect(lines)}")
  end
end
