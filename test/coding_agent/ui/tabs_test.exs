# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.TabsTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.{Tabs, Tabs.Child}

  # The tab slice, asserted without a terminal: `UI.Tabs` reads no clock and
  # no session state, so what a tab keeps and which view is active are plain
  # functions of the values handed in. The Breeze TUI tests pin the routing
  # through the real view events; this file pins the contract those routes
  # rely on.

  # -- the pointer (F4) ------------------------------------------------------

  test "no children reads as the primary view" do
    tabs = Tabs.new()

    assert Tabs.empty?(tabs)
    assert Tabs.active_child(tabs) == nil
    assert Tabs.active_id(tabs) == nil

    assert Tabs.popup_items(tabs) == [
             %{id: {:tab, nil}, label: "primary transcript", status: nil, action: :open_tab}
           ]
  end

  test "the pointer names a tab, and a tab that no longer exists reads as the primary" do
    tabs =
      Tabs.new()
      |> Tabs.start("c1", "explore", "m")
      |> Tabs.start("c2", "reviewer", "m")

    assert {"c1", %Child{agent: "explore", model: "m"}} = Tabs.active_child(Tabs.open(tabs, "c1"))

    # the lifetime case: the pointed-at tab is gone, the pointer still names
    # it. Every consumer reads the SAME answer (`nil` = the parent view),
    # which is what makes this one rule instead of a per-consumer fallback.
    stale = %{Tabs.open(tabs, "c2") | subagents: %{"c1" => tabs.subagents["c1"]}}

    assert Tabs.active_child(stale) == nil
    assert Tabs.active_id(stale) == nil
    assert Tabs.scroll_offset(stale) == 0
    assert Tabs.open_tool_id(stale) == nil
  end

  # -- every view keeps its own position -------------------------------------

  test "scrolling one view never moves another" do
    tabs =
      Tabs.new()
      |> Tabs.start("c1", "explore", "m")
      |> Tabs.open("c1")
      |> Tabs.put_scroll(40)
      |> Tabs.put_open("tool-1")
      |> Tabs.open(nil)
      |> Tabs.put_scroll(7)

    # the primary view's position
    assert Tabs.scroll_offset(tabs) == 7
    assert Tabs.open_tool_id(tabs) == nil

    # ...and the child tab kept the position it had when it went out of sight
    c1 = %{tabs | active: "c1"}
    assert Tabs.scroll_offset(c1) == 40
    assert Tabs.open_tool_id(c1) == "tool-1"
  end

  test "a new turn puts the PRIMARY view back on the tail" do
    tabs =
      Tabs.new()
      |> Tabs.start("c1", "explore", "m")
      |> Tabs.open("c1")
      |> Tabs.put_scroll(12)
      |> Tabs.open(nil)

    assert Tabs.scroll_offset(Tabs.at_tail(tabs)) == 0
    # a child tab's own position is untouched by a parent turn
    assert Tabs.scroll_offset(%{Tabs.at_tail(tabs) | active: "c1"}) == 12
  end

  # -- a child's lifetime ----------------------------------------------------

  test "a started child gets an empty, open tab" do
    tabs = Tabs.start(Tabs.new(), "c1", "explore", "m")

    assert %Child{agent: "explore", model: "m", finished?: false, transcript: [], stream: []} =
             tabs.subagents["c1"]

    # starting a child does NOT move the human's view (owner decision
    # 2026-09-30: the band and the pane follow what is LOOKING AT, not the
    # newest background job)
    assert Tabs.active_id(tabs) == nil
  end

  test "a finished child is kept, read-only, and its error is in its OWN view" do
    tabs =
      Tabs.new()
      |> Tabs.start("c1", "explore", "m")
      |> Tabs.fold("c1", {:reasoning_deltas, "weighing the options"})
      |> Tabs.finish("c1", :error)

    child = tabs.subagents["c1"]

    # a child that died never emitted `llm_message`: the stranded reasoning is
    # committed instead of being left as an in-flight block that never resolves
    assert [{:reasoning, text} | _] = child.transcript
    assert text =~ "weighing the options"
    assert Enum.any?(child.transcript, &match?({:info, _}, &1))
    assert child.stream == []
    assert child.finished?
  end

  test "finishing a tab that is not there is a no-op" do
    tabs = Tabs.new()
    assert Tabs.finish(tabs, "ghost", :ok) == tabs
  end

  # -- folding a child's events ---------------------------------------------

  test "deltas and answers land in the tab's own transcript" do
    tabs =
      Tabs.new()
      |> Tabs.start("c1", "explore", "m")
      |> Tabs.fold("c1", {:llm_deltas, "the "})
      |> Tabs.fold("c1", {:llm_deltas, "answer"})
      |> Tabs.fold("c1", {:llm_message, "the answer"})

    assert tabs.subagents["c1"].transcript == [{:assistant, "the answer"}]
    assert tabs.subagents["c1"].stream == []
  end

  test "a tool result commits the stream above it and opens nothing" do
    tabs =
      Tabs.new()
      |> Tabs.start("c1", "explore", "m")
      |> Tabs.fold("c1", {:reasoning_deltas, "thinking"})
      |> Tabs.fold("c1", {:tool_executed, "shell", "out", ["ls"]})

    child = tabs.subagents["c1"]

    assert [{:reasoning, _}, {:tool, id, "shell", "out"}] = child.transcript
    assert is_binary(id)
    assert child.open_tool_id == nil
  end

  test "the events that are not part of the reading view are ignored, not guessed at" do
    tabs = Tabs.new() |> Tabs.start("c1", "explore", "m")

    for event <- [{:status_changed, :running}, {:usage, %{}}, {:tool_started, "shell", %{}}] do
      assert Tabs.fold(tabs, "c1", event).subagents["c1"] == tabs.subagents["c1"]
    end
  end

  test "any_stream? sees a child's unpainted stream" do
    tabs = Tabs.new() |> Tabs.start("c1", "explore", "m")
    refute Tabs.any_stream?(tabs)
    assert Tabs.any_stream?(Tabs.fold(tabs, "c1", {:llm_deltas, "x"}))
  end

  # -- what the surfaces show ------------------------------------------------

  test "the tab strip names the primary, caps running children and counts hidden tabs" do
    assert Tabs.tab_line(Tabs.new()) == nil

    tabs =
      Enum.reduce(1..7, Tabs.new(), fn i, acc ->
        Tabs.start(acc, "c#{i}", "agent#{i}", "m")
      end)
      |> Tabs.finish("c1", :ok)
      |> Tabs.open("c2")

    line = Tabs.tab_line(tabs)
    assert line =~ "primary"
    assert line =~ "[agent2]"
    refute line =~ "agent1"
    assert line =~ "+1 finished"
    assert line =~ "+1 running"
  end

  test "the tab strip always marks the active finished or hidden child" do
    finished =
      Tabs.new()
      |> Tabs.start("c1", "agent1", "m")
      |> Tabs.finish("c1", :ok)
      |> Tabs.open("c1")

    line = Tabs.tab_line(finished)
    assert line =~ "[agent1]"
    refute line =~ "[primary]"
    refute line =~ "finished"

    many =
      Enum.reduce(1..7, Tabs.new(), fn i, acc ->
        Tabs.start(acc, "c#{i}", "agent#{i}", "m")
      end)
      |> Tabs.open("c7")

    line = Tabs.tab_line(many)
    assert line =~ "[agent7]"
    assert line =~ "+1 running"
  end

  test "the popup lists the primary first, running children before finished ones" do
    tabs =
      Tabs.new()
      |> Tabs.start("c1", "explore", "m")
      |> Tabs.start("c2", "reviewer", "m")
      |> Tabs.finish("c1", :ok)
      |> Tabs.open("c2")

    assert [
             %{id: {:tab, nil}, label: "primary transcript"},
             %{id: {:tab, "c2"}, label: c2},
             %{id: {:tab, "c1"}, label: c1}
           ] = Tabs.popup_items(tabs)

    # the row the human is IN says so, and a finished tab says that instead
    assert c2 =~ "reviewer · m (viewing)"
    assert c1 =~ "explore · m (finished)"
  end
end
