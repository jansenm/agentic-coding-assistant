# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Control.TransportTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Control, Events}
  alias CodingAgent.Control.{Remote, Transport}

  setup do
    if Node.alive?(), do: Transport.disconnect()

    dir =
      System.tmp_dir!()
      |> Path.join("control-transport-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    path = Path.join(dir, "control.node")
    host = Transport.default_node_name() |> String.split("@", parts: 2) |> List.last()

    on_exit(fn ->
      if Node.alive?(), do: Transport.disconnect()
      File.rm_rf!(dir)
    end)

    %{dir: dir, path: path, host: host}
  end

  test "start publishes a private runtime file; status, connect, reconnect and stop", %{
    path: path,
    host: host
  } do
    name = "coding_agent_test_#{System.unique_integer([:positive])}@#{host}"
    assert {:ok, node} = Transport.start(runtime_path: path, name: name)
    assert node == Node.self()
    assert Node.alive?()

    assert File.exists?(path)
    stat = File.stat!(path)
    assert Bitwise.band(stat.mode, 0o777) == 0o600
    assert File.read!(path) |> String.trim() == Atom.to_string(node)

    assert {:ok, ^node} = Transport.read_runtime_node(runtime_path: path)

    status = Transport.status(runtime_path: path)
    assert status.alive?
    assert status.node == node
    assert status.runtime_node == node
    assert status.runtime_path == path

    assert {:ok, ^node} = Transport.connect(runtime_path: path)
    assert {:ok, ^node} = Transport.reconnect(runtime_path: path, timeout: 100, interval: 5)

    # Starting again reuses the already-live distribution and rewrites the
    # runtime file for the current node.
    assert {:ok, ^node} = Transport.start(runtime_path: path)
    assert {:ok, ^node} = Transport.read_runtime_node(runtime_path: path)

    assert :ok = Transport.stop(runtime_path: path)
    refute Node.alive?()
    refute File.exists?(path)

    status = Transport.status(runtime_path: path)
    refute status.alive?
    assert status.node == nil
    assert status.runtime_node == nil
  end

  test "missing/invalid runtime files and reconnect timeout", %{path: path} do
    assert {:error, :enoent} = Transport.read_runtime_node(runtime_path: path)

    assert {:error, {:timeout, :enoent}} =
             Transport.reconnect(runtime_path: path, timeout: 10, interval: 1)

    File.write!(path, "not a node name\n")
    assert {:error, :invalid_runtime_file} = Transport.read_runtime_node(runtime_path: path)

    assert {:error, {:timeout, :invalid_runtime_file}} =
             Transport.reconnect(runtime_path: path, timeout: 10, interval: 1)
  end

  test "connect starts a short-lived client node and fails over to unreachable", %{
    path: path,
    host: host
  } do
    peer = :"nonexistent_control_peer_#{System.unique_integer([:positive])}@#{host}"
    File.write!(path, Atom.to_string(peer) <> "\n")

    refute Node.alive?()

    assert {:error, {:unreachable, ^peer}} = Transport.connect(runtime_path: path)
    assert Node.alive?()
    assert Node.self() != peer

    assert :ok = Transport.disconnect()
    refute Node.alive?()
    assert File.exists?(path)
  end

  test "remote Control API and event subscription work over the node transport", %{
    path: path,
    host: host
  } do
    name = "coding_agent_remote_#{System.unique_integer([:positive])}@#{host}"
    assert {:ok, node} = Transport.start(runtime_path: path, name: name)
    on_exit(fn -> Control.unsubscribe_all(self()) end)

    assert Remote.list_sessions(node) == Control.list_sessions([])

    session_id = "remote-events-#{System.unique_integer([:positive])}"
    assert :ok = Remote.subscribe(node, session_id, self())
    assert :ok = Remote.subscribe(node, session_id, self())

    Events.publish(session_id, {:status_changed, :running})
    assert_receive {:coding_agent_event, ^session_id, {:status_changed, :running}}, 500
    refute_receive {:coding_agent_event, ^session_id, _}, 50

    assert :ok = Remote.unsubscribe(node, session_id, self())
  end

  test "default node name carries the user prefix and loopback host" do
    assert Transport.default_node_name(user: "Test User") ==
             "coding_agent_test_user@localhost"

    name = Transport.default_node_name(user: "Test User", host: "tuxedo-xps")
    assert name == "coding_agent_test_user@tuxedo-xps"
  end
end
