# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.ServiceTest do
  @moduledoc "Phase 02 step 3: service startup, runtime file, rehydration and shutdown."
  use ExUnit.Case, async: false

  alias CodingAgent.{Service}
  alias CodingAgent.Control.{Server, Transport}
  alias CodingAgent.Core.{Control, Permissions, Session, Workspace}
  alias CodingAgent.Core.Session.Store
  alias CodingAgent.Core.Workspace.Sandbox

  setup do
    if Node.alive?(), do: Transport.disconnect()

    dir = Path.join(System.tmp_dir!(), "service-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "control.node")
    root = CodingAgent.TestScope.root!("service-test") |> CodingAgent.TestScope.declare_window!()
    host = Transport.default_node_name() |> String.split("@", parts: 2) |> List.last()

    on_exit(fn ->
      if Node.alive?(), do: Transport.disconnect()
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, path: path, root: root, host: host}
  end

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp start_session!(id, root, opts \\ []) do
    {:ok, _} =
      Session.Supervisor.start_session(
        Keyword.merge(
          [id: id, scope_root: root, model: "openai:gpt-4o", agent: "build", test_mode: true],
          opts
        )
      )

    :ok
  end

  test "service starts loopback transport, rehydrates parked sessions, and stops", %{
    path: path,
    root: root,
    host: host
  } do
    parked_id = unique("service-parked")
    idle_id = unique("service-idle")
    toml = Path.join(root, "permissions.toml")
    File.write!(toml, "[permissions.write_file]\n\"*\" = \"ask\"\n")

    start_session!(parked_id, root,
      interactive: true,
      policy: Permissions.load(nil, toml)
    )

    :ok =
      Session.debug_gate(parked_id, [
        %{id: "w1", name: "write_file", arguments: %{"path" => "x.txt", "content" => "x"}}
      ])

    {:ok, parked_state} = Session.state(parked_id)
    assert parked_state.status == :interrupted
    :ok = Session.stop(parked_id)
    assert {:error, :not_found} = Session.state(parked_id)

    start_session!(idle_id, root)
    {:ok, idle_state} = Session.state(idle_id)
    :ok = Store.save(idle_state)
    :ok = Session.stop(idle_id)
    assert {:error, :not_found} = Session.state(idle_id)

    node_name = "coding_agent_service_test_#{System.unique_integer([:positive])}@#{host}"

    on_exit(fn ->
      Session.stop(parked_id)
      Session.stop(idle_id)
      Store.delete(parked_id)
      Store.delete(idle_id)
    end)

    assert {:ok, info} =
             Service.start(
               runtime_path: path,
               name: node_name,
               rehydrate: [filter: [workspace_root: root]]
             )

    assert info.node == Node.self()
    assert Node.alive?()
    assert info.runtime_path == path
    assert File.exists?(path)
    assert info.rehydrated.resumed == [parked_id]
    assert info.rehydrated.failed == []

    # The parked gate is live again with the same pending approval; an idle
    # session is NOT eagerly loaded and attaches lazily instead.
    assert {:ok, live} = Session.state(parked_id)
    assert live.status == :interrupted
    assert [%{id: "w1"}] = live.pending_tool_calls
    assert {:error, :not_found} = Session.state(idle_id)

    assert {:ok, attached} = Control.attach(idle_id)
    assert attached.id == idle_id
    assert {:ok, _} = Session.state(idle_id)

    status = Service.status(runtime_path: path)
    assert status.alive?
    assert status.node == info.node
    assert status.runtime_node == info.node

    assert :ok = Service.stop(runtime_path: path)
    refute Node.alive?()
    refute File.exists?(path)
  end

  test "application shutdown removes the published runtime file", %{path: path} do
    File.write!(path, "coding_agent_test@localhost\n")
    Application.put_env(:coding_agent, :service_runtime_path, path)

    on_exit(fn -> Application.delete_env(:coding_agent, :service_runtime_path) end)

    assert :state = CodingAgent.Application.prep_stop(:state)
    refute File.exists?(path)
  end

  test "service startup can skip rehydration explicitly", %{path: path, root: root, host: host} do
    id = unique("service-no-rehydrate")
    start_session!(id, root)
    :ok = Session.stop(id)
    on_exit(fn -> Session.stop(id) end)

    node_name = "coding_agent_service_no_#{System.unique_integer([:positive])}@#{host}"

    assert {:ok, info} =
             Service.start(runtime_path: path, name: node_name, rehydrate: false)

    assert info.rehydrated == %{resumed: [], skipped: [], failed: []}
    assert :ok = Service.stop(runtime_path: path)
  end

  test "a client disconnect during a running turn leaves the session running", %{root: root} do
    workspace =
      Workspace.new(
        name: "service-disconnect@topic",
        project: "service-disconnect",
        topic: "topic",
        root: root,
        shape: []
      )

    sandbox =
      Sandbox.from_root(root, id: "local", repo: "local", member: "local", name: "local")

    parent = self()

    turn_runner = fn state ->
      send(parent, {:turn_started, self()})

      receive do
        :release ->
          state = Session.debug_complete_turn(state, "finished", [{:assistant, "finished"}])
          {state, {:ok, state}}
      after
        5_000 -> {state, {:error, :never_released}}
      end
    end

    assert {:ok, state} =
             Control.create_session(workspace,
               sandboxes: [sandbox],
               model: "openai:gpt-4o",
               agent: "build",
               policy: Permissions.load(nil, nil),
               test_mode: false,
               turn_runner: turn_runner
             )

    id = state.id

    on_exit(fn ->
      Session.stop(id)
      Store.delete(id)
    end)

    client =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> if Process.alive?(client), do: Process.exit(client, :kill) end)
    assert :ok = Control.subscribe(id, client)
    assert client in Server.subscriptions().clients

    run_task = Task.async(fn -> Control.run(id, "hello") end)
    assert_receive {:turn_started, worker}, 2_000

    ref = Process.monitor(client)
    Process.exit(client, :kill)
    assert_receive {:DOWN, ^ref, :process, ^client, :killed}, 1_000

    assert wait_until(fn -> not Enum.member?(Server.subscriptions().clients, client) end)

    send(worker, :release)
    assert {:ok, %{id: ^id, status: :idle}} = Task.await(run_task, 5_000)
    assert {:ok, live} = Control.attach(id)
    assert live.status == :idle

    text =
      live.context
      |> ReqLLM.Context.to_list()
      |> Enum.map_join("\n", fn message -> inspect(message.content) end)

    assert text =~ "finished"
  end

  defp wait_until(fun, tries \\ 100)

  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, tries) do
    if fun.() do
      true
    else
      Process.sleep(10)
      wait_until(fun, tries - 1)
    end
  end
end
