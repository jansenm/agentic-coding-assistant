# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.WriterLock do
  @moduledoc """
  Writer ownership per sandbox checkout (phase 04 step 4).

  The lock answers "who is currently bound to this sandbox?" so Move/Fork can
  refuse a target that another live session is writing:

    * every primary session registers the roots of its active binding's
      sandboxes when it starts and updates them on a move;
    * a session process is monitored, so a crash/stop releases its roots;
    * embedded sessions may share a sandbox (the single-repo compatibility
      path keeps working); the lock is a writer registry whose conflicts are
      what Move/Fork validate, not a hard start barrier.

  Roots are expanded paths. `conflicts/2` reports every target root that has
  a writer other than `:except` (the moving session for Move).
  """

  use GenServer

  @name __MODULE__

  @type state :: %{
          sessions: %{
            String.t() => %{roots: MapSet.t(String.t()), monitor: reference() | nil}
          },
          monitors: %{reference() => String.t()}
        }

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, %{sessions: %{}, monitors: %{}}, name: @name)
  end

  @doc false
  @spec set_owners(String.t(), [String.t()], pid() | nil) :: :ok
  def set_owners(session_id, roots, pid \\ nil) when is_binary(session_id) and is_list(roots) do
    call({:set_owners, session_id, normalize_roots(roots), pid})
  end

  @doc "Removes `session_id` from every sandbox it owns."
  @spec release(String.t()) :: :ok
  def release(session_id) when is_binary(session_id), do: call({:release, session_id})

  @doc "Updates the session id under which a root set is registered."
  @spec rename(String.t(), String.t()) :: :ok
  def rename(old_id, new_id) when is_binary(old_id) and is_binary(new_id),
    do: call({:rename, old_id, new_id})

  @doc """
  Returns target roots that have at least one writer other than `:except`.
  Each conflict is `%{root: root, writers: [session_id]}`.
  """
  @spec conflicts([String.t()], keyword()) :: [map()]
  def conflicts(roots, opts \\ []) when is_list(roots) do
    case call({:conflicts, normalize_roots(roots), Keyword.get(opts, :except)}) do
      {:ok, conflicts} -> conflicts
      _ -> []
    end
  end

  @doc "The writers registered for one sandbox root."
  @spec writers(String.t()) :: [String.t()]
  def writers(root) when is_binary(root) do
    case call({:writers, Path.expand(root)}) do
      {:ok, writers} -> writers
      _ -> []
    end
  end

  @doc false
  @spec reset() :: :ok
  def reset, do: call(:reset)

  defp call(message) do
    GenServer.call(@name, message)
  catch
    :exit, _ -> :not_running
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:set_owners, session_id, roots, pid}, _from, state) do
    {:reply, :ok, put_session(state, session_id, MapSet.new(roots), pid)}
  end

  def handle_call({:release, session_id}, _from, state) do
    {:reply, :ok, drop_session(state, session_id)}
  end

  def handle_call({:rename, old_id, new_id}, _from, state) do
    case Map.pop(state.sessions, old_id) do
      {nil, _sessions} ->
        {:reply, :ok, state}

      {%{roots: roots, monitor: monitor}, sessions} ->
        monitors =
          case monitor do
            nil -> state.monitors
            ref -> Map.put(state.monitors, ref, new_id)
          end

        {:reply, :ok,
         %{
           state
           | sessions: Map.put(sessions, new_id, %{roots: roots, monitor: monitor}),
             monitors: monitors
         }}
    end
  end

  def handle_call({:conflicts, roots, except}, _from, state) do
    conflicts =
      roots
      |> Enum.map(fn root ->
        writers =
          state.sessions
          |> Enum.filter(fn {session_id, %{roots: owned}} ->
            session_id != except and MapSet.member?(owned, root)
          end)
          |> Enum.map(&elem(&1, 0))
          |> Enum.sort()

        %{root: root, writers: writers}
      end)
      |> Enum.reject(&(&1.writers == []))

    {:reply, {:ok, conflicts}, state}
  end

  def handle_call({:writers, root}, _from, state) do
    writers =
      state.sessions
      |> Enum.filter(fn {_session_id, %{roots: owned}} -> MapSet.member?(owned, root) end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    {:reply, {:ok, writers}, state}
  end

  def handle_call(:reset, _from, state) do
    Enum.each(Map.keys(state.monitors), &Process.demonitor(&1, [:flush]))
    {:reply, :ok, %{sessions: %{}, monitors: %{}}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        {:noreply, state}

      {session_id, monitors} ->
        sessions =
          case Map.get(state.sessions, session_id) do
            %{monitor: ^ref} -> Map.delete(state.sessions, session_id)
            _ -> state.sessions
          end

        {:noreply, %{state | sessions: sessions, monitors: monitors}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp put_session(state, session_id, root_set, pid) do
    existing = Map.get(state.sessions, session_id)

    {monitor, monitors} =
      cond do
        existing && existing.monitor ->
          {existing.monitor, state.monitors}

        is_pid(pid) ->
          ref = Process.monitor(pid)
          {ref, Map.put(state.monitors, ref, session_id)}

        true ->
          {nil, state.monitors}
      end

    %{
      state
      | sessions: Map.put(state.sessions, session_id, %{roots: root_set, monitor: monitor}),
        monitors: monitors
    }
  end

  defp drop_session(state, session_id) do
    case Map.pop(state.sessions, session_id) do
      {nil, _sessions} ->
        state

      {%{monitor: nil}, sessions} ->
        %{state | sessions: sessions}

      {%{monitor: ref}, sessions} ->
        Process.demonitor(ref, [:flush])
        %{state | sessions: sessions, monitors: Map.delete(state.monitors, ref)}
    end
  end

  defp normalize_roots(roots) do
    roots
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
  end
end
