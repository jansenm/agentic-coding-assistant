# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Control.Server do
  @moduledoc """
  Client subscription fan-out for the Control API (phase 02 step 2, ADR 058).

  The server is a single supervised process that subscribes itself to the
  session event registry for every watched session and forwards events to
  subscribed client PIDs as:

      {:coding_agent_event, session_id, session_event}

  Client PIDs are monitored: a dead client process (`:DOWN`) or a vanished
  remote node (`:nodedown`) drops its subscriptions and unregisters session
  watches that no longer have subscribers. Subscription sets are idempotent,
  so duplicate subscribe calls cannot duplicate events.

  ## Restart / retry contract

  Fan-out state is in this process's GenServer state. If the server is
  restarted, existing subscriptions are gone; clients that want continuity
  monitor `CodingAgent.Control.Server` (or detect the missing events) and
  call `Control.subscribe/2` again — subscriptions are idempotent, so a
  duplicate subscribe after a reconnect never duplicates events. Node
  monitoring is armed once when distribution becomes alive, not on every
  subscribe call.
  """

  use GenServer

  alias CodingAgent.Core.Events

  defstruct clients: %{}, sessions: %{}, watched: MapSet.new(), node_monitoring?: false

  # -- Client API -------------------------------------------------------------

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @spec subscribe(String.t(), pid()) :: :ok | {:error, term()}
  def subscribe(session_id, client_pid \\ self())
      when is_binary(session_id) and is_pid(client_pid) do
    GenServer.call(__MODULE__, {:subscribe, session_id, client_pid})
  end

  @spec unsubscribe(String.t(), pid()) :: :ok
  def unsubscribe(session_id, client_pid \\ self())
      when is_binary(session_id) and is_pid(client_pid) do
    GenServer.call(__MODULE__, {:unsubscribe, session_id, client_pid})
  end

  @spec unsubscribe_all(pid()) :: :ok
  def unsubscribe_all(client_pid \\ self()) when is_pid(client_pid) do
    GenServer.call(__MODULE__, {:unsubscribe_all, client_pid})
  end

  @doc false
  @spec subscriptions() :: %{clients: [pid()], sessions: %{String.t() => [pid()]}}
  def subscriptions do
    GenServer.call(__MODULE__, :subscriptions)
  end

  # -- Server -----------------------------------------------------------------

  @impl true
  def init(nil) do
    state = maybe_enable_node_monitoring(%__MODULE__{})
    {:ok, state}
  end

  @impl true
  def handle_call({:subscribe, session_id, client_pid}, _from, state) do
    state =
      state
      |> ensure_client(client_pid)
      |> put_subscription(client_pid, session_id)
      |> ensure_watched(session_id)
      |> maybe_enable_node_monitoring()

    {:reply, :ok, state}
  end

  def handle_call({:unsubscribe, session_id, client_pid}, _from, state) do
    state = drop_subscription(state, client_pid, session_id)
    state = maybe_drop_client(state, client_pid)
    {:reply, :ok, state}
  end

  def handle_call({:unsubscribe_all, client_pid}, _from, state) do
    {:reply, :ok, remove_client(state, client_pid)}
  end

  def handle_call(:subscriptions, _from, state) do
    sessions =
      Map.new(state.sessions, fn {session_id, pids} -> {session_id, MapSet.to_list(pids)} end)

    {:reply, %{clients: Map.keys(state.clients), sessions: sessions}, state}
  end

  @impl true
  def handle_info({:agent, session_id, event}, state) do
    state.sessions
    |> Map.get(session_id, MapSet.new())
    |> Enum.each(fn pid -> send(pid, {:coding_agent_event, session_id, event}) end)

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.get(state.clients, pid) do
      %{ref: ^ref} ->
        {:noreply, remove_client(state, pid)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:nodedown, node}, state) do
    pids =
      Enum.flat_map(state.clients, fn
        {pid, %{node: ^node}} -> [pid]
        _ -> []
      end)

    {:noreply, Enum.reduce(pids, state, &remove_client(&2, &1))}
  end

  def handle_info({:nodeup, _node}, state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.watched, &unregister_watch/1)
    :ok
  end

  # -- State helpers ----------------------------------------------------------

  defp ensure_client(state, pid) do
    if Map.has_key?(state.clients, pid) do
      state
    else
      ref = Process.monitor(pid)
      client = %{ref: ref, node: node(pid), sessions: MapSet.new()}
      %{state | clients: Map.put(state.clients, pid, client)}
    end
  end

  defp put_subscription(state, client_pid, session_id) do
    client = Map.fetch!(state.clients, client_pid)
    client = %{client | sessions: MapSet.put(client.sessions, session_id)}

    sessions =
      Map.update(
        state.sessions,
        session_id,
        MapSet.new([client_pid]),
        &MapSet.put(&1, client_pid)
      )

    %{state | clients: Map.put(state.clients, client_pid, client), sessions: sessions}
  end

  defp drop_subscription(state, client_pid, session_id) do
    case Map.get(state.clients, client_pid) do
      nil ->
        state

      client ->
        client = %{client | sessions: MapSet.delete(client.sessions, session_id)}

        sessions =
          case Map.get(state.sessions, session_id) do
            nil ->
              state.sessions

            pids ->
              pids = MapSet.delete(pids, client_pid)

              if MapSet.size(pids) == 0 do
                unwatch_session(state, session_id)
                Map.delete(state.sessions, session_id)
              else
                Map.put(state.sessions, session_id, pids)
              end
          end

        %{state | clients: Map.put(state.clients, client_pid, client), sessions: sessions}
    end
  end

  defp maybe_drop_client(state, client_pid) do
    case Map.get(state.clients, client_pid) do
      %{sessions: sessions} ->
        # MapSet is a struct, so map_size/1 is not its element count;
        # MapSet.size/1 is (OTP review observation: empty clients leaked).
        if MapSet.size(sessions) == 0, do: remove_client(state, client_pid), else: state

      _ ->
        state
    end
  end

  defp remove_client(state, client_pid) do
    case Map.pop(state.clients, client_pid) do
      {nil, _clients} ->
        state

      {%{ref: ref, sessions: sessions}, clients} ->
        Process.demonitor(ref, [:flush])
        state = %{state | clients: clients}

        Enum.reduce(sessions, state, fn session_id, acc ->
          case Map.get(acc.sessions, session_id) do
            nil ->
              acc

            pids ->
              pids = MapSet.delete(pids, client_pid)

              if MapSet.size(pids) == 0 do
                acc = unwatch_session(acc, session_id)
                %{acc | sessions: Map.delete(acc.sessions, session_id)}
              else
                %{acc | sessions: Map.put(acc.sessions, session_id, pids)}
              end
          end
        end)
    end
  end

  defp ensure_watched(state, session_id) do
    if MapSet.member?(state.watched, session_id) do
      state
    else
      _ = Registry.unregister(CodingAgent.EventRegistry, {Events.key(), session_id})

      case Registry.register(CodingAgent.EventRegistry, {Events.key(), session_id}, nil) do
        {:ok, _} ->
          %{state | watched: MapSet.put(state.watched, session_id)}

        {:error, {:already_registered, _}} ->
          %{state | watched: MapSet.put(state.watched, session_id)}
      end
    end
  end

  defp unwatch_session(state, session_id) do
    unregister_watch(session_id)
    %{state | watched: MapSet.delete(state.watched, session_id)}
  end

  defp unregister_watch(session_id) do
    Registry.unregister(CodingAgent.EventRegistry, {Events.key(), session_id})
    :ok
  end

  defp maybe_enable_node_monitoring(%{node_monitoring?: true} = state), do: state

  defp maybe_enable_node_monitoring(state) do
    if Node.alive?() do
      try do
        :net_kernel.monitor_nodes(true)
      catch
        _, _ -> :ok
      end

      %{state | node_monitoring?: true}
    else
      state
    end
  end
end
