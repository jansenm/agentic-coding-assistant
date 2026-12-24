# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.ResponsivenessTest do
  @moduledoc """
  OTP review finding 2: single-sandbox checkpointing at turn start, /undo and
  Move/Fork run off the session GenServer; `Session.state/1` must answer while
  confined git work is slow.
  """
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Permissions, Workspace}
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.State
  alias CodingAgent.Core.Workspace.Sandbox

  setup do
    root = CodingAgent.TestScope.root!("session-responsive")
    root = CodingAgent.TestScope.declare_window!(root)
    {:ok, root: root}
  end

  defp eventually(fun, tries \\ 200)

  defp eventually(_fun, 0), do: false

  defp eventually(fun, tries) do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, tries - 1)
    end
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp init_git!(dir) do
    File.mkdir_p!(dir)
    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["config", "user.email", "t@example.com"])
    git!(dir, ["config", "user.name", "T"])
    File.write!(Path.join(dir, "file.txt"), "before\n")
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-qm", "init"])
  end

  # A PATH shim that touches `marker` and sleeps only for a chosen git
  # subcommand, so the real confined git pipeline still runs while the test
  # observes the session process during the slow step.
  defp with_slow_git(subcommand, fun) do
    original_path = System.get_env("PATH")
    real_git = System.find_executable("git")
    bin = Path.join(System.tmp_dir!(), "slow-git-#{System.unique_integer([:positive])}")
    marker = Path.join(bin, "marker")
    File.mkdir_p!(bin)

    File.write!(
      Path.join(bin, "git"),
      """
      #!/bin/sh
      if [ "$1" = "#{subcommand}" ]; then
        : > "#{marker}"
        sleep 1
      fi
      exec "#{real_git}" "$@"
      """
    )

    File.chmod!(Path.join(bin, "git"), 0o755)
    System.put_env("PATH", bin <> ":" <> original_path)

    try do
      fun.(marker)
    after
      System.put_env("PATH", original_path)
      File.rm_rf!(bin)
    end
  end

  defp assert_state_answers_while_busy(id) do
    started = System.monotonic_time(:millisecond)
    assert {:ok, %State{}} = Session.state(id)
    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed < 500, "Session.state/1 blocked for #{elapsed}ms while git ran"
  end

  defp start_session(id, root, opts) do
    {:ok, _} =
      Session.Supervisor.start_session(
        Keyword.merge(
          [
            id: id,
            scope_root: root,
            model: "openai:gpt-4o",
            agent: "build",
            test_mode: false
          ],
          opts
        )
      )

    on_exit(fn -> Session.stop(id) end)
  end

  test "a slow single-sandbox checkpoint at turn start does not block state/1", %{root: root} do
    id = "resp-checkpoint-#{System.unique_integer([:positive])}"
    init_git!(root)

    runner = fn state ->
      state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
      {state, {:ok, state}}
    end

    start_session(id, root, turn_runner: runner)

    with_slow_git("add", fn marker ->
      task = Task.async(fn -> Session.run(id, "hello") end)
      assert eventually(fn -> File.exists?(marker) end)
      assert_state_answers_while_busy(id)
      assert {:ok, %State{status: :idle}} = Task.await(task, 10_000)
    end)
  end

  test "a slow /undo restore does not block state/1", %{root: root} do
    id = "resp-undo-#{System.unique_integer([:positive])}"
    init_git!(root)

    runner = fn state ->
      File.write!(Path.join(root, "new.txt"), "created\n")
      state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
      {state, {:ok, state}}
    end

    start_session(id, root, turn_runner: runner)
    assert {:ok, _} = Session.run(id, "write")
    assert File.exists?(Path.join(root, "new.txt"))

    with_slow_git("read-tree", fn marker ->
      task = Task.async(fn -> Session.undo(id) end)
      assert eventually(fn -> File.exists?(marker) end)
      assert_state_answers_while_busy(id)

      # Gate decisions cannot start a turn worker alongside a boundary task.
      assert {:error, :busy} = Session.decide(id, [])
      assert {:error, :busy} = Session.budget_decision(id, :stop)
      assert {:error, :busy} = Session.doom_decision(id, :continue)
      assert {:error, :busy} = Session.answer_question(id, [])
      assert {:error, :busy} = Session.set_model(id, "anthropic:claude-sonnet-4")
      assert {:error, :busy} = Session.set_agent(id, "plan")

      assert {:ok, 0} = Task.await(task, 10_000)
    end)

    refute File.exists?(Path.join(root, "new.txt"))
  end

  defp workspace_fixture(root, name, project) do
    ws_root = Path.join(root, name)
    sandbox_root = Path.join(ws_root, "alpha")
    File.mkdir_p!(ws_root)
    init_git!(sandbox_root)

    workspace =
      Workspace.new(
        name: "#{name}@topic",
        project: project,
        topic: "topic",
        root: ws_root,
        shape: [
          %{
            "name" => "alpha",
            "repo_identity" => "github.com/example/alpha",
            "ownership" => "owned",
            "role" => nil,
            "location" => "alpha"
          }
        ],
        members: []
      )

    sandbox =
      Sandbox.from_root(sandbox_root,
        id: "alpha",
        repo: "alpha",
        member: "alpha",
        name: "alpha",
        ownership: "owned"
      )

    %{workspace: workspace, sandboxes: [sandbox], root: sandbox_root}
  end

  test "a slow Move dirty-check does not block state/1", %{root: root} do
    source = workspace_fixture(root, "resp-move-source", "demo")
    target = workspace_fixture(root, "resp-move-target", "demo")
    id = "resp-move-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Session.Supervisor.start_session(
        id: id,
        workspace: source.workspace,
        sandboxes: source.sandboxes,
        model: "openai:gpt-4o",
        agent: "build",
        policy: Permissions.load(nil, nil),
        test_mode: true
      )

    on_exit(fn -> Session.stop(id) end)

    with_slow_git("status", fn marker ->
      task =
        Task.async(fn ->
          Session.move(id, workspace: target.workspace, sandboxes: target.sandboxes)
        end)

      assert eventually(fn -> File.exists?(marker) end)
      assert_state_answers_while_busy(id)
      assert {:ok, %State{id: ^id}} = Task.await(task, 10_000)
    end)
  end
end
