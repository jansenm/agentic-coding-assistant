# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.WriterLock.Table do
  @moduledoc """
  Stable ETS owner for the writer-lock registry.

  The registry's GenServer is supervised with `one_for_one` and may restart
  independently of the rest of the application. Its in-memory map (session
  id -> roots) must survive that restart so live sessions do not silently
  lose their ownership and Moves/Forks stay fail-closed. This tiny process
  owns the table for the lifetime of the application; on a (re)start it
  repopulates the fresh table from the running registry's current
  `snapshot/0`, so a Table crash cannot wipe the mirror either.
  """

  use GenServer

  @table :coding_agent_writer_lock

  @spec table() :: atom()
  def table, do: @table

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    if :ets.whereis(@table) != :undefined do
      delete_existing()
    end

    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    repopulate_from_writer_lock()
    {:ok, @table}
  end

  defp delete_existing do
    :ets.delete(@table)
  rescue
    ArgumentError -> :ok
  end

  # During the initial boot WriterLock is not started yet; during a Table
  # restart it is alive and holds the authoritative session map.
  defp repopulate_from_writer_lock do
    case Process.whereis(CodingAgent.Core.Workspace.WriterLock) do
      nil ->
        :ok

      _pid ->
        try do
          case CodingAgent.Core.Workspace.WriterLock.snapshot() do
            {:ok, entries} ->
              Enum.each(entries, fn {session_id, roots, pid} ->
                :ets.insert(@table, {session_id, roots, pid})
              end)

            _ ->
              :ok
          end
        catch
          _, _ -> :ok
        end
    end
  end
end
