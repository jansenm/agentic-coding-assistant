# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Control.MultiClientTest do
  @moduledoc """
  Phase 02 step 3 multi-client acceptance: two clients attached to the same
  service session see the same turn and binding events; a Move/Fork arriving
  while another boundary operation runs is serialized (queued), not rejected.
  """
  use ExUnit.Case, async: false

  alias CodingAgent.{Service}
  alias CodingAgent.Control.{Remote, Transport}
  alias CodingAgent.Core.{Control, Permissions, Session, Workspace}
  alias CodingAgent.Core.Session.Store
  alias CodingAgent.Core.Workspace.Sandbox

  setup do
    if Node.alive?(), do: Transport.disconnect()

    dir = Path.join(System.tmp_dir!(), "multi-client-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "control.node")
    root = CodingAgent.TestScope.root!("multi-client") |> CodingAgent.TestScope.declare_window!()
    host = Transport.default_node_name() |> String.split("@", parts: 2) |> List.last()

    on_exit(fn ->
      if Node.alive?(), do: Transport.disconnect()
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, path: path, root: root, host: host}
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

  defp with_slow_git(subcommand, fun) do
    original_path = System.get_env("PATH")
    real_git = System.find_executable("git")
    bin = Path.join(System.tmp_dir!(), "mc-slow-git-#{System.unique_integer([:positive])}")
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

  defp spawn_client(parent, node, session_id, index) do
    pid =
      spawn(fn ->
        case Remote.subscribe(node, session_id, self()) do
          :ok ->
            {:ok, attached} = Remote.attach(node, session_id)
            send(parent, {:client_ready, self(), index, attached.id})
            client_loop(parent, node, session_id, index)

          {:error, reason} ->
            send(parent, {:client_error, index, reason})
        end
      end)

    pid
  end

  defp client_loop(parent, node, session_id, index) do
    receive do
      {:coding_agent_event, ^session_id, event} ->
        send(parent, {:client_event, index, event})
        client_loop(parent, node, session_id, index)

      :stop ->
        :ok
    end
  end

  test "two clients see the same session, binding events and serialized move/fork", %{
    path: path,
    root: root,
    host: host
  } do
    source = workspace_fixture(root, "mc-source", "demo")
    target_move = workspace_fixture(root, "mc-target-move", "demo")
    target_fork = workspace_fixture(root, "mc-target-fork", "demo")
    node_name = "coding_agent_mc_#{System.unique_integer([:positive])}@#{host}"

    turn_runner = fn state ->
      state = Session.debug_complete_turn(state, "multi reply", [{:assistant, "multi reply"}])
      {state, {:ok, state}}
    end

    assert {:ok, info} = Service.start(runtime_path: path, name: node_name, rehydrate: false)
    on_exit(fn -> Service.stop(runtime_path: path) end)
    node = info.node

    assert {:ok, state} =
             Control.create_session(source.workspace,
               sandboxes: source.sandboxes,
               model: "openai:gpt-4o",
               agent: "build",
               policy: Permissions.load(nil, nil),
               test_mode: false,
               turn_runner: turn_runner
             )

    id = state.id
    on_exit(fn -> Session.stop(id) end)

    on_exit(fn -> Store.delete(id) end)

    clients = for i <- 1..2, do: spawn_client(self(), node, id, i)

    on_exit(fn ->
      Enum.each(clients, fn pid ->
        if Process.alive?(pid), do: Process.exit(pid, :kill)
      end)
    end)

    for _ <- 1..2 do
      assert_receive {:client_ready, _pid, index, attached_id}, 2_000
      assert attached_id == id
      assert index in [1, 2]
    end

    assert {:ok, _result} = Remote.run(node, id, "hello")

    for i <- 1..2 do
      assert_receive {:client_event, ^i, {:llm_message, "multi reply"}}, 3_000
    end

    with_slow_git("status", fn marker ->
      move_task =
        Task.async(fn ->
          Remote.move_session(node, id,
            workspace: target_move.workspace,
            sandboxes: target_move.sandboxes
          )
        end)

      assert eventually(fn -> File.exists?(marker) end)

      fork_task =
        Task.async(fn ->
          Remote.fork_session(node, id,
            workspace: target_fork.workspace,
            sandboxes: target_fork.sandboxes
          )
        end)

      assert {:ok, moved} = Task.await(move_task, 10_000)
      assert moved.id == id

      assert {:ok, live} = Task.await(fork_task, 10_000)
      assert live.id != id
      assert live.parent_session_id == id

      on_exit(fn ->
        Session.stop(live.id)
        Store.delete(live.id)
      end)

      for i <- 1..2 do
        assert_receive {:client_event, ^i, {:binding_changed, meta}}, 3_000
        assert meta.to_binding_id == moved.current_binding_id
        assert meta.workspace == target_move.workspace.name
      end
    end)

    assert :ok = Service.stop(runtime_path: path)
    refute Node.alive?()
  end
end
