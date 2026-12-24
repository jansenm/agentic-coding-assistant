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

  The check-and-reserve operations run in one GenServer call (`claim/4`),
  so two concurrent moves/forks cannot both observe an empty target. The
  registry is **fail-closed**: when its process is unavailable every
  operation returns `{:error, :not_running}` and callers refuse the
  transition instead of assuming there is no writer. Registrations are
  mirrored in the stable `WriterLock.Table` ETS table, so a registry
  restart re-monitors live owners instead of forgetting them.

  Roots are expanded paths. `conflicts/2` reports every target root that
  has a writer other than `:except` (the moving session for Move).
  """

  use GenServer

  alias CodingAgent.Core.Workspace.WriterLock.Table

  @name __MODULE__

  @type state :: %{
          sessions: %{
            String.t() => %{
              roots: MapSet.t(String.t()),
              monitor: reference() | nil,
              pid: pid() | nil
            }
          },
          monitors: %{reference() => String.t()}
        }

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :recover, name: @name)
  end

  @doc false
  @spec set_owners(String.t(), [String.t()], pid() | nil) :: :ok | {:error, term()}
  def set_owners(session_id, roots, pid \\ nil) when is_binary(session_id) and is_list(roots) do
    call({:set_owners, session_id, normalize_roots(roots), pid})
  end

  @doc """
  Atomically checks target roots against every writer except `:except` and,
  when free, assigns `roots` to `session_id` in the same call. On conflict
  returns `{:error, {:conflict, conflicts}}` without changing ownership.
  """
  @spec claim(String.t(), [String.t()], pid() | nil, keyword()) ::
          :ok | {:error, {:conflict, [map()]} | term()}
  def claim(session_id, roots, pid \\ nil, opts \\ [])
      when is_binary(session_id) and is_list(roots) do
    call({
      :claim,
      session_id,
      normalize_roots(roots),
      pid,
      Keyword.get(opts, :except)
    })
  end

  @doc """
  Atomically claims `roots` for a NEW session id. Unlike `claim/4`, an
  existing registration under `session_id` is never replaced: it returns
  `{:error, :exists}` so Fork/Handoff cannot clobber a live session's lock
  before the caller's session-id collision check runs.
  """
  @spec claim_new(String.t(), [String.t()], pid() | nil) ::
          :ok | {:error, :exists | {:conflict, [map()]} | term()}
  def claim_new(session_id, roots, pid \\ nil)
      when is_binary(session_id) and is_list(roots) do
    call({:claim_new, session_id, normalize_roots(roots), pid})
  end

  @doc "Removes `session_id` from every sandbox it owns."
  @spec release(String.t()) :: :ok | {:error, term()}
  def release(session_id) when is_binary(session_id), do: call({:release, session_id})

  @doc "Updates the session id under which a root set is registered."
  @spec rename(String.t(), String.t()) :: :ok | {:error, term()}
  def rename(old_id, new_id) when is_binary(old_id) and is_binary(new_id),
    do: call({:rename, old_id, new_id})

  @doc """
  Returns target roots that have at least one writer other than `:except`.
  Each conflict is `%{root: root, writers: [session_id]}`. Unavailable
  registry is reported as `{:error, :not_running}` (fail-closed).
  """
  @spec conflicts([String.t()], keyword()) :: {:ok, [map()]} | {:error, term()}
  def conflicts(roots, opts \\ []) when is_list(roots) do
    call({:conflicts, normalize_roots(roots), Keyword.get(opts, :except)})
  end

  @doc "The writers registered for one sandbox root."
  @spec writers(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def writers(root) when is_binary(root) do
    call({:writers, Path.expand(root)})
  end

  @doc false
  @spec reset() :: :ok | {:error, term()}
  def reset, do: call(:reset)

  @doc false
  @spec snapshot() :: {:ok, [{String.t(), [String.t()], pid() | nil}]} | {:error, term()}
  def snapshot, do: call(:snapshot)

  defp call(message) do
    GenServer.call(@name, message)
  catch
    :exit, _ -> {:error, :not_running}
  end

  @impl true
  def init(:recover) do
    state =
      Table.table()
      |> :ets.tab2list()
      |> Enum.reduce(empty_state(), fn {session_id, roots, pid}, acc ->
        if alive_or_unmonitored?(pid) do
          put_session(acc, session_id, MapSet.new(roots), pid, false)
        else
          table_delete(session_id)
          acc
        end
      end)

    {:ok, state}
  end

  def init(_state), do: {:ok, empty_state()}

  @impl true
  def handle_call({:set_owners, session_id, roots, pid}, _from, state) do
    state = put_session(state, session_id, MapSet.new(roots), pid, true)
    {:reply, :ok, state}
  end

  def handle_call({:claim, session_id, roots, pid, except}, _from, state) do
    root_set = MapSet.new(roots)

    cond do
      Map.has_key?(state.sessions, session_id) and session_id != except ->
        # A claim may replace a session's OWN entry (Move passes itself as
        # :except), but must never silently steal another session's id.
        {:reply, {:error, :exists}, state}

      true ->
        case conflicts_for(state.sessions, roots, except) do
          [] ->
            state = put_session(state, session_id, root_set, pid, true)
            {:reply, :ok, state}

          conflicts ->
            {:reply, {:error, {:conflict, conflicts}}, state}
        end
    end
  end

  def handle_call({:claim_new, session_id, roots, pid}, _from, state) do
    if Map.has_key?(state.sessions, session_id) do
      {:reply, {:error, :exists}, state}
    else
      case conflicts_for(state.sessions, roots, nil) do
        [] ->
          state = put_session(state, session_id, MapSet.new(roots), pid, true)
          {:reply, :ok, state}

        conflicts ->
          {:reply, {:error, {:conflict, conflicts}}, state}
      end
    end
  end

  def handle_call({:release, session_id}, _from, state) do
    {:reply, :ok, drop_session(state, session_id)}
  end

  def handle_call({:rename, old_id, new_id}, _from, state) do
    case Map.pop(state.sessions, old_id) do
      {nil, _sessions} ->
        {:reply, :ok, state}

      {%{roots: roots, monitor: monitor, pid: pid}, sessions} ->
        monitors =
          case monitor do
            nil -> state.monitors
            ref -> Map.put(state.monitors, ref, new_id)
          end

        new_state = %{
          state
          | sessions: Map.put(sessions, new_id, %{roots: roots, monitor: monitor, pid: pid}),
            monitors: monitors
        }

        table_delete(old_id)
        table_insert({new_id, MapSet.to_list(roots), pid})
        {:reply, :ok, new_state}
    end
  end

  def handle_call({:conflicts, roots, except}, _from, state) do
    {:reply, {:ok, conflicts_for(state.sessions, roots, except)}, state}
  end

  def handle_call({:writers, root}, _from, state) do
    {:reply, {:ok, writers_for(state.sessions, root)}, state}
  end

  def handle_call(:snapshot, _from, state) do
    entries =
      Enum.map(state.sessions, fn {session_id, %{roots: roots, pid: pid}} ->
        {session_id, MapSet.to_list(roots), pid}
      end)

    {:reply, {:ok, entries}, state}
  end

  def handle_call(:reset, _from, state) do
    Enum.each(Map.keys(state.monitors), &Process.demonitor(&1, [:flush]))
    table_clear()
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
            %{monitor: ^ref} ->
              table_delete(session_id)
              Map.delete(state.sessions, session_id)

            _ ->
              state.sessions
          end

        {:noreply, %{state | sessions: sessions, monitors: monitors}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp empty_state, do: %{sessions: %{}, monitors: %{}}

  defp alive_or_unmonitored?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp alive_or_unmonitored?(_pid), do: true

  defp conflicts_for(sessions, roots, except) do
    roots
    |> Enum.map(fn root ->
      writers =
        sessions
        |> Enum.filter(fn {session_id, %{roots: owned}} ->
          session_id != except and MapSet.member?(owned, root)
        end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      %{root: root, writers: writers}
    end)
    |> Enum.reject(&(&1.writers == []))
  end

  defp writers_for(sessions, root) do
    sessions
    |> Enum.filter(fn {_session_id, %{roots: owned}} -> MapSet.member?(owned, root) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp put_session(state, session_id, root_set, pid, persist?) do
    existing = Map.get(state.sessions, session_id)
    {monitor, pid, monitors} = monitor_for(state.monitors, existing, pid, session_id)

    state = %{
      state
      | sessions:
          Map.put(state.sessions, session_id, %{roots: root_set, monitor: monitor, pid: pid}),
        monitors: monitors
    }

    if persist? do
      table_insert({session_id, MapSet.to_list(root_set), pid})
    end

    state
  end

  # Keep an existing monitor only for the SAME pid. A fresh pid (for
  # example a Fork reservation promoted to the started session process)
  # replaces the old monitor; otherwise the old process's late :DOWN could
  # delete the new owner, or the new process's death would not release the
  # roots.
  defp monitor_for(monitors, existing, pid, session_id) do
    cond do
      existing && existing.monitor && existing.pid == pid ->
        {existing.monitor, existing.pid, monitors}

      is_pid(pid) ->
        monitors = demonitor_existing(monitors, existing)
        ref = Process.monitor(pid)
        {ref, pid, Map.put(monitors, ref, session_id)}

      true ->
        monitors = demonitor_existing(monitors, existing)
        {nil, nil, monitors}
    end
  end

  defp demonitor_existing(monitors, %{monitor: ref}) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    Map.delete(monitors, ref)
  end

  defp demonitor_existing(monitors, _existing), do: monitors

  defp drop_session(state, session_id) do
    table_delete(session_id)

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

  # The mirror table can disappear briefly while its owner restarts. A
  # missed write is fine: WriterLock keeps the authoritative state and the
  # Table process repopulates from snapshot/0 on restart. Never let a
  # missing table crash a lock operation.
  defp table_insert(entry) do
    :ets.insert(Table.table(), entry)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp table_delete(key) do
    :ets.delete(Table.table(), key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp table_clear do
    :ets.delete_all_objects(Table.table())
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp normalize_roots(roots) do
    roots
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
  end
end
