# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.ControlTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Control, Events, Session, Workspace}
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
end
