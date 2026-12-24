# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.ControlTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Control, Events, Handoff, Session, Workspace}
  alias CodingAgent.Core.Session.{Index, Store}
  alias CodingAgent.Core.Workspace.Sandbox
  alias CodingAgent.Control.Server

  defp wait_until(fun, attempts \\ 100)

  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      wait_until(fun, attempts - 1)
    end
  end

  defp restart_control_server do
    if Process.whereis(Server) == nil do
      _ = Supervisor.restart_child(CodingAgent.Supervisor, Server)
    end

    :ok
  end

  test "embedded control facade creates, lists, attaches and detaches sessions" do
    root = CodingAgent.TestScope.root!("control-api")
    workspace = Workspace.new(name: "demo@topic", project: "demo", topic: "topic", root: root)
    sandbox = Sandbox.from_root(root, id: "local", repo: "demo", member: "demo", name: "demo")

    assert {:ok, state} =
             Control.create_session(workspace,
               sandboxes: [sandbox],
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    id = state.id

    on_exit(fn ->
      Control.stop_session(id)
      Store.delete(id)
    end)

    summary = Control.list_sessions(project: "demo") |> Enum.find(&(&1.id == id))
    assert %Index.Summary{id: ^id, workspace_name: "demo@topic", project: "demo"} = summary

    assert "demo" in Control.list_projects()

    assert Enum.any?(Control.list_workspaces(), fn ref ->
             ref.root == Path.expand(root) and ref.project == "demo" and
               ref.workspace_name == "demo@topic"
           end)

    assert {:ok, %Index.Detail{} = detail} = Control.session_detail(id)
    assert detail.summary.id == id
    assert [%Index.Binding{current?: true, sandbox_count: 1}] = detail.bindings

    assert {:error, :exists} =
             Control.create_session(workspace,
               id: id,
               sandboxes: [sandbox],
               model: "openai:gpt-4o",
               test_mode: true
             )

    assert :ok = Control.stop_session(id)
    assert {:error, :not_found} = Session.state(id)

    assert {:ok, attached} = Control.attach(id)
    assert attached.id == id
    assert {:ok, _} = Session.state(id)

    assert :ok = Control.detach(id)
    assert {:ok, _} = Session.state(id)
  end

  test "control exposes the host workspace purge lifecycle hook" do
    root = CodingAgent.TestScope.root!("control-purge")
    workspace = Workspace.new(name: "purge@topic", project: "purge", topic: "topic", root: root)
    sandbox = Sandbox.from_root(root, id: "local", repo: "purge", member: "purge", name: "purge")

    assert {:ok, state} =
             Control.create_session(workspace,
               sandboxes: [sandbox],
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    id = state.id
    assert {:ok, _draft} = Handoff.draft(id, content: "# Draft\n\n## Goal / Task\nPurge me.\n")

    assert {:ok, %{sessions: 1, handoffs: 1}} = Control.purge_workspace(root)
    assert {:error, :not_found} = Session.state(id)
    assert {:error, :enoent} = Store.load(id)
    assert Handoff.list(source_session_id: id) == []

    assert {:ok, %{sessions: 0, handoffs: 0}} = Control.purge_workspace(root)
    assert {:error, :invalid_workspace} = Control.purge_workspace(nil)
  end

  test "create_session refuses a manifest-shaped workspace without explicit sandboxes" do
    root = CodingAgent.TestScope.root!("control-missing-sandboxes")

    workspace =
      Workspace.new(
        name: "shape@topic",
        project: "shape",
        topic: "topic",
        root: root,
        shape: [%{"name" => "alpha"}]
      )

    assert {:error, {:missing_sandboxes, "shape@topic"}} =
             Control.create_session(workspace, model: "openai:gpt-4o", test_mode: true)
  end

  test "event subscriptions forward once, unsubscribe and client death clean up" do
    session_id = "control-events-#{System.unique_integer([:positive])}"
    on_exit(fn -> Control.unsubscribe_all(self()) end)

    assert :ok = Control.subscribe(session_id, self())
    assert :ok = Control.subscribe(session_id, self())

    subscriptions = Server.subscriptions()
    assert subscriptions.sessions[session_id] == [self()]

    Events.publish(session_id, {:status_changed, :running})

    assert_receive {:coding_agent_event, ^session_id, {:status_changed, :running}}, 200
    refute_receive {:coding_agent_event, ^session_id, _}, 50

    assert Control.event_type({:status_changed, :running}) == :session_status_changed
    assert Control.event_type({:status_changed, :idle, %{}}) == :session_status_changed
    assert Control.event_type({:binding_changed, %{}}) == :binding_changed
    assert Control.event_type({:info, "x"}) == :session_updated

    assert :ok = Control.unsubscribe(session_id, self())
    Events.publish(session_id, {:status_changed, :idle})
    refute_receive {:coding_agent_event, ^session_id, _}, 50

    # A dead client is dropped by the server's monitor and the last
    # subscriber removal also unregisters the session watch.
    client =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    assert :ok = Control.subscribe(session_id, client)
    assert client in Server.subscriptions().sessions[session_id]

    ref = Process.monitor(client)
    Process.exit(client, :kill)
    assert_receive {:DOWN, ^ref, :process, ^client, :killed}, 200
    assert wait_until(fn -> not Map.has_key?(Server.subscriptions().sessions, session_id) end)

    # A vanished distribution node drops all of its clients.
    assert :ok = Control.subscribe(session_id, self())

    send(Server, {:nodedown, node(self())})
    assert wait_until(fn -> not Enum.member?(Server.subscriptions().clients, self()) end)
    assert Server.subscriptions().sessions[session_id] == nil
  end

  test "concurrent create_session with the same explicit id has one winner" do
    root = CodingAgent.TestScope.root!("control-race")
    workspace = Workspace.new(name: "race@topic", project: "race", topic: "topic", root: root)
    sandbox = Sandbox.from_root(root, id: "local", repo: "race", member: "race", name: "race")
    id = "control-race-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      Control.stop_session(id)
      Store.delete(id)
    end)

    results =
      [1, 2]
      |> Enum.map(fn _ ->
        Task.async(fn ->
          Control.create_session(workspace,
            id: id,
            sandboxes: [sandbox],
            model: "openai:gpt-4o",
            agent: "build",
            test_mode: true
          )
        end)
      end)
      |> Task.await_many(5_000)

    winners = Enum.filter(results, &match?({:ok, _}, &1))
    assert length(winners) == 1
    assert Enum.count(results, &(&1 == {:error, :exists})) == 1
    assert {:ok, %{id: ^id}} = hd(winners)
  end

  test "control server restart loses subscriptions and re-subscribe is idempotent" do
    session_id = "control-restart-#{System.unique_integer([:positive])}"
    on_exit(fn -> Control.unsubscribe_all(self()) end)
    on_exit(fn -> restart_control_server() end)

    assert :ok = Control.subscribe(session_id, self())
    old_pid = Process.whereis(Server)
    assert :ok = Supervisor.terminate_child(CodingAgent.Supervisor, Server)
    assert Process.whereis(Server) == nil

    assert {:ok, new_pid} = Supervisor.restart_child(CodingAgent.Supervisor, Server)
    assert new_pid != old_pid
    refute self() in Server.subscriptions().clients
    refute Map.has_key?(Server.subscriptions().sessions, session_id)

    # The old subscription is gone; clients re-subscribe (idempotently).
    Events.publish(session_id, {:status_changed, :running})
    refute_receive {:coding_agent_event, ^session_id, _}, 100

    assert :ok = Control.subscribe(session_id, self())
    assert :ok = Control.subscribe(session_id, self())
    Events.publish(session_id, {:status_changed, :running})
    assert_receive {:coding_agent_event, ^session_id, {:status_changed, :running}}, 200
    refute_receive {:coding_agent_event, ^session_id, _}, 50
    assert :ok = Control.unsubscribe(session_id, self())
  end

  test "detach of another client does not unregister the caller's local event registration" do
    session_id = "control-detach-#{System.unique_integer([:positive])}"
    {:ok, _} = Registry.register(CodingAgent.EventRegistry, {Events.key(), session_id}, nil)

    on_exit(fn -> Registry.unregister(CodingAgent.EventRegistry, {Events.key(), session_id}) end)

    client =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> if Process.alive?(client), do: Process.exit(client, :kill) end)

    assert :ok = Control.subscribe(session_id, client)
    assert :ok = Control.detach(session_id, client)
    assert [_ | _] = Registry.lookup(CodingAgent.EventRegistry, {Events.key(), session_id})
    refute client in Server.subscriptions().clients

    assert :ok = Control.detach(session_id, self())
    assert Registry.lookup(CodingAgent.EventRegistry, {Events.key(), session_id}) == []
  end
end
