# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Resolver do
  @moduledoc """
  Resolves the workspace context a session/TUI starts in (phase 03/04 step 3).

  Resolution order:

    1. an explicit manifest map or JSON string (`:manifest`);
    2. an explicit manifest file (`:manifest_path`);
    3. `CODING_AGENT_WORKSPACE_MANIFEST` / `AGENT_WORKSPACE_MANIFEST` (a path
       or inline JSON object);
    4. auto-detection: ask the host's `gitspace workspace manifest --json`
       CLI for the current directory. Outside a known Gitspace context an
       error from this probe falls back to the plain-directory session;
    5. if Gitspace context variables (`GITSPACE_*`) are present but the CLI
       is unavailable/too old, derive the workspace from those variables;
    6. fallback: a single-directory workspace (`Workspace.from_root/1`) with
       one sandbox at the current directory.

  The resolver never touches the Gitspace index or database itself and never
  parses `.gitspace.json`; Gitspace owns target resolution. The manifest is
  consumed only through `Core.Workspace.Manifest`.

  Options (used by the CLI and tests):

    * `:manifest` — decoded map or JSON string;
    * `:manifest_path` — path to a manifest JSON file;
    * `:env` — environment map (defaults to the process environment);
    * `:cwd` — directory used for auto-detection/fallback;
    * `:gitspace_runner` — `fn env_map, cwd -> {:ok, json_or_map} | {:error, reason}`;
    * `:gitspace_env_runner` — `fn target, env_map, cwd -> {:ok, json_or_map} | {:error, reason}`
      used to resolve `gitspace env <target> --values --json` per sandbox;
    * `:resolve_env` — set `false` to skip workspace env resolution (tests/tools);
    * `:auto_detect` — set `false` to skip the CLI probe.
  """

  alias CodingAgent.Core.Workspace
  alias CodingAgent.Core.Workspace.{Environment, Manifest, Sandbox}

  @manifest_env_vars ~w(CODING_AGENT_WORKSPACE_MANIFEST AGENT_WORKSPACE_MANIFEST)

  @gitspace_context_vars ~w(
    GITSPACE_WORKSPACE
    GITSPACE_WORKSPACE_PATH
    GITSPACE_PROJECT
    GITSPACE_TOPIC
    GITSPACE_PATH
    GITSPACE_MEMBER
    GITSPACE_REPO
  )

  @type source :: :manifest | :env | :fallback

  @type resolved :: %{
          workspace: Workspace.t(),
          sandboxes: [Sandbox.t()],
          source: source(),
          env: Environment.sandbox_env()
        }

  @doc "Resolves the workspace context, including runtime-only Gitspace env."
  @spec resolve(keyword()) :: {:ok, resolved()} | {:error, term()}
  def resolve(opts \\ []) do
    env = normalize_env(Keyword.get(opts, :env))
    cwd = opts |> Keyword.get(:cwd) |> default_cwd()

    result =
      cond do
        manifest = Keyword.get(opts, :manifest) ->
          manifest
          |> parse_manifest_input()
          |> with_source(:manifest)

        path = Keyword.get(opts, :manifest_path) ->
          path
          |> Manifest.from_file()
          |> with_source(:manifest)

        env_manifest = manifest_from_env(env) ->
          env_manifest
          |> parse_env_manifest()
          |> with_source(:manifest)

        true ->
          resolve_detected(opts, env, cwd)
      end

    with {:ok, resolved} <- result do
      attach_environment(resolved, opts)
    end
  end

  defp attach_environment(%{source: :fallback} = resolved, _opts) do
    {:ok, Map.put(resolved, :env, %{})}
  end

  # The GITSPACE_* fallback context already IS the environment source; asking
  # `gitspace env` again here would make a missing/old CLI fail closed even
  # though the caller intentionally used the environment fallback.
  defp attach_environment(%{source: :env} = resolved, _opts) do
    {:ok, Map.put(resolved, :env, %{})}
  end

  defp attach_environment(%{} = resolved, opts) do
    case Environment.resolve(resolved, opts) do
      {:ok, env} -> {:ok, Map.put(resolved, :env, env)}
      {:error, error} -> {:error, error}
    end
  end

  # -- Explicit inputs ---------------------------------------------------------

  defp parse_manifest_input(value) when is_map(value), do: Manifest.from_map(value)

  defp parse_manifest_input(value) when is_binary(value) do
    cond do
      String.starts_with?(String.trim(value), "{") -> Manifest.from_json(value)
      File.regular?(value) -> Manifest.from_file(value)
      true -> Manifest.from_json(value)
    end
  end

  defp parse_manifest_input(other), do: Manifest.from_json(other)

  defp parse_env_manifest(value) when is_binary(value) do
    if String.starts_with?(String.trim(value), "{") do
      Manifest.from_json(value)
    else
      Manifest.from_file(value)
    end
  end

  # -- Auto-detection ----------------------------------------------------------

  defp resolve_detected(opts, env, cwd) do
    gitspace_env? = gitspace_env?(env)

    if Keyword.get(opts, :auto_detect, true) do
      case fetch_manifest(opts, env, cwd) do
        {:ok, payload} ->
          case parse_fetched(payload) do
            {:ok, result} ->
              {:ok, Map.put(result, :source, :manifest)}

            {:error, error} ->
              recover_or_fallback(error, gitspace_env?, env, cwd)
          end

        {:error, reason} ->
          recover_or_fallback(reason, gitspace_env?, env, cwd)
      end
    else
      fallback(gitspace_env?, env, cwd)
    end
  end

  defp recover_or_fallback(reason, gitspace_env?, env, cwd) do
    if gitspace_env? do
      if recoverable_without_manifest?(reason) do
        {:ok, env_context(env, cwd) |> Map.put(:source, :env)}
      else
        {:error, normalize_error(reason)}
      end
    else
      {:ok, plain_fallback(cwd) |> Map.put(:source, :fallback)}
    end
  end

  defp fallback(true, env, cwd), do: {:ok, env_context(env, cwd) |> Map.put(:source, :env)}
  defp fallback(false, _env, cwd), do: {:ok, plain_fallback(cwd) |> Map.put(:source, :fallback)}

  defp parse_fetched(payload) when is_map(payload), do: Manifest.from_map(payload)

  defp parse_fetched(payload) when is_binary(payload) do
    Manifest.from_json(payload)
  end

  defp parse_fetched(other), do: Manifest.from_json(other)

  defp recoverable_without_manifest?(:gitspace_unavailable), do: true
  defp recoverable_without_manifest?({:gitspace_unavailable, _}), do: true
  defp recoverable_without_manifest?({:gitspace_failed, _}), do: true
  defp recoverable_without_manifest?(:enoent), do: true
  defp recoverable_without_manifest?(%{code: code}) when code in ["usage", :usage], do: true

  defp recoverable_without_manifest?(_error), do: false

  defp normalize_error(%{code: _} = error), do: error

  defp normalize_error(reason) do
    %{
      code: :gitspace_error,
      message: "could not resolve the Gitspace workspace manifest: #{inspect(reason)}",
      hint: "run `gitspace doctor reindex` on the host or pass a manifest explicitly",
      details: reason
    }
  end

  defp fetch_manifest(opts, env, cwd) do
    runner = Keyword.get(opts, :gitspace_runner, &default_gitspace_runner/2)
    runner.(env, cwd)
  end

  @doc false
  @spec default_gitspace_runner(map(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def default_gitspace_runner(env, cwd) do
    case System.find_executable("gitspace") do
      nil ->
        {:error, :gitspace_unavailable}

      exe ->
        try do
          cmd_env =
            env
            |> Enum.filter(fn {key, value} -> is_binary(key) and is_binary(value) end)

          {output, status} =
            System.cmd(exe, ["workspace", "manifest", "--json"],
              cd: cwd,
              env: cmd_env,
              stderr_to_stdout: true
            )

          if is_binary(output) and String.trim(output) != "" do
            {:ok, output}
          else
            {:error, {:gitspace_failed, status}}
          end
        rescue
          error -> {:error, {:gitspace_unavailable, Exception.message(error)}}
        catch
          kind, reason -> {:error, {:gitspace_unavailable, {kind, reason}}}
        end
    end
  end

  # -- Environment fallback ----------------------------------------------------

  defp env_context(env, cwd) do
    project = blank_to_nil(env["GITSPACE_PROJECT"])
    topic = blank_to_nil(env["GITSPACE_TOPIC"])
    root = blank_to_nil(env["GITSPACE_WORKSPACE_PATH"]) || cwd
    member_path = blank_to_nil(env["GITSPACE_PATH"]) || cwd
    labels = parse_labels(env["GITSPACE_LABELS"])
    role = blank_to_nil(env["GITSPACE_ROLE"]) || role_from_labels(labels)

    member_name =
      blank_to_nil(env["GITSPACE_MEMBER"]) ||
        blank_to_nil(env["GITSPACE_REPO"]) ||
        Path.basename(member_path)

    repo = blank_to_nil(env["GITSPACE_REPO"]) || member_name

    workspace_name =
      blank_to_nil(env["GITSPACE_WORKSPACE"]) ||
        (project && topic && "#{project}@#{topic}") ||
        Workspace.from_root(root).name

    base = blank_to_nil(env["GITSPACE_BASE"])

    sandbox =
      Sandbox.from_root(member_path,
        id: member_name,
        repo: repo,
        member: blank_to_nil(env["GITSPACE_MEMBER"]),
        name: member_name,
        branch: blank_to_nil(env["GITSPACE_BRANCH"]),
        ref: base,
        base: base,
        role: role,
        ownership: "owned"
      )

    marker = Path.join(root, ".gitspace.json")

    workspace =
      Workspace.new(
        name: workspace_name,
        project: project,
        topic: topic,
        root: root,
        marker_path: if(File.regular?(marker), do: marker, else: nil),
        labels: Enum.sort(labels),
        gitspace?: true,
        env_source: :env
      )

    %{workspace: workspace, sandboxes: [sandbox]}
  end

  defp plain_fallback(cwd) do
    workspace = Workspace.from_root(cwd)
    sandbox = Sandbox.from_root(cwd)
    %{workspace: workspace, sandboxes: [sandbox]}
  end

  defp parse_labels(nil), do: []

  defp parse_labels(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, list} when is_list(list) ->
        list |> Enum.filter(&is_binary/1)

      _ ->
        []
    end
  end

  defp parse_labels(list) when is_list(list), do: Enum.filter(list, &is_binary/1)

  defp role_from_labels(labels) do
    labels
    |> Enum.filter(&String.starts_with?(&1, "role:"))
    |> Enum.sort()
    |> Enum.map(&String.replace_prefix(&1, "role:", ""))
    |> List.first()
  end

  # -- Helpers -----------------------------------------------------------------

  defp manifest_from_env(env) do
    Enum.find_value(@manifest_env_vars, fn var ->
      case Map.get(env, var) do
        value when is_binary(value) and value != "" -> value
        _ -> nil
      end
    end)
  end

  defp gitspace_env?(env) do
    Enum.any?(@gitspace_context_vars, fn var ->
      case Map.get(env, var) do
        value when is_binary(value) and value != "" -> true
        _ -> false
      end
    end)
  end

  defp normalize_env(nil) do
    System.get_env()
    |> Map.new()
    |> normalize_env()
  end

  defp normalize_env(env) when is_map(env) do
    Map.new(env, fn {key, value} -> {to_string(key), value} end)
  end

  defp normalize_env(env) when is_list(env) do
    Map.new(env, fn {key, value} -> {to_string(key), value} end)
  end

  defp default_cwd(nil), do: File.cwd!()
  defp default_cwd(cwd) when is_binary(cwd), do: Path.expand(cwd)

  defp with_source({:ok, result}, source), do: {:ok, Map.put(result, :source, source)}
  defp with_source({:error, _} = error, _source), do: error

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil
end
