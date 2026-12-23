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
  owns the table for the lifetime of the application and never mutates it.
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
      :ets.delete(@table)
    end

    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, @table}
  end
end
