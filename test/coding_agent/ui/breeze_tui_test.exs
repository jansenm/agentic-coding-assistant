# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.BreezeTuiTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Session, Workspace}
  alias CodingAgent.Core.Workspace.Sandbox
  alias CodingAgent.UI.{BreezeTui, Tabs}

  defp start_breeze(opts \\ []) do
    root = CodingAgent.TestScope.root!("breeze-tui")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    start_opts =
      Keyword.merge(
        [
          mode: :panel,
          workspace: workspace,
          sandboxes: [sandbox],
          model: "openai:gpt-4o",
          agent: "build",
          test_mode: true
        ],
        opts
      )

    session = Breeze.Test.start!(BreezeTui, size: {100, 30}, start_opts: start_opts)
    on_exit(fn -> Breeze.Test.stop(session) end)
    sid = Breeze.Test.metadata(session).assigns.session_id
    on_exit(fn -> Session.stop(sid) end)
    {session, sid}
  end

  defp type(session, text) do
    Breeze.Test.input(session, %{"key" => text, "__batched_printable__" => true})
  end

  defp entries(session) do
    Breeze.Test.metadata(session).assigns.entries
  end

  test "renders the compact deck, composer and Enter-newline default" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    text = Breeze.Test.render_text!(session)
    assert text =~ "○ idle"
    assert text =~ "Message the agent"
    assert Breeze.Test.focused(session) == "composer"

    assert {:noreply, "composer", true} = type(session, "hello")
    assert {:noreply, "composer", true} = Breeze.Test.input(session, %{"key" => "Enter"})
    assert {:noreply, "composer", true} = type(session, "world")

    meta = Breeze.Test.metadata(session).assigns
    assert meta.composer == "hello\nworld"
    assert meta.status == :idle
    assert entries(session) == []
  end

  test "Ctrl+Enter and Shift+Enter both submit through the custom implicit" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "first")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.composer == ""
    assert meta.status == :running
    assert Enum.any?(entries(session), &(&1[:role] == :user and &1[:text] == "first"))

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "second")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "shiftKey" => true})

    assert Enum.any?(entries(session), &(&1[:role] == :user and &1[:text] == "second"))

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "legacy")
    # legacy terminals send ESC CR for Shift+Enter/Alt+Enter
    assert {:noreply, "composer", true} = Breeze.Test.input(session, %{"key" => "\e\r"})

    assert Enum.any?(entries(session), &(&1[:role] == :user and &1[:text] == "legacy"))
  end

  test "submitting a prompt runs the real session and renders its events" do
    turn_runner = fn state ->
      state = Session.debug_complete_turn(state, "agent reply", [{:assistant, "agent reply"}])
      {state, {:ok, state}}
    end

    {session, _sid} = start_breeze(test_mode: false, turn_runner: turn_runner)
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "hello agent")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             Enum.any?(
               entries(session),
               &(&1[:role] == :assistant and &1[:text] =~ "agent reply")
             )
           end)

    text = Breeze.Test.render_text!(session)
    assert text =~ "hello agent"
    assert text =~ "agent reply"
    assert text =~ "○ idle"
  end

  defp wait_until(fun, attempts \\ 100)

  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(20)
      wait_until(fun, attempts - 1)
    end
  end

  test "session events stream into the deck and completed entries into the transcript" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:llm_deltas, "partial"}})
    assert Breeze.Test.render_text!(session) =~ "partial"

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:llm_message, "final answer"}})

    assert Enum.any?(entries(session), &(&1[:role] == :assistant and &1[:text] == "final answer"))

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:tool_started, "mix test"}})
    assert Breeze.Test.render_text!(session) =~ "running mix test"

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:tool_executed, "mix test", "3 tests, 0 failures", %{}}}
             )

    assert Enum.any?(entries(session), &(&1[:role] == :tool and &1[:text] =~ "3 tests"))

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:info, "· note"}})
    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:status_changed, :idle}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "final answer"
    assert text =~ "3 tests, 0 failures"
    assert text =~ "· note"
    assert text =~ "○ idle"
  end

  test "slash commands: help/stats overlays, agent palette and model switch" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "/help")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "help"
    assert text =~ "/agent"
    assert Breeze.Test.focused(session) == "overlay"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    assert Breeze.Test.focused(session) == "composer"

    assert {:noreply, "composer", true} = type(session, "/stats")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "stats"
    assert text =~ "rounds"
    assert text =~ "session"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")

    assert {:noreply, "composer", true} = type(session, "/agent")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "Agent"
    assert text =~ "build"
    assert text =~ "plan"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "ArrowDown")
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.agent == "plan"
    assert meta.palette == nil

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/keymaps")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "keymaps"
    assert text =~ "abort"

    assert Enum.any?(Breeze.Test.metadata(session).assigns.overlay_lines, &(&1 =~ "send_input"))
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/model openai:gpt-4o")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert Breeze.Test.metadata(session).assigns.model == "openai:gpt-4o"
  end

  test "@ file picker filters files and inserts the selected path" do
    if CodingAgent.Core.External.available?(:fd) do
      {session, _sid} = start_breeze()
      root = Breeze.Test.metadata(session).assigns.workspace_root
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/alpha.ex"), "defmodule Alpha do end\n")
      File.write!(Path.join(root, "README.md"), "# readme\n")
      Breeze.Test.render_text!(session)

      assert {:noreply, "overlay", true} = type(session, "@")

      assert wait_until(fn ->
               case Breeze.Test.metadata(session).assigns.file_popup do
                 %{loading: false} -> true
                 _ -> false
               end
             end)

      assert Enum.any?(Breeze.Test.metadata(session).assigns.file_popup.prepared, fn {path, _, _} ->
               path == "lib/alpha.ex"
             end)

      assert {:noreply, "overlay", true} = type(session, "alpha")
      assert Breeze.Test.metadata(session).assigns.file_popup.matches == ["lib/alpha.ex"]
      assert Breeze.Test.render_text!(session) =~ "Files  @alpha"

      assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
      meta = Breeze.Test.metadata(session).assigns
      assert meta.file_popup == nil
      assert meta.composer == "@lib/alpha.ex "
    end
  end

  test "@ file picker escape closes without inserting" do
    if CodingAgent.Core.External.available?(:fd) do
      {session, _sid} = start_breeze()
      Breeze.Test.render_text!(session)
      assert {:noreply, "overlay", true} = type(session, "@")
      assert wait_until(fn -> not Breeze.Test.metadata(session).assigns.file_popup.loading end)
      assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
      meta = Breeze.Test.metadata(session).assigns
      assert meta.file_popup == nil
      assert meta.composer == ""
    end
  end

  test "/subagents lists child tabs and switches the transcript view" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:subagent_started, "child-1", "explore", "openai:gpt-4o"}}
             )

    assert Map.has_key?(Breeze.Test.metadata(session).assigns.tabs.subagents, "child-1")

    assert {:noreply, "composer", true} = type(session, "/subagents")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "Subagents"
    assert text =~ "explore"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "ArrowDown")
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert Tabs.active_id(meta.tabs) == "child-1"

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, "child-1", {:llm_message, "child answer"}})

    _ = Breeze.Test.render_text!(session)
    text = Breeze.Test.render_text!(session)
    assert text =~ "child answer"
    assert text =~ "view explore"

    assert {:noreply, "composer", true} = type(session, "/subagents")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert Tabs.active_id(meta.tabs) == nil
    refute Breeze.Test.render_text!(session) =~ "child answer"
  end

  test "approval overlay renders and y/n decisions close it" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    pending = [
      %{
        id: "call-1",
        name: "write_file",
        arguments: %{"repo" => "alpha", "path" => "lib/x.ex"}
      }
    ]

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :interrupted, pending}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "Approval required"
    assert text =~ "write_file"
    assert text =~ "y approve"
    assert Breeze.Test.focused(session) == "overlay"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "y")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.pending == []
    assert meta.status == :running
    refute Breeze.Test.render_text!(session) =~ "Approval required"
  end

  test "real Breeze.Server raw input submits (legacy ESC CR and ctrl-enter) and renders agent replies" do
    root = CodingAgent.TestScope.root!("breeze-raw")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    turn_runner = fn state ->
      state = Session.debug_complete_turn(state, "raw reply", [{:assistant, "raw reply"}])
      {state, {:ok, state}}
    end

    sink = self()
    reader = make_ref()
    size = %{width: 100, height: 24}
    adapter = %{sink: sink, reader: reader, size: size}

    terminal = %Termite.Terminal{
      adapter: {CodingAgent.UI.BreezeTui.FakeTerminal, adapter},
      reader: reader,
      size: size
    }

    {:ok, pid} =
      Breeze.Server.start_link(
        view: BreezeTui,
        screen: :inline,
        inline_height: :auto,
        start_opts: [
          mode: :inline,
          workspace: workspace,
          sandboxes: [sandbox],
          model: "openai:gpt-4o",
          agent: "build",
          test_mode: false,
          turn_runner: turn_runner
        ],
        terminal: terminal,
        hide_cursor: false,
        enhanced_keyboard: true,
        mouse: false
      )

    on_exit(fn -> Breeze.Server.stop(pid) end)

    output = collect_until("", "Message the agent", 2_000)
    send(pid, {reader, {:data, "hello"}})
    output = collect_until(output, "hello", 2_000)

    # legacy Shift+Enter/Alt+Enter wire form (ESC CR)
    send(pid, {reader, {:data, "\e\r"}})
    output = collect_until(output, "raw reply", 3_000)
    plain = BackBreeze.Utils.strip_escape_chars(output)
    assert plain =~ "you  hello"
    assert plain =~ "agent  raw reply"

    # kitty/CSI-u Ctrl+Enter form
    send(pid, {reader, {:data, "again"}})
    output = collect_until_plain(output, "again", 2_000)
    send(pid, {reader, {:data, "\e[13;5u"}})
    output = collect_until_plain(output, "you  again", 3_000)
    plain = BackBreeze.Utils.strip_escape_chars(output)
    assert plain =~ "you  again"
  end

  defp collect_until_plain(acc, needle, timeout) do
    if acc |> BackBreeze.Utils.strip_escape_chars() |> String.contains?(needle) do
      acc
    else
      receive do
        {:terminal_write, data} -> collect_until_plain(acc <> data, needle, timeout)
      after
        timeout ->
          flunk(
            "plain terminal output did not contain #{inspect(needle)}:\n" <>
              BackBreeze.Utils.strip_escape_chars(acc)
          )
      end
    end
  end

  test "inline mode runs under a real Breeze.Server with the compact deck" do
    root = CodingAgent.TestScope.root!("breeze-inline")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    sink = self()
    reader = make_ref()
    size = %{width: 80, height: 24}
    adapter = %{sink: sink, reader: reader, size: size}

    terminal = %Termite.Terminal{
      adapter: {CodingAgent.UI.BreezeTui.FakeTerminal, adapter},
      reader: reader,
      size: size
    }

    {:ok, pid} =
      Breeze.Server.start_link(
        view: BreezeTui,
        screen: :inline,
        inline_height: :auto,
        start_opts: [
          mode: :inline,
          workspace: workspace,
          sandboxes: [sandbox],
          model: "openai:gpt-4o",
          agent: "build",
          test_mode: true
        ],
        terminal: terminal,
        hide_cursor: false,
        enhanced_keyboard: false,
        mouse: false
      )

    on_exit(fn -> Breeze.Server.stop(pid) end)

    output = collect_until("", "Message the agent", 2_000)
    assert BackBreeze.Utils.strip_escape_chars(output) =~ "○ idle"
  end

  defp collect_until(acc, needle, timeout) do
    if String.contains?(acc, needle) do
      acc
    else
      receive do
        {:terminal_write, data} -> collect_until(acc <> data, needle, timeout)
      after
        timeout -> flunk("terminal output did not contain #{inspect(needle)}:\n#{acc}")
      end
    end
  end
end

defmodule CodingAgent.UI.BreezeTui.FakeTerminal do
  @moduledoc false
  @behaviour Termite.Terminal.Adapter

  @impl true
  def start(opts), do: {:ok, Map.new(opts)}

  @impl true
  def reader(term), do: {:ok, term.reader}

  @impl true
  def write(term, data) do
    send(term.sink, {:terminal_write, data})

    if String.contains?(data, "\e[6n") do
      send(self(), {term.reader, {:data, "\e[1;1R"}})
    end

    {:ok, term}
  end

  @impl true
  def resize(term), do: term.size
end
