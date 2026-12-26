# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Environment do
  @moduledoc """
  Host-side resolution of Gitspace workspace/member environment (phase 03).

  The host runs outside the worker sandbox and asks `gitspace env <target>
  --values --json` for each member sandbox. Gitspace remains the single
  owner of dotenv parsing, interpolation/blocked-key validation, layer order
  and `GITSPACE_*` precedence; the Coding Agent only consumes the resolved
  key/value pairs and keeps them in memory.

  The returned map is keyed by sandbox key (`sandbox.id` / label) and is
  kept in the ephemeral `Environment.Table` for the lifetime of the session
  process. It never enters `Session.State`, the store, events, display rows,
  logs, prompts or checkpoints. Secret values therefore never leak into
  persistence or client-visible state.

  Plain single-directory fallback workspaces (not backed by Gitspace) are
  not resolved here and keep the start process environment unchanged. For a
  Gitspace workspace a resolver failure fails closed.

  Gitspace reports a key with `source: "process"` when only its own process
  environment defines it — release variables such as `RELEASE_*`/`ROOTDIR`
  that belong to the gitspace server. Those entries are dropped here: the
  agent's children must see the workspace environment, not the environment of
  the process that happened to serve the request.
  """

  alias CodingAgent.Core.Workspace
  alias CodingAgent.Core.Workspace.Environment.Table
  alias CodingAgent.Core.Workspace.Sandbox

  @type sandbox_env :: %{String.t() => %{String.t() => String.t()}}
  @type error :: %{
          code: :gitspace_env_failed,
          message: String.t(),
          hint: String.t() | nil,
          details: term()
        }

  @doc "Stable key of a sandbox in the runtime environment map."
  @spec key(Sandbox.t() | map() | nil) :: String.t()
  def key(%Sandbox{} = sandbox), do: sandbox.id || Sandbox.label(sandbox)

  def key(%{} = sandbox) do
    Map.get(sandbox, :id) || Sandbox.label(sandbox)
  end

  def key(nil), do: "local"

  @doc "Returns the ephemeral runtime env map stored for a session id."
  @spec runtime_env(String.t()) :: sandbox_env()
  def runtime_env(session_id) when is_binary(session_id), do: Table.get(session_id)

  @doc "Returns the environment for one sandbox of a session, or `%{}`."
  @spec env_for_sandbox(String.t(), Sandbox.t() | map() | nil) :: %{String.t() => String.t()}
  def env_for_sandbox(session_id, sandbox) when is_binary(session_id) do
    session_id
    |> runtime_env()
    |> Map.get(key(sandbox), %{})
  end

  @doc """
  Resolves runtime environment for a Resolver result map.

  A `:fallback` workspace (plain directory) resolves to `{:ok, %{}}`.
  """
  @spec resolve(map(), keyword()) :: {:ok, sandbox_env()} | {:error, error()}
  def resolve(%{workspace: workspace, sandboxes: sandboxes} = resolved, opts \\ []) do
    if Map.get(resolved, :source) in [:fallback, :env] or
         Map.get(workspace, :env_source) == :env do
      {:ok, %{}}
    else
      do_resolve(workspace, sandboxes, opts)
    end
  end

  @doc """
  Resolves runtime environment for an already constructed workspace/binding
  (resume/attach, Move/Fork/Handoff). Only Gitspace workspaces are resolved.
  """
  @spec resolve_for_workspace(Workspace.t(), [Sandbox.t()], keyword()) ::
          {:ok, sandbox_env()} | {:error, error()}
  def resolve_for_workspace(%Workspace{} = workspace, sandboxes, opts \\ []) do
    cond do
      Map.get(workspace, :env_source) == :env ->
        {:ok, %{}}

      Map.get(workspace, :gitspace?, false) or is_binary(Map.get(workspace, :manifest_hash)) ->
        do_resolve(workspace, sandboxes, opts)

      true ->
        {:ok, %{}}
    end
  end

  defp do_resolve(workspace, sandboxes, opts) do
    if Keyword.get(opts, :resolve_env, true) == false do
      {:ok, %{}}
    else
      runner = Keyword.get(opts, :gitspace_env_runner, &default_runner/3)
      env = normalize_env(Keyword.get(opts, :env))
      cwd = Keyword.get(opts, :cwd) || File.cwd!()

      Enum.reduce_while(sandboxes, {:ok, %{}}, fn %Sandbox{} = sandbox, {:ok, acc} ->
        target = target_for(workspace, sandbox)

        case run_and_parse(runner, target, env, cwd) do
          {:ok, values} -> {:cont, {:ok, Map.put(acc, key(sandbox), values)}}
          {:error, reason} -> {:halt, {:error, error(target, reason)}}
        end
      end)
    end
  end

  defp run_and_parse(runner, target, env, cwd) do
    try do
      case runner.(target, env, cwd) do
        {:ok, payload} -> parse_payload(payload)
        {:error, reason} -> {:error, reason}
        other -> {:error, {:invalid_runner_result, other}}
      end
    rescue
      exception -> {:error, {:gitspace_env_unavailable, Exception.message(exception)}}
    catch
      kind, reason -> {:error, {:gitspace_env_unavailable, {kind, reason}}}
    end
  end

  defp target_for(%Workspace{} = workspace, %Sandbox{} = sandbox) do
    member = sandbox.member || sandbox.name || sandbox.id

    cond do
      is_binary(workspace.name) and workspace.name != "" and is_binary(member) and member != "" ->
        "#{workspace.name}:#{member}"

      is_binary(sandbox.root) and sandbox.root != "" ->
        sandbox.root

      true ->
        workspace.root
    end
  end

  defp target_for(workspace, sandbox) when is_map(workspace) do
    workspace
    |> Workspace.from_map()
    |> target_for(Sandbox.from_map(sandbox))
  end

  @doc false
  @spec default_runner(String.t(), map(), String.t()) ::
          {:ok, String.t() | map()} | {:error, term()}
  def default_runner(target, env, cwd) do
    case System.find_executable("gitspace") do
      nil ->
        {:error, :gitspace_unavailable}

      exe ->
        try do
          cmd_env =
            env
            |> Enum.filter(fn {key, value} -> is_binary(key) and is_binary(value) end)

          {output, status} =
            System.cmd(exe, ["env", target, "--values", "--json"],
              cd: cwd,
              env: cmd_env,
              stderr_to_stdout: true
            )

          if status == 0 do
            {:ok, output}
          else
            {:error, {:gitspace_env_failed, status, error_message(output)}}
          end
        rescue
          exception -> {:error, {:gitspace_env_unavailable, Exception.message(exception)}}
        catch
          kind, reason -> {:error, {:gitspace_env_unavailable, {kind, reason}}}
        end
    end
  end

  defp error_message(output) when is_binary(output) do
    case Jason.decode(output) do
      {:ok, %{"error" => %{"message" => message}}} when is_binary(message) -> message
      _ -> nil
    end
  end

  defp error_message(_), do: nil

  defp parse_payload(payload) when is_map(payload) do
    extract_entries(payload)
  end

  defp parse_payload(payload) when is_binary(payload) do
    case Jason.decode(payload) do
      {:ok, decoded} when is_map(decoded) -> extract_entries(decoded)
      {:ok, _} -> {:error, :invalid_gitspace_env_payload}
      {:error, reason} -> {:error, {:invalid_gitspace_env_json, Exception.message(reason)}}
    end
  end

  defp parse_payload(_), do: {:error, :invalid_gitspace_env_payload}

  defp extract_entries(%{"ok" => false, "error" => error}) do
    {:error, {:gitspace_env_error, Map.get(error, "message"), Map.get(error, "hint")}}
  end

  defp extract_entries(map) do
    data =
      cond do
        is_map(Map.get(map, "data")) -> Map.get(map, "data")
        Map.has_key?(map, "entries") -> map
        true -> nil
      end

    entries =
      cond do
        is_map(data) -> Map.get(data, "entries")
        true -> nil
      end

    case entries do
      list when is_list(list) ->
        Enum.reduce_while(list, {:ok, %{}}, fn entry, {:ok, acc} ->
          case env_entry(entry) do
            {:ok, key, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
            :skip -> {:cont, {:ok, acc}}
            :error -> {:halt, {:error, :invalid_gitspace_env_entry}}
          end
        end)

      _ ->
        {:error, :invalid_gitspace_env_payload}
    end
  end

  # Gitspace ships a key with `source: "process"` when only its own process
  # environment knows it. Those values belong to the gitspace server (release
  # variables such as `RELEASE_*`/`ROOTDIR`), not to the workspace, so they are
  # dropped instead of inherited by the agent's children.
  defp env_entry(%{"source" => "process"}), do: :skip
  defp env_entry(%{source: "process"}), do: :skip

  defp env_entry(%{"key" => key, "value" => value})
       when is_binary(key) and is_binary(value),
       do: {:ok, key, value}

  defp env_entry(%{key: key, value: value}) when is_binary(key) and is_binary(value),
    do: {:ok, key, value}

  defp env_entry(_), do: :error

  defp normalize_env(nil), do: System.get_env()

  defp normalize_env(env) when is_map(env) do
    env
    |> Enum.filter(fn {key, value} -> is_binary(key) and is_binary(value) end)
    |> Map.new()
  end

  defp normalize_env(env) when is_list(env) do
    env
    |> Enum.filter(fn
      {key, value} when is_binary(key) and is_binary(value) -> true
      _ -> false
    end)
    |> Map.new()
  end

  defp error(target, reason) do
    %{
      code: :gitspace_env_failed,
      message:
        "could not resolve the Gitspace environment for #{inspect(target)}: #{format_reason(reason)}",
      hint:
        "install/update gitspace and run `gitspace env #{target} --values --json` on the host",
      details: reason
    }
  end

  defp format_reason({:gitspace_env_failed, status, message}) when is_binary(message),
    do: "gitspace exited #{status}: #{message}"

  defp format_reason({:gitspace_env_failed, status}), do: "gitspace exited #{status}"
  defp format_reason(:gitspace_unavailable), do: "gitspace executable not found"
  defp format_reason({:gitspace_env_error, message, _hint}) when is_binary(message), do: message
  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
