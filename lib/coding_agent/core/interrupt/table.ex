# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Interrupt.Table do
  @moduledoc """
  Stable owner and storage for the interrupt flags/cancel handles.

  The ETS table must outlive a restart of `CodingAgent.Core.Interrupt`
  (OTP review finding 7): a running stream's hard-cancel closure and a
  pending stop flag belong to the session's turn, not to the coordinator
  process. This supervised process owns the named table; the coordinator
  writes through it, and readers (`requested?/1`) still do a direct ETS
  lookup on the hot streaming path.

  Rows are `{session_id, %{requested?: boolean, at: ms | nil, cancel: fun | nil,
  owner: pid | nil}}`. `owner` is the session process instance that currently
  owns the id; the abnormal-exit guardian only clears its own row, so an old
  guardian cannot wipe a freshly restarted session reusing the same id.
  """

  use GenServer

  @name CodingAgent.Interrupts

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc false
  def table_name, do: @name

  @doc "Fetches one row; nil when the table is absent or the id unknown."
  @spec fetch(String.t()) :: map() | nil
  def fetch(id) do
    case :ets.whereis(@name) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(@name, id) do
          [{^id, row}] -> row
          _ -> nil
        end
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Marks `id` as stop-requested and returns the active cancel closure, if any."
  @spec request(String.t()) :: (-> any()) | nil
  def request(id), do: call({:request, id}, nil)

  @spec clear(String.t()) :: :ok
  def clear(id), do: call({:clear, id}, :ok)

  @spec own(String.t(), pid()) :: :ok
  def own(id, pid) when is_pid(pid) do
    call({:own, id, pid}, :ok)
  end

  @spec clear_for(String.t(), pid()) :: :ok
  def clear_for(id, pid) when is_pid(pid) do
    call({:clear_for, id, pid}, :ok)
  end

  @spec register(String.t(), (-> any())) :: :ok
  def register(id, fun) when is_function(fun, 0), do: call({:register, id, fun}, :ok)

  @spec unregister(String.t()) :: :ok
  def unregister(id), do: call({:unregister, id}, :ok)

  defp call(message, fallback) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, _ -> fallback
  end

  @impl true
  def init(:ok) do
    if :ets.whereis(@name) == :undefined do
      :ets.new(@name, [:set, :named_table, :protected, read_concurrency: true])
    end

    {:ok, %{}}
  end

  @impl true
  def handle_call({:request, id}, _from, state) do
    now = System.monotonic_time(:millisecond)
    row = fetch(id) || %{requested?: false, at: nil, cancel: nil, owner: nil}
    cancel = Map.get(row, :cancel)
    row = %{row | requested?: true, at: now}
    :ets.insert(@name, {id, row})
    {:reply, cancel, state}
  end

  def handle_call({:clear, id}, _from, state) do
    :ets.delete(@name, id)
    {:reply, :ok, state}
  end

  def handle_call({:own, id, pid}, _from, state) do
    row =
      case fetch(id) do
        %{owner: ^pid} = row ->
          row

        _ ->
          # A fresh process instance under the same id starts with a clean
          # stop flag/cancel handle; stale state from a killed predecessor
          # must not leak into it.
          %{requested?: false, at: nil, cancel: nil, owner: pid}
      end

    :ets.insert(@name, {id, row})
    {:reply, :ok, state}
  end

  def handle_call({:clear_for, id, pid}, _from, state) do
    case fetch(id) do
      %{owner: ^pid} -> :ets.delete(@name, id)
      _ -> :ok
    end

    {:reply, :ok, state}
  end

  def handle_call({:register, id, fun}, _from, state) do
    row = fetch(id) || %{requested?: false, at: nil, cancel: nil, owner: nil}
    :ets.insert(@name, {id, %{row | cancel: fun}})
    {:reply, :ok, state}
  end

  def handle_call({:unregister, id}, _from, state) do
    case fetch(id) do
      nil -> :ok
      row -> :ets.insert(@name, {id, %{row | cancel: nil}})
    end

    {:reply, :ok, state}
  end
end
