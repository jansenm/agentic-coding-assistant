# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Environment.Table do
  @moduledoc """
  Ephemeral in-memory storage for host-resolved workspace environments.

  Rows are `{session_id, %{owner: pid, env: %{sandbox_key => %{KEY => VALUE}}}}`.
  Secrets never enter `Session.State`, events, display rows, logs, prompts or
  checkpoints; they live only here for the lifetime of the session process.
  A fresh session instance under the same id replaces the row, and the
  abnormal-exit guardian only removes its own row.
  """

  use GenServer

  @name CodingAgent.WorkspaceEnvs

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc false
  def table_name, do: @name

  @doc "Stores the runtime env for `session_id`, owned by `owner`."
  @spec put(String.t(), map(), pid()) :: :ok
  def put(id, env, owner \\ self())
      when is_binary(id) and is_map(env) and is_pid(owner) do
    call({:put, id, env, owner}, :ok)
  end

  @doc "Deletes the row when owned by `owner` (or unconditionally when nil)."
  @spec delete(String.t(), pid() | nil) :: :ok
  def delete(id, owner \\ nil) when is_binary(id) do
    call({:delete, id, owner}, :ok)
  end

  @doc "Returns the runtime env map for `session_id`, or `%{}`."
  @spec get(String.t()) :: %{String.t() => %{String.t() => String.t()}}
  def get(id) when is_binary(id) do
    case fetch_row(id) do
      %{env: env} when is_map(env) -> env
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp fetch_row(id) do
    case :ets.whereis(@name) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(@name, id) do
          [{^id, row}] -> row
          _ -> nil
        end
    end
  end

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
  def handle_call({:put, id, env, owner}, _from, state) do
    :ets.insert(@name, {id, %{owner: owner, env: env}})
    {:reply, :ok, state}
  end

  def handle_call({:delete, id, nil}, _from, state) do
    :ets.delete(@name, id)
    {:reply, :ok, state}
  end

  def handle_call({:delete, id, owner}, _from, state) do
    case fetch_row(id) do
      %{owner: ^owner} -> :ets.delete(@name, id)
      _ -> :ok
    end

    {:reply, :ok, state}
  end
end
