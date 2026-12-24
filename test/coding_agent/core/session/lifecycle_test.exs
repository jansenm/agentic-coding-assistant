# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.LifecycleTest do
  @moduledoc """
  OTP review findings 1/4: a session's turn worker, subagent tasks and child
  sessions are tied to the session's lifetime; stopping, crashing or killing
  a session takes them down and leaves no store/worktree side effects.
  """
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Interrupt, Permissions}
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.{Store, Subagent}

  setup do
    root = CodingAgent.TestScope.root!("session-lifecycle")
    root = CodingAgent.TestScope.declare_window!(root)
    {:ok, root: root}
  end

  defp eventually(fun, tries \\ 100)

  defp eventually(_fun, 0), do: false

  defp eventually(fun, tries) do
    if fun.() do
      true
    else
      Process.sleep(20)
      eventually(fun, tries - 1)
    end
  end

  defp start_held(id, root, opts \\ []) do
    parent = self()

    runner = fn state ->
      send(parent, {:worker_started, self()})

      receive do
        :release -> {state, {:ok, %{state | status: :idle}}}
      after
        10_000 -> {state, {:error, :never_released}}
      end
    end

    {:ok, pid} =
      Session.Supervisor.start_session(
        Keyword.merge(
          [
            id: id,
            scope_root: root,
            model: "openai:gpt-4o",
            test_mode: false,
            turn_runner: runner
          ],
          opts
        )
      )

    on_exit(fn -> Store.delete(id) end)
    pid
  end

  test "stopping a session kills its in-flight turn worker and leaves no resurrected row",
       %{root: root} do
    id = "stop-worker-#{System.unique_integer([:positive])}"
    _session = start_held(id, root)

    task = Task.async(fn -> Session.run(id, "hello") end)
    assert_receive {:worker_started, worker}, 1_000
    assert Process.alive?(worker)

    :ok = Session.stop(id)
    assert eventually(fn -> not Process.alive?(worker) end)

    result = Task.await(task, 2_000)
    assert match?({:error, _}, result)

    :ok = Store.delete(id)
    Process.sleep(100)
    assert {:error, :enoent} = Store.load(id)
  end

  @tag capture_log: true
  test "killing a session kills its blocked worker and clears its interrupt flag", %{root: root} do
    id = "kill-worker-#{System.unique_integer([:positive])}"
    session = start_held(id, root)

    task = Task.async(fn -> Session.run(id, "hello") end)
    assert_receive {:worker_started, worker}, 1_000

    assert :ok = Interrupt.request(id)
    assert Interrupt.requested?(id)

    Process.exit(session, :kill)

    assert eventually(fn -> not Process.alive?(worker) end)
    assert eventually(fn -> not Interrupt.requested?(id) end)
    _ = Task.yield(task, 1_000)
  end

  defp write_agent(root, name) do
    dir = Path.join(root, ".coding-agent/agents")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "#{name}.md"),
      "---\nname: #{name}\ndescription: test agent\nmode: subagent\n---\nYou explore.\n"
    )
  end

  defp task_call do
    %{
      id: "t1",
      name: "task",
      arguments: %{"description" => "d", "prompt" => "go", "subagent_type" => "explorer"}
    }
  end

  defp start_subagent_parent(id, root, child_runner) do
    write_agent(root, "explorer")

    {:ok, _} =
      Session.Supervisor.start_session(
        id: id,
        scope_root: root,
        policy: Permissions.load(nil, nil),
        test_mode: true,
        interactive: true,
        agent: "build",
        subagent_runner: child_runner
      )

    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    :ok
  end

  test "Session.interrupt/1 cancels a running subagent without the Breeze UI", %{root: root} do
    id = "sub-interrupt-#{System.unique_integer([:positive])}"
    parent = self()

    child_runner = fn state ->
      send(parent, {:child_started, self()})

      receive do
        :release -> {state, {:ok, state}}
      after
        10_000 -> {state, {:error, :never_released}}
      end
    end

    start_subagent_parent(id, root, child_runner)

    gate =
      Task.Supervisor.async_nolink(CodingAgent.Core.Session.TurnTaskSupervisor, fn ->
        Session.debug_gate(id, [task_call()])
      end)

    assert_receive {:agent, ^id, {:subagent_started, child_id, "explorer", _model}}, 2_000
    assert_receive {:child_started, child_worker}, 2_000

    :ok = Session.interrupt(id)
    assert Task.await(gate, 5_000) == :ok

    assert eventually(fn -> Registry.lookup(CodingAgent.Registry, {:session, child_id}) == [] end)
    assert eventually(fn -> not Process.alive?(child_worker) end)
    assert {:error, :enoent} = Store.load(child_id)
    Interrupt.clear(id)
  end

  @tag capture_log: true
  test "killing a delegating task retires its live child session", %{root: root} do
    id = "sub-delegate-kill-#{System.unique_integer([:positive])}"
    parent = self()

    child_runner = fn state ->
      send(parent, {:child_started, self()})

      receive do
        :release -> {state, {:ok, state}}
      after
        10_000 -> {state, {:error, :never_released}}
      end
    end

    start_subagent_parent(id, root, child_runner)
    {:ok, parent_state} = Session.state(id)

    {task, ref} =
      spawn_monitor(fn ->
        Subagent.run(parent_state, task_call())
      end)

    assert_receive {:agent, ^id, {:subagent_started, child_id, "explorer", _model}}, 2_000
    assert_receive {:child_started, child_worker}, 2_000
    assert {:ok, _} = Session.state(child_id)

    Process.exit(task, :kill)
    assert_receive {:DOWN, ^ref, :process, ^task, :killed}, 1_000

    assert eventually(fn -> Registry.lookup(CodingAgent.Registry, {:session, child_id}) == [] end)
    assert eventually(fn -> not Process.alive?(child_worker) end)
    assert eventually(fn -> Store.load(child_id) == {:error, :enoent} end)
  end

  @tag capture_log: true
  test "killing the parent session cancels its subagent tasks and child sessions", %{root: root} do
    id = "sub-parent-kill-#{System.unique_integer([:positive])}"
    parent = self()

    child_runner = fn state ->
      send(parent, {:child_started, self()})

      receive do
        :release -> {state, {:ok, state}}
      after
        10_000 -> {state, {:error, :never_released}}
      end
    end

    start_subagent_parent(id, root, child_runner)

    gate =
      Task.Supervisor.async_nolink(CodingAgent.Core.Session.TurnTaskSupervisor, fn ->
        try do
          Session.debug_gate(id, [task_call()])
        catch
          :exit, _ -> :ok
        end
      end)

    assert_receive {:agent, ^id, {:subagent_started, child_id, "explorer", _model}}, 2_000
    assert_receive {:child_started, child_worker}, 2_000

    [{session_pid, _}] = Registry.lookup(CodingAgent.Registry, {:session, id})
    Process.exit(session_pid, :kill)

    assert eventually(fn -> Registry.lookup(CodingAgent.Registry, {:session, child_id}) == [] end)
    assert eventually(fn -> not Process.alive?(child_worker) end)
    assert eventually(fn -> Store.load(child_id) == {:error, :enoent} end)
    _ = Task.yield(gate, 1_000)
    Interrupt.clear(id)
  end
end
