# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Service do
  @moduledoc """
  Headless service mode for the Coding Agent (phase 02 step 3, ADR 060).

  The service runs the same OTP application and Core as the embedded TUI,
  but no terminal UI: it starts the registered node distribution through
  `CodingAgent.Control.Transport`, publishes the node runtime file, and
  rehydrates parked sessions from the store. Clients connect to the node and
  use `CodingAgent.Core.Control` / `CodingAgent.Control.Remote`; sessions keep
  running while no client is attached.

  Distribution safety is configured before the node starts: `ERL_EPMD_ADDRESS`
  defaults to loopback and `:inet_dist_use_interface` is pinned to
  `{127, 0, 0, 1}` unless the environment already overrides the EPMD address.
  The cookie stays the normal OS-user `~/.erlang.cookie` (systemd supplies
  `HOME`); no cookie is written to config or the runtime file.

  Logging in service mode uses the VM's normal logger output (journald under
  systemd); the terminal reset and file log handler belong to the TUI client
  only.
  """

  require Logger

  alias CodingAgent.Control.Transport
  alias CodingAgent.Core.{Config, Control}

  @typedoc "Result of `start/1`."
  @type info :: %{
          required(:node) => node(),
          required(:runtime_path) => String.t(),
          required(:rehydrated) => map()
        }

  @doc """
  Starts the headless service: pins the store, configures loopback
  distribution, starts the node transport and rehydrates parked sessions.

  Options:

    * `:store` — store selector for `Config.select_store!/1`;
    * `:runtime_path` / `:name` / `:user` / `:host` — forwarded to
      `Control.Transport.start/1`;
    * `:rehydrate` — `false` to skip, or keyword opts for
      `Core.Control.rehydrate_sessions/1` (default: parked sessions only);
    * `:loopback` — pin EPMD/distribution to loopback (default `true`).
  """
  @spec start(keyword()) :: {:ok, info()} | {:error, term()}
  def start(opts \\ []) when is_list(opts) do
    Config.select_store!(Keyword.get(opts, :store))
    configure_distribution(opts)

    case Transport.start(opts) do
      {:ok, node} ->
        path = Transport.runtime_path(opts)
        Application.put_env(:coding_agent, :service_runtime_path, path)
        report = rehydrate(opts)
        log_rehydrate(report)

        {:ok,
         %{
           node: node,
           runtime_path: path,
           rehydrated: report
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Stops the service node distribution and removes its runtime file."
  @spec stop(keyword()) :: :ok
  def stop(opts \\ []) when is_list(opts) do
    path = Transport.runtime_path(opts)

    case Application.get_env(:coding_agent, :service_runtime_path) do
      ^path -> Application.delete_env(:coding_agent, :service_runtime_path)
      _ -> :ok
    end

    Transport.stop(opts)
  end

  @doc "Status of the service distribution and runtime file."
  @spec status(keyword()) :: %{
          alive?: boolean(),
          node: node() | nil,
          runtime_path: String.t(),
          runtime_node: node() | nil
        }
  def status(opts \\ []), do: Transport.status(opts)

  @doc """
  Runs the service in the foreground (release / systemd `Type=simple`).
  Blocks until the VM stops; start-up failure is printed to stderr and passed
  to `halt.(1)`.
  """
  @spec run(keyword(), (integer() -> any())) :: any()
  def run(opts \\ [], halt \\ &System.halt/1) do
    case start(opts) do
      {:ok, info} ->
        Logger.info(
          "coding agent service listening on #{info.node} " <>
            "(runtime #{info.runtime_path}; rehydrated #{length(info.rehydrated.resumed)} session(s))"
        )

        wait()

      {:error, reason} ->
        IO.puts(:stderr, "coding agent service failed to start: #{inspect(reason)}")
        halt.(1)
    end
  end

  defp wait do
    receive do
      :stop -> :ok
    end
  end

  defp rehydrate(opts) do
    case Keyword.get(opts, :rehydrate, []) do
      false ->
        %{resumed: [], skipped: [], failed: []}

      rehydrate_opts when is_list(rehydrate_opts) ->
        {:ok, report} = Control.rehydrate_sessions(rehydrate_opts)
        report
    end
  end

  defp log_rehydrate(%{resumed: resumed, failed: failed}) do
    if resumed != [] do
      Logger.info("service rehydrated #{length(resumed)} parked session(s)")
    end

    if failed != [] do
      Logger.warning("service rehydrate failed for #{inspect(failed)}")
    end

    :ok
  end

  defp configure_distribution(opts) do
    if Keyword.get(opts, :loopback, true) do
      epmd = System.get_env("ERL_EPMD_ADDRESS")

      if epmd in [nil, ""] do
        System.put_env("ERL_EPMD_ADDRESS", "127.0.0.1")
      end

      if not Node.alive?() do
        try do
          Application.put_env(:kernel, :inet_dist_use_interface, {127, 0, 0, 1})
        rescue
          _ -> :ok
        end
      end
    end

    :ok
  end
end
