# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.About do
  @moduledoc """
  The `/about` snapshot: application, paths and runtime environment.

  Built once per open, formatted as styled dialog lines. Secrets are never
  read or printed — only paths and resolved capability labels.
  """

  alias CodingAgent.Core.{Config, External, UserConfig}
  alias CodingAgent.Core.Providers.Catalog
  alias CodingAgent.Core.Providers.Catalog.Refresh
  alias CodingAgent.Core.Sandbox
  alias CodingAgent.Core.Session.Store
  alias CodingAgent.UI.Breeze.Dialog

  @label_width 10

  @doc """
  Builds the `/about` lines.

  Options: `:workspace`, `:workspace_root`, `:facts` (a complete map, for
  deterministic tests).
  """
  @spec lines(keyword()) :: [Dialog.line()]
  def lines(opts \\ []) do
    facts = Keyword.get(opts, :facts) || collect(opts)

    [
      Dialog.heading("application"),
      row("version", facts.version),
      row("build", facts.build),
      row("runtime", facts.runtime),
      Dialog.blank(),
      Dialog.heading("paths"),
      row("store", facts.store),
      row("state", facts.state_dir),
      row("config", facts.config_global),
      row("project", facts.config_project),
      row("data", facts.data_dir),
      row("log", facts.log),
      Dialog.blank(),
      Dialog.heading("workspace"),
      row("name", facts.workspace),
      row("root", facts.workspace_root),
      Dialog.blank(),
      Dialog.heading("environment"),
      row("gitspace", facts.gitspace),
      row("sandbox", facts.sandbox),
      row("catalog", facts.catalog),
      row("search", facts.search)
    ]
  end

  @doc "Collects the live environment facts."
  @spec collect(keyword()) :: map()
  def collect(opts \\ []) do
    workspace_root =
      Keyword.get(opts, :workspace_root) ||
        File.cwd!()

    config_project =
      case Keyword.get(opts, :project_config_dir) do
        nil -> project_config_line(workspace_root)
        dir -> dir
      end

    %{
      version: app_version(),
      build: build_mode(),
      runtime: "#{System.version()} · OTP #{System.otp_release()} · #{architecture()}",
      store: Store.path(),
      state_dir: Config.state_dir(),
      config_global: config_dir_line(UserConfig.global_dir()),
      config_project: config_project,
      data_dir: UserConfig.data_dir(),
      log: Path.join(Config.state_dir(), "tui.log"),
      workspace: Keyword.get(opts, :workspace) || "-",
      workspace_root: workspace_root || "-",
      gitspace: gitspace_line(),
      sandbox: sandbox_line(),
      catalog: catalog_line(),
      search: search_line()
    }
  end

  defp row(label, value) do
    Dialog.line([
      Dialog.span(String.pad_trailing(label, @label_width), "text-primary"),
      Dialog.span(" "),
      Dialog.span(to_string(value || "-"), "text")
    ])
  end

  defp app_version do
    case Application.spec(:coding_agent, :vsn) do
      nil -> "unknown"
      vsn -> to_string(vsn)
    end
  end

  defp build_mode do
    cond do
      is_binary(System.get_env("RELEASE_ROOT")) or is_binary(System.get_env("RELEASE_NAME")) ->
        "OTP release"

      true ->
        "source (mix)"
    end
  end

  defp architecture do
    :erlang.system_info(:system_architecture) |> List.to_string()
  rescue
    _ -> "unknown"
  end

  defp config_dir_line(dir) do
    files =
      ["config.toml", "ui.toml", "permissions.toml", "agents"]
      |> Enum.filter(&File.exists?(Path.join(dir, &1)))

    if files == [],
      do: dir <> " (no files yet)",
      else: dir <> " (" <> Enum.join(files, ", ") <> ")"
  end

  defp project_config_line(nil), do: "-"

  defp project_config_line(root) do
    dir = Path.join(root, ".coding-agent")
    if File.dir?(dir), do: config_dir_line(dir), else: dir <> " (not present)"
  end

  defp gitspace_line do
    case System.find_executable("gitspace") do
      nil ->
        "not found"

      exe ->
        case command_version(exe, ["--version"]) do
          nil -> exe
          version -> "#{exe} · #{version}"
        end
    end
  end

  defp sandbox_line do
    configured = Sandbox.configured()
    impl = Sandbox.impl()

    cond do
      impl != nil and impl == configured ->
        "#{inspect(impl)} (available)"

      impl != nil ->
        "#{inspect(configured)} → #{inspect(impl)}"

      true ->
        "#{inspect(configured)} (unavailable)"
    end
  end

  defp catalog_line do
    state = if Catalog.ready?(), do: "loaded", else: "loading"
    "#{Refresh.artifact_path()} · #{state} · #{Catalog.snapshot_age()}"
  end

  defp search_line do
    status = fn tool ->
      case External.probe(tool) do
        {:ok, path} -> "#{tool}: #{path}"
        :error -> "#{tool}: missing"
      end
    end

    status.(:rg) <> " · " <> status.(:fd)
  end

  defp command_version(exe, args) do
    task =
      Task.async(fn ->
        System.cmd(exe, args, stderr_to_stdout: true)
      end)

    case Task.yield(task, 500) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, 0}} ->
        output |> String.split("\n", trim: true) |> List.first() |> to_string() |> String.trim()

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end
end
