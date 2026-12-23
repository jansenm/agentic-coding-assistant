# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.TransitionTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Permissions, Workspace}
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.{State, Store, Timing, Usage}
  alias CodingAgent.Core.Workspace.{Sandbox, WriterLock}

  defp root!(name), do: CodingAgent.TestScope.root!(name)

  defp shape(role \\ nil) do
    [
      %{
        "name" => "alpha",
        "repo_identity" => "github.com/example/alpha",
        "ownership" => "owned",
        "role" => role,
        "location" => "alpha"
      },
      %{
        "name" => "beta",
        "repo_identity" => "github.com/example/beta",
        "ownership" => "owned",
        "role" => nil,
        "location" => "beta"
      }
    ]
  end

  defp workspace_fixture(name, opts \\ []) do
    ws_root = root!(name)
    ws_root = CodingAgent.TestScope.declare_window!(ws_root)
    alpha_root = Path.join(ws_root, "alpha")
    beta_root = Path.join(ws_root, "beta")
    File.mkdir_p!(alpha_root)
    File.mkdir_p!(beta_root)

    workspace =
      Workspace.new(
        name: Keyword.get(opts, :workspace_name, name <> "@topic"),
        project: Keyword.get(opts, :project, "demo"),
        topic: "topic",
        root: ws_root,
        shape: Keyword.get(opts, :shape, shape()),
        members: []
      )

    alpha =
      Sandbox.from_root(alpha_root,
        id: "alpha",
        repo: "alpha",
        member: "alpha",
        name: "alpha",
        ownership: "owned",
        role: Keyword.get(opts, :role)
      )

    beta =
      Sandbox.from_root(beta_root,
        id: "beta",
        repo: "beta",
        member: "beta",
        name: "beta",
        ownership: "owned"
      )

    %{
      workspace: workspace,
      sandboxes: [alpha, beta],
      ws_root: ws_root,
      alpha_root: alpha_root,
      beta_root: beta_root
    }
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp init_git!(dir) do
    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["config", "user.email", "t@example.com"])
    git!(dir, ["config", "user.name", "T"])
    File.write!(Path.join(dir, "file.txt"), "before\n")
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-qm", "init"])
  end

  defp start_session(id, workspace, sandboxes, opts \\ []) do
    {:ok, _} =
      Session.Supervisor.start_session(
        Keyword.merge(
          [
            id: id,
            workspace: workspace,
            sandboxes: sandboxes,
            model: "openai:gpt-4o",
            test_mode: true,
            agent: "build"
          ],
          opts
        )
      )

    on_exit(fn -> Session.stop(id) end)
  end

  test "move archives the old binding, reloads target config/prompt and keeps checkpoints" do
    source = workspace_fixture("move-source", workspace_name: "source@topic")
    target = workspace_fixture("move-target", workspace_name: "target@topic")
    init_git!(source.alpha_root)
    init_git!(source.beta_root)

    File.write!(Path.join(source.ws_root, "AGENTS.md"), "SOURCE-AGENTS\n")
    File.write!(Path.join(target.ws_root, "AGENTS.md"), "TARGET-AGENTS\n")
    File.mkdir_p!(Path.join(target.ws_root, ".coding-agent"))

    File.write!(Path.join(target.ws_root, ".coding-agent/permissions.toml"), """
    [permissions.write_file]
    "**" = "deny"
    """)

    id = "move-session-#{System.unique_integer([:positive])}"

    turn_runner = fn state ->
      {state, _results} =
        Session.debug_execute_tools(state, [
          %{
            id: "w1",
            name: "write_file",
            arguments: %{
              "repo" => "alpha",
              "path" => "file.txt",
              "content" => "changed\n"
            }
          }
        ])

      state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
      {state, {:ok, state}}
    end

    start_session(id, source.workspace, source.sandboxes,
      test_mode: false,
      turn_runner: turn_runner
    )

    {:ok, _} = Session.run(id, "hello")
    :ok = Session.subscribe(id)
    {:ok, before} = Session.state(id)
    assert id in WriterLock.writers(source.alpha_root)

    assert [old_binding] = before.bindings
    assert [%{checkpoints: [_]}] = old_binding.sandboxes |> Enum.filter(&(&1.id == "alpha"))

    assert {:ok, moved} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    assert moved.id == id
    assert moved.model == "openai:gpt-4o"
    assert moved.agent.name == "build"
    assert [archived, current] = moved.bindings
    assert archived.id == old_binding.id
    assert %DateTime{} = archived.closed_at
    assert archived.reason == "moved"
    assert current.id == moved.current_binding_id
    assert current.id != old_binding.id
    assert State.workspace(moved).name == "target@topic"
    assert State.workspace_root(moved) == Path.expand(target.ws_root)

    old_alpha = Enum.find(old_binding.sandboxes, &(&1.id == "alpha"))
    archived_alpha = Enum.find(archived.sandboxes, &(&1.id == "alpha"))
    moved_alpha = State.sandbox(moved, "alpha")

    assert length(old_alpha.checkpoints) == 1
    assert archived_alpha.checkpoints == old_alpha.checkpoints
    assert moved_alpha.checkpoints == []
    assert moved.checkpoints == []
    assert moved_alpha.scratch != old_alpha.scratch
    assert String.contains?(moved_alpha.scratch, current.id)

    assert Permissions.effective(moved.policy, "write_file", "x", fallback: :allow) == :deny

    messages = ReqLLM.Context.to_list(moved.context)
    assert Enum.any?(messages, &(&1.role == :user and message_text(&1) == "hello"))
    assert Enum.any?(messages, &(&1.role == :assistant and message_text(&1) == "done"))

    [system | _] = messages
    assert message_text(system) =~ "TARGET-AGENTS"
    refute message_text(system) =~ "SOURCE-AGENTS"

    # Files did not move; the confirmed dirty change stays in the source.
    assert File.read!(Path.join(source.alpha_root, "file.txt")) == "changed\n"
    refute File.exists?(Path.join(target.alpha_root, "file.txt"))

    assert_receive {:agent, ^id, {:binding_changed, meta}}, 1_000
    assert meta.to_binding_id == current.id
    assert meta.workspace == "target@topic"

    assert {:ok, stored} = Store.load(id)
    assert stored.current_binding_id == current.id
    assert length(stored.bindings) == 2
    assert Enum.any?(Store.list_in(target.workspace), &(&1.id == id))
    refute Enum.any?(Store.list_in(source.workspace), &(&1.id == id))
    refute id in WriterLock.writers(source.alpha_root)
    assert id in WriterLock.writers(target.alpha_root)
  end

  test "move/fork conflicts: shape mismatch, different project, dirty, target missing, locked" do
    source = workspace_fixture("conflict-source")
    target = workspace_fixture("conflict-target")
    init_git!(source.alpha_root)
    init_git!(source.beta_root)

    id = "conflict-session-#{System.unique_integer([:positive])}"
    start_session(id, source.workspace, source.sandboxes)

    mismatch = workspace_fixture("conflict-mismatch", shape: shape("research"))

    assert {:error, {:conflict, :workspace_shape_mismatch, [diff]}} =
             Session.move(id, workspace: mismatch.workspace, sandboxes: mismatch.sandboxes)

    assert diff.name == "alpha"
    assert diff.source.role == nil
    assert diff.target.role == "research"

    other_project =
      workspace_fixture("conflict-project", project: "other")

    assert {:error, {:conflict, :different_project, %{source: "demo", target: "other"}}} =
             Session.fork(id,
               workspace: other_project.workspace,
               sandboxes: other_project.sandboxes
             )

    File.write!(Path.join(source.alpha_root, "file.txt"), "dirty\n")

    assert {:error, {:conflict, :dirty, [dirty]}} =
             Session.move(id, workspace: target.workspace, sandboxes: target.sandboxes)

    assert dirty.sandbox == "alpha"
    assert dirty.root == Path.expand(source.alpha_root)
    assert Enum.any?(dirty.status, &String.contains?(&1, "file.txt"))

    missing_root = Path.join(root!("missing"), "gone")

    missing_workspace =
      Workspace.new(name: "missing@topic", project: "demo", root: missing_root, shape: shape())

    missing_sandbox =
      Sandbox.from_root(missing_root, id: "alpha", repo: "alpha", member: "alpha", name: "alpha")

    assert {:error, {:target_not_found, ^missing_root}} =
             Session.move(id,
               workspace: missing_workspace,
               sandboxes: [missing_sandbox],
               on_dirty: :allow
             )

    WriterLock.set_owners("other-writer", [target.alpha_root], self())
    on_exit(fn -> WriterLock.release("other-writer") end)

    assert {:error, {:conflict, :sandbox_locked, conflicts}} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    assert Enum.any?(conflicts, fn c ->
             c.root == Path.expand(target.alpha_root) and "other-writer" in c.writers
           end)
  end

  test "fork copies conversation/state with lineage, no checkpoints, source unchanged" do
    source = workspace_fixture("fork-source", workspace_name: "source@topic")
    target = workspace_fixture("fork-target", workspace_name: "target@topic")
    init_git!(source.alpha_root)
    init_git!(source.beta_root)

    File.write!(Path.join(target.ws_root, "AGENTS.md"), "FORK-TARGET-AGENTS\n")

    id = "fork-source-#{System.unique_integer([:positive])}"
    todos = [%{"content" => "carry me", "status" => "in_progress"}]

    turn_runner = fn state ->
      {state, _results} =
        Session.debug_execute_tools(state, [
          %{
            id: "w1",
            name: "write_file",
            arguments: %{
              "repo" => "alpha",
              "path" => "file.txt",
              "content" => "changed\n"
            }
          }
        ])

      state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
      state = %{state | usage: %Usage{input_tokens: 99}, timing: Timing.begin_turn(state.timing)}
      {state, {:ok, state}}
    end

    start_session(id, source.workspace, source.sandboxes,
      test_mode: false,
      todos: todos,
      turn_runner: turn_runner
    )

    {:ok, _} = Session.run(id, "hello")
    {:ok, source_before} = Session.state(id)
    source_display = Store.display(id)
    assert source_display != []

    assert {:ok, forked} =
             Session.fork(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    on_exit(fn -> Session.stop(forked.id) end)

    assert forked.id != id
    assert forked.parent_session_id == id
    assert forked.lineage_kind == :fork
    assert forked.forked_workspace == "source@topic"
    assert forked.model == source_before.model
    assert forked.agent.name == source_before.agent.name
    assert forked.todos == todos
    assert State.workspace(forked).name == "target@topic"
    assert [binding] = forked.bindings
    assert binding.id == forked.current_binding_id
    assert Enum.all?(binding.sandboxes, &(&1.checkpoints == []))
    assert forked.checkpoints == []
    assert forked.pending_tool_calls == []
    assert forked.pending_round_calls == []
    assert forked.pending_round_results == []
    assert forked.budget_pause == nil
    assert forked.usage == Usage.new()
    assert forked.timing == Timing.new()

    source_alpha = State.sandbox(source_before, "alpha")
    fork_alpha = State.sandbox(forked, "alpha")
    assert fork_alpha.scratch != source_alpha.scratch
    assert fork_alpha.checkpoints == []

    fork_messages = ReqLLM.Context.to_list(forked.context)
    assert Enum.any?(fork_messages, &(&1.role == :user and message_text(&1) == "hello"))
    assert Enum.any?(fork_messages, &(&1.role == :assistant and message_text(&1) == "done"))

    [fork_system | _] = fork_messages
    assert message_text(fork_system) =~ "FORK-TARGET-AGENTS"

    # The source session's state and display remain unchanged; it keeps its
    # checkpoint and dirty file.
    {:ok, source_after} = Session.state(id)
    assert source_after == source_before
    assert Store.display(id) == source_display

    assert [%{checkpoints: [_]}] =
             source_after.bindings
             |> hd()
             |> Map.get(:sandboxes)
             |> Enum.filter(&(&1.id == "alpha"))

    assert File.read!(Path.join(source.alpha_root, "file.txt")) == "changed\n"
    assert Store.display(forked.id) == source_display

    assert {:ok, stored_fork} = Store.load(forked.id)
    assert stored_fork.parent_session_id == id
    assert stored_fork.lineage_kind == :fork
    assert Enum.any?(Store.list_in(target.workspace), &(&1.id == forked.id))
    assert id in WriterLock.writers(source.alpha_root)
    assert forked.id in WriterLock.writers(target.alpha_root)
  end

  test "move and fork refuse while a turn is in flight" do
    source = workspace_fixture("busy-source")
    target = workspace_fixture("busy-target")
    test_pid = self()

    turn_runner = fn state ->
      send(test_pid, {:worker_started, self()})

      receive do
        :release ->
          {Session.debug_complete_turn(state, "done", [{:assistant, "done"}]), {:ok, state}}
      after
        5_000 -> {state, {:error, :never_released}}
      end
    end

    id = "busy-transition-#{System.unique_integer([:positive])}"

    start_session(id, source.workspace, source.sandboxes,
      test_mode: false,
      turn_runner: turn_runner
    )

    task = Task.async(fn -> Session.run(id, "hold") end)
    assert_receive {:worker_started, worker}, 1_000

    assert {:error, :busy} =
             Session.move(id, workspace: target.workspace, sandboxes: target.sandboxes)

    assert {:error, :busy} =
             Session.fork(id, workspace: target.workspace, sandboxes: target.sandboxes)

    send(worker, :release)
    assert {:ok, _} = Task.await(task, 2_000)
  end

  test "writer lock reports/releases conflicts and follows process monitors" do
    root = root!("writer-lock")
    on_exit(fn -> WriterLock.release("lock-test") end)

    WriterLock.set_owners("lock-test", [root])
    assert WriterLock.writers(root) == ["lock-test"]

    assert WriterLock.conflicts([root], except: nil) == [
             %{root: Path.expand(root), writers: ["lock-test"]}
           ]

    assert WriterLock.conflicts([root], except: "lock-test") == []

    WriterLock.release("lock-test")
    assert WriterLock.writers(root) == []
  end

  defp message_text(%ReqLLM.Message{content: content}) when is_binary(content), do: content

  defp message_text(%ReqLLM.Message{content: content}) when is_list(content) do
    content
    |> Enum.map(fn
      %ReqLLM.Message.ContentPart{text: t} when is_binary(t) -> t
      _ -> ""
    end)
    |> Enum.join("")
  end

  defp message_text(_), do: ""
end
