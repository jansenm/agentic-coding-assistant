# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Reaper.Server do
  @moduledoc """
  Supervised timer that runs `CodingAgent.Core.Workspace.Reaper.run/1` once
  shortly after application start and then periodically.

  The startup scan is delayed briefly (`initial_delay_ms`) so mounts and the
  store are ready; tests disable both delays through the
  `:workspace_reaper` application env. A scan failure is logged and never
  takes down the server or the application.
  """

  use GenServer

  require Logger

  alias CodingAgent.Core.Workspace.Reaper

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    server_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, server_opts)
  end

  @impl true
  def init(opts) do
    state = %{
      interval_ms: Keyword.get(opts, :interval_ms, Reaper.interval_ms()),
      initial_delay_ms: Keyword.get(opts, :initial_delay_ms, Reaper.initial_delay_ms()),
      runner: Keyword.get(opts, :runner, fn -> Reaper.run() end),
      timer: nil
    }

    {:ok, arm(state, state.initial_delay_ms)}
  end

  @impl true
  def handle_info(:scan, state) do
    state = %{state | timer: nil}
    run_scan(state.runner)
    {:noreply, arm(state, state.interval_ms)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp arm(state, :never), do: %{state | timer: nil}

  defp arm(state, delay) when is_integer(delay) and delay >= 0 do
    %{state | timer: Process.send_after(self(), :scan, delay)}
  end

  defp run_scan(runner) do
    result = runner.()

    if is_map(result) do
      sessions = Map.get(result, :sessions, 0)
      handoffs = Map.get(result, :handoffs, 0)
      pending_roots = Map.get(result, :pending_roots, Map.get(result, :pending, 0))
      pending_handoffs = Map.get(result, :pending_handoffs, 0)

      if sessions + handoffs > 0 do
        Logger.info(
          "workspace reaper removed #{sessions} session(s) and #{handoffs} handoff artifact(s)"
        )
      end

      if pending_roots > 0 do
        Logger.info(
          "workspace reaper: #{pending_roots} missing session workspace root(s) in grace period"
        )
      end

      if pending_handoffs > 0 do
        Logger.info(
          "workspace reaper: #{pending_handoffs} orphan handoff artifact(s) in grace period"
        )
      end
    end

    :ok
  rescue
    error ->
      Logger.warning("workspace reaper scan failed: #{Exception.message(error)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("workspace reaper scan failed: #{inspect({kind, reason})}")
      :ok
  end
end
