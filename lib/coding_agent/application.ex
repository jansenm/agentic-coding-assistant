# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Application do
  @moduledoc """
  OTP application for the coding agent.

  Supervision tree per ADR 003/008: the process
  registries, the user-interrupt coordinator (its ETS flag/handle table
  must outlive the process that raises the stop), the compaction
  summarize-task supervisor (compaction tasks must NOT be linked to the
  session process — a provider-stack crash inside the summarize call is
  contained there) and the dynamic session supervisor.
  """

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    publish_keys()
    check_sandbox()

    children = [
      {Registry, keys: :unique, name: CodingAgent.Registry},
      {Registry,
       keys: :duplicate, name: CodingAgent.EventRegistry, partitions: System.schedulers_online()},
      # stable owner of the interrupt flag/cancel ETS table (OTP review 7):
      # the table survives a restart of the coordinator process
      CodingAgent.Core.Interrupt.Table,
      CodingAgent.Core.Interrupt,
      # writer ownership per sandbox checkout (phase 04 step 4); the table
      # owner preserves registrations across a WriterLock restart
      CodingAgent.Core.Workspace.WriterLock.Table,
      CodingAgent.Core.Workspace.WriterLock,
      CodingAgent.Core.Workspace.Environment.Table,
      # owns the model catalog (llm_db): warms it in the background so the
      # session mount never blocks on the ~3.7s cold load, and is the one
      # access point for our code (ADR 039).
      CodingAgent.Core.Providers.Catalog,
      # owns the session store's single SQLite connection (see Store):
      # one connection per store path, serialising this VM's access.
      CodingAgent.Core.Session.Store,
      # Control API event fan-out + client-PID monitoring (phase 02, ADR 058)
      CodingAgent.Control.Server,
      # startup + periodic reconciliation for deleted workspaces (ADR 055)
      CodingAgent.Core.Workspace.Reaper.Server,
      # Two named Task.Supervisors, used directly: the library already
      # declares the child spec (`type: :supervisor`, `id:` from the
      # name), so a wrapper module would only hand-roll what it provides
      # — and a hand-rolled copy can get the process type wrong, which is
      # how this pair was broken (a plain `Supervisor` answers no
      # `{:start_task, …}`, review N84/N85).
      {Task.Supervisor, name: CodingAgent.Core.Session.Compactor.TaskSupervisor},
      {Task.Supervisor, name: CodingAgent.Core.Session.TurnTaskSupervisor},
      CodingAgent.Core.Session.Supervisor
    ]

    case Supervisor.start_link(children, strategy: :one_for_one, name: CodingAgent.Supervisor) do
      {:ok, _sup} = started ->
        maybe_start_cli()
        started

      error ->
        error
    end
  end

  # Remove the service runtime file on a graceful VM stop (systemd SIGTERM),
  # not just when Service.stop/1 is called explicitly. Do not stop the local
  # distribution here: the VM is shutting down and Node.stop/0 would block
  # application shutdown.
  @impl true
  def prep_stop(state) do
    case Application.get_env(:coding_agent, :service_runtime_path) do
      path when is_binary(path) -> _ = File.rm(path)
      _ -> :ok
    end

    state
  end

  # A release boots through this callback, not through `mix tui`, so the
  # binary's TUI has to start here. The flag is set in `config/runtime.exs`
  # for `:prod` only, which is what keeps `mix tui` (and `mix test`) from
  # starting a second TUI on top of the one the task starts.
  #
  # Linked, not supervised: the CLI owns the terminal and exits the VM when
  # the TUI stops. A crash in it must take the application down rather than
  # leave a VM whose screen nobody owns.
  defp maybe_start_cli do
    if Application.get_env(:coding_agent, :run_cli, false) do
      spawn_link(fn ->
        CodingAgent.CLI.run(:init.get_plain_arguments() |> Enum.map(&to_string/1))
      end)
    end

    :ok
  end

  # Startup sandbox check (ADR 015/030). This is a DIAGNOSTIC, not the
  # guard: the guard is session start (`Session.init/1`), which refuses
  # when no usable sandbox implementation is configured. The app itself still boots, so
  # the store/picker stay usable and the refusal surfaces with a readable
  # reason on the first session start.
  defp check_sandbox do
    case CodingAgent.Core.Sandbox.diagnose() do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "sandbox: confinement requested but unavailable — sessions will refuse " <>
            "to start. Reason: #{reason}"
        )
    end
  end

  # Push auth.toml credentials into req_llm's app env so req_llm's own
  # key resolution chain finds them (put_key(:<provider>_api_key, ...)).
  # A real env var wins: when one is set we publish nothing (req_llm
  # prefers app env over env var, so publishing would shadow it).
  # Providers come from config.toml [providers.*] (ADR 014); the
  # provider = "openai" indirection publishes under :openai_api_key too
  # (cloud models ride that provider — req_llm's :ollama never sends
  # auth).
  defp publish_keys do
    cfg = CodingAgent.Core.Config.snapshot(nil).config

    for provider <- CodingAgent.Core.Providers.list(cfg) do
      env_name = String.upcase(provider) <> "_API_KEY"

      if System.get_env(env_name) in [nil, ""] do
        case CodingAgent.Core.UserConfig.credential(provider) do
          {:ok, %{api_key: key}} ->
            ReqLLM.put_key(String.to_atom("#{provider}_api_key"), key)
            publish_indirect_keys(provider, key, cfg)

          _ ->
            :ok
        end
      end
    end
  end

  defp publish_indirect_keys(provider, key, cfg) do
    case CodingAgent.Core.Providers.resolve(provider, cfg) do
      {:ok, %CodingAgent.Core.Providers{req_provider: :openai}} ->
        ReqLLM.put_key(:openai_api_key, key)

      _ ->
        :ok
    end
  end
end
