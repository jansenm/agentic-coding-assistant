# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Creation do
  @moduledoc """
  Gitspace workspace creation through the CLI/JSON contract (phase 05).

  The UI only picks a project, topic, optional base/branch and member
  repositories. Everything that decides what a workspace *is* stays in
  Gitspace: this module builds `gitspace workspace new ... --json`
  invocations, consumes their JSON envelope and exposes a dry-run preview
  plus the confirmed create call. Nothing here reads or writes the
  Gitspace index or `.gitspace.json` directly.
  """

  alias CodingAgent.Core.Workspace
  alias CodingAgent.Core.Workspace.Sandbox

  @gitspace_timeout_ms 15_000

  defmodule Project do
    @moduledoc "One Gitspace project row for the creation dialog."

    @type t :: %__MODULE__{
            name: String.t() | nil,
            path: String.t() | nil,
            description: String.t() | nil,
            branch_template: String.t() | nil,
            default_ref: String.t() | nil,
            repos: [String.t()],
            missing_repos: [String.t()],
            workspaces: non_neg_integer()
          }

    defstruct name: nil,
              path: nil,
              description: nil,
              branch_template: nil,
              default_ref: nil,
              repos: [],
              missing_repos: [],
              workspaces: 0
  end

  defmodule Member do
    @moduledoc "One planned/created member row from a workspace result."

    @type t :: %__MODULE__{
            repo: String.t() | nil,
            remote_key: String.t() | nil,
            name: String.t() | nil,
            ownership: String.t() | nil,
            branch: String.t() | nil,
            detached: boolean(),
            ref: String.t() | nil,
            head: String.t() | nil,
            role: String.t() | nil,
            action: String.t() | nil,
            path: String.t() | nil
          }

    defstruct repo: nil,
              remote_key: nil,
              name: nil,
              ownership: nil,
              branch: nil,
              detached: false,
              ref: nil,
              head: nil,
              role: nil,
              action: nil,
              path: nil
  end

  defmodule Source do
    @moduledoc "One Gitspace source workspace row for the creation picker."

    @type t :: %__MODULE__{
            name: String.t() | nil,
            project: String.t() | nil,
            topic: String.t() | nil,
            path: String.t() | nil,
            labels: [String.t()],
            members: [Member.t()]
          }

    defstruct name: nil,
              project: nil,
              topic: nil,
              path: nil,
              labels: [],
              members: []
  end

  defmodule Result do
    @moduledoc "A `workspace new` result (dry-run or real)."

    @type t :: %__MODULE__{
            workspace: String.t() | nil,
            project: String.t() | nil,
            topic: String.t() | nil,
            path: String.t() | nil,
            marker_path: String.t() | nil,
            created: boolean(),
            dry_run: boolean(),
            from: String.t() | nil,
            base: String.t() | nil,
            labels: [String.t()],
            description: String.t() | nil,
            members: [Member.t()],
            failures: [map()]
          }

    defstruct workspace: nil,
              project: nil,
              topic: nil,
              path: nil,
              marker_path: nil,
              created: false,
              dry_run: false,
              from: nil,
              base: nil,
              labels: [],
              description: nil,
              members: [],
              failures: []
  end

  defmodule Error do
    @moduledoc "A normalized Gitspace/CLI error for the creation dialog."

    @type t :: %__MODULE__{
            code: String.t(),
            message: String.t(),
            hint: String.t() | nil,
            details: map()
          }

    defstruct code: "error", message: "gitspace command failed", hint: nil, details: %{}
  end

  @typedoc "Gitspace CLI runner: `fn args, env, cwd -> {:ok, json_or_map} | {:error, reason}`."
  @type runner :: ([String.t()], map(), String.t() ->
                     {:ok, map() | String.t()} | {:error, term()})

  @typedoc "A creation request from the dialog/Control caller."
  @type spec :: %{
          required(:project) => String.t(),
          required(:topic) => String.t(),
          optional(:from) => String.t() | nil,
          optional(:base) => String.t() | nil,
          optional(:branch) => String.t() | nil,
          optional(:members) => [String.t()]
        }

  @doc """
  Lists Gitspace workspaces for the creation source picker via
  `gitspace workspace ls --json --all`.
  """
  @spec list_workspaces(keyword()) :: {:ok, [Source.t()]} | {:error, Error.t()}
  def list_workspaces(opts \\ []) when is_list(opts) do
    case run_command(["workspace", "ls", "--json", "--all"], opts) do
      {:ok, %{"workspaces" => workspaces}} when is_list(workspaces) ->
        {:ok, workspaces |> Enum.filter(&is_map/1) |> Enum.map(&normalize_workspace/1)}

      {:ok, %{workspaces: workspaces}} when is_list(workspaces) ->
        {:ok, workspaces |> Enum.filter(&is_map/1) |> Enum.map(&normalize_workspace/1)}

      {:ok, payload} ->
        {:error,
         error("error", "gitspace returned an unexpected workspace list", details: payload)}

      {:error, reason} ->
        {:error, normalize_error(reason)}
    end
  end

  @doc """
  Lists Gitspace projects (with their member repositories) via
  `gitspace project ls --json`.
  """
  @spec list_projects(keyword()) :: {:ok, [Project.t()]} | {:error, Error.t()}
  def list_projects(opts \\ []) when is_list(opts) do
    case run_command(["project", "ls", "--json"], opts) do
      {:ok, %{"projects" => projects}} when is_list(projects) ->
        {:ok, Enum.map(projects, &normalize_project/1)}

      {:ok, %{projects: projects}} when is_list(projects) ->
        {:ok, Enum.map(projects, &normalize_project/1)}

      {:ok, payload} ->
        {:error, error("error", "gitspace returned an unexpected project list", details: payload)}

      {:error, reason} ->
        {:error, normalize_error(reason)}
    end
  end

  @doc """
  Builds the `gitspace workspace new` argv for a spec.

  Options: `:dry_run` (adds `--dry-run`) and `:json` (default true; false
  drops `--json` for a display command).
  """
  @spec command(spec() | map() | keyword(), keyword()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def command(spec, opts \\ []) do
    spec = normalize_spec(spec)

    with :ok <- validate_spec(spec) do
      args =
        ["workspace", "new", "#{spec.project}@#{spec.topic}"] ++
          Enum.flat_map(spec.members, &["--own", &1]) ++
          optional_flag("--from", spec.from) ++
          optional_flag("--base", spec.base) ++
          optional_flag("--branch", spec.branch) ++
          if(Keyword.get(opts, :dry_run, false), do: ["--dry-run"], else: []) ++
          if(Keyword.get(opts, :json, true), do: ["--json"], else: [])

      {:ok, args}
    end
  end

  @doc """
  Shell-rendered command for the confirmation preview, without secrets.
  """
  @spec command_line(spec() | map() | keyword(), keyword()) :: String.t()
  def command_line(spec, opts \\ []) do
    case command(spec, Keyword.put_new(opts, :dry_run, false)) do
      {:ok, args} -> "gitspace " <> Enum.map_join(args, " ", &shell_quote/1)
      {:error, _error} -> "gitspace workspace new"
    end
  end

  @doc """
  Runs `gitspace workspace new ... --dry-run --json` and returns the
  planned workspace/member rows without writing anything.
  """
  @spec preview(spec() | map() | keyword(), keyword()) ::
          {:ok, Result.t()} | {:error, {:partial, Result.t(), Error.t()} | Error.t()}
  def preview(spec, opts \\ []) do
    run_workspace_new(spec, Keyword.put(opts, :dry_run, true))
  end

  @doc "Runs `gitspace workspace new ... --json` and creates the workspace."
  @spec create(spec() | map() | keyword(), keyword()) ::
          {:ok, Result.t()} | {:error, {:partial, Result.t(), Error.t()} | Error.t()}
  def create(spec, opts \\ []) do
    run_workspace_new(spec, Keyword.put(opts, :dry_run, false))
  end

  @doc """
  Builds the resolved workspace context from a successful `workspace new`
  result.

  The creation result is already a Gitspace JSON contract carrying the
  workspace identity and every member checkout. Reusing it lets a session
  start immediately after creation without a second `workspace manifest`
  probe (which older Gitspace CLIs do not implement yet).
  """
  @spec to_context(Result.t()) ::
          {:ok,
           %{
             workspace: Workspace.t(),
             sandboxes: [Sandbox.t()],
             source: :creation,
             env: %{}
           }}
          | {:error, Error.t()}
  def to_context(%Result{} = result) do
    with {:ok, root} <- context_root(result),
         {:ok, members} <- context_members(result) do
      root = Path.expand(root)
      normalized = Enum.map(members, &normalize_context_member(&1, root))
      sandboxes = Enum.map(normalized, &Sandbox.from_manifest_member/1)

      workspace =
        Workspace.new(
          name: result.workspace || Path.basename(root),
          project: result.project,
          topic: result.topic,
          root: root,
          marker_path: result.marker_path,
          labels: result.labels || [],
          description: result.description,
          members: normalized,
          shape: Workspace.shape_from_members(normalized),
          gitspace?: true
        )

      {:ok, %{workspace: workspace, sandboxes: sandboxes, source: :creation, env: %{}}}
    end
  end

  def to_context(_other),
    do: {:error, error("error", "workspace creation result is missing")}

  defp context_root(%Result{path: path}) when is_binary(path) and path != "", do: {:ok, path}

  defp context_root(%Result{workspace: name}) do
    {:error,
     error("error", "created workspace #{name || "(unnamed)"} has no path",
       hint: "check the Gitspace CLI response for the workspace path"
     )}
  end

  defp context_members(%Result{members: [_ | _] = members}) do
    if Enum.all?(members, &valid_context_member?/1) do
      {:ok, members}
    else
      {:error,
       error("error", "workspace creation result contains an invalid member",
         hint: "every member needs a path and a supported ownership"
       )}
    end
  end

  defp context_members(%Result{workspace: name}) do
    {:error, error("error", "created workspace #{name || "(unnamed)"} has no members")}
  end

  defp valid_context_member?(%Member{path: path, ownership: ownership}) do
    is_binary(path) and path != "" and Sandbox.valid_ownership?(ownership || "owned")
  end

  defp valid_context_member?(_other), do: false

  defp normalize_context_member(%Member{} = member, root) do
    path = Path.expand(member.path)
    ownership = member.ownership || "owned"
    name = member.name || member.repo || Path.basename(path)
    repo = member.repo || name

    %{
      name: name,
      repo: repo,
      remote_key: member.remote_key || repo,
      ownership: ownership,
      role: member.role,
      rel_path: if(ownership == "owned", do: Path.relative_to(path, root), else: nil),
      path: path,
      branch: member.branch,
      ref: member.ref || member.branch,
      base: nil,
      head_sha: member.head,
      detached: member.detached
    }
  end

  defp run_workspace_new(spec, opts) do
    dry_run? = Keyword.get(opts, :dry_run, false)

    with {:ok, args} <- command(spec, dry_run: dry_run?),
         result <- run_command(args, opts) do
      case result do
        {:ok, data} ->
          {:ok, normalize_result(data)}

        {:error, {:partial, data, %Error{} = error}} ->
          {:error, {:partial, normalize_result(data), error}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "The default Gitspace CLI runner with a bounded wait."
  @spec default_runner(pos_integer()) :: runner()
  def default_runner(timeout_ms \\ @gitspace_timeout_ms) do
    fn args, env, cwd ->
      case System.find_executable("gitspace") do
        nil ->
          {:error,
           error("unavailable", "gitspace CLI unavailable",
             hint: "install gitspace or add it to PATH"
           )}

        exe ->
          try do
            cmd_env =
              env
              |> Enum.filter(fn {key, value} -> is_binary(key) and is_binary(value) end)

            task =
              Task.async(fn ->
                System.cmd(exe, args,
                  cd: cwd,
                  env: cmd_env,
                  stderr_to_stdout: true
                )
              end)

            case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
              {:ok, {output, 0}} when is_binary(output) ->
                {:ok, output}

              {:ok, {output, status}} when is_binary(output) ->
                if json_envelope?(output) do
                  {:ok, output}
                else
                  {:error,
                   error("failed", "gitspace exited #{status}",
                     hint: output |> String.trim() |> String.slice(0, 300)
                   )}
                end

              {:ok, {_output, status}} ->
                {:error, error("failed", "gitspace exited #{status}")}

              nil ->
                {:error, error("timeout", "gitspace timed out")}

              {:exit, reason} ->
                {:error, error("unavailable", "gitspace crashed: #{inspect(reason)}")}
            end
          rescue
            exception ->
              {:error, error("unavailable", "gitspace failed: #{Exception.message(exception)}")}
          catch
            kind, reason ->
              {:error, error("unavailable", "gitspace failed: #{inspect({kind, reason})}")}
          end
      end
    end
  end

  defp run_command(args, opts) do
    runner =
      Keyword.get(opts, :runner) ||
        default_runner(Keyword.get(opts, :timeout, @gitspace_timeout_ms))

    env = Keyword.get(opts, :env, %{})
    cwd = Keyword.get(opts, :cwd) || File.cwd!()

    case runner.(args, env, cwd) do
      {:ok, payload} ->
        parse_payload(payload)

      {:error, reason} ->
        {:error, normalize_error(reason)}

      other ->
        {:error, error("error", "gitspace runner returned #{inspect(other)}")}
    end
  rescue
    exception ->
      {:error, error("error", "gitspace runner failed: #{Exception.message(exception)}")}
  catch
    kind, reason ->
      {:error, error("error", "gitspace runner failed: #{inspect({kind, reason})}")}
  end

  defp parse_payload(payload) when is_binary(payload) do
    case Jason.decode(payload) do
      {:ok, decoded} when is_map(decoded) ->
        parse_payload(decoded)

      {:ok, other} ->
        {:error, error("error", "gitspace returned non-object JSON", details: %{payload: other})}

      {:error, _reason} ->
        {:error,
         error("error", "gitspace returned invalid JSON", hint: String.slice(payload, 0, 300))}
    end
  end

  defp parse_payload(%{"ok" => true, "data" => data}), do: {:ok, data}
  defp parse_payload(%{ok: true, data: data}), do: {:ok, data}

  defp parse_payload(%{"ok" => false, "partial" => true, "data" => data, "error" => err}),
    do: {:error, {:partial, data, normalize_error(err)}}

  defp parse_payload(%{ok: false, partial: true, data: data, error: err}),
    do: {:error, {:partial, data, normalize_error(err)}}

  defp parse_payload(%{"ok" => false, "error" => err}), do: {:error, normalize_error(err)}
  defp parse_payload(%{ok: false, error: err}), do: {:error, normalize_error(err)}

  defp parse_payload(%{"ok" => false} = payload),
    do: {:error, error("error", "gitspace command failed", details: payload)}

  defp parse_payload(%{ok: false} = payload),
    do: {:error, error("error", "gitspace command failed", details: payload)}

  defp parse_payload(%{} = data), do: {:ok, data}
  defp parse_payload(other), do: {:error, error("error", "gitspace returned #{inspect(other)}")}

  defp normalize_spec(spec) when is_list(spec) do
    spec
    |> Map.new()
    |> normalize_spec()
  end

  defp normalize_spec(spec) when is_map(spec) do
    project = spec |> fetch(:project) |> trim_nil()
    topic = spec |> fetch(:topic) |> trim_nil()
    from = spec |> fetch(:from) |> trim_nil()
    base = spec |> fetch(:base) |> trim_nil()
    branch = spec |> fetch(:branch) |> trim_nil()

    members =
      spec
      |> fetch(:members)
      |> List.wrap()
      |> Enum.map(&trim_nil/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    %{project: project, topic: topic, from: from, base: base, branch: branch, members: members}
  end

  defp normalize_spec(_),
    do: %{project: nil, topic: nil, from: nil, base: nil, branch: nil, members: []}

  defp validate_spec(%{project: project}) when project in [nil, ""],
    do: {:error, error("usage", "project is required")}

  defp validate_spec(%{topic: topic}) when topic in [nil, ""],
    do: {:error, error("usage", "topic is required")}

  defp validate_spec(%{topic: topic} = spec) do
    if String.contains?(topic, "@") do
      {:error, error("usage", "topic must not contain @")}
    else
      validate_values(spec)
    end
  end

  defp validate_values(%{from: from, base: base, branch: branch, members: members}) do
    cond do
      members == [] ->
        {:error, error("usage", "select at least one member repository")}

      invalid_value?(from) ->
        {:error, error("usage", "from workspace contains invalid whitespace")}

      invalid_value?(base) ->
        {:error, error("usage", "base ref contains invalid whitespace")}

      invalid_value?(branch) ->
        {:error, error("usage", "branch name contains invalid whitespace")}

      true ->
        :ok
    end
  end

  defp invalid_value?(nil), do: false
  defp invalid_value?(value), do: String.contains?(value, ["\n", "\r", "\t"])

  defp optional_flag(_flag, nil), do: []
  defp optional_flag(_flag, ""), do: []
  defp optional_flag(flag, value), do: [flag, value]

  defp normalize_project(project) when is_map(project) do
    name = fetch(project, :name)
    refs = fetch(project, :repos) || []

    {repos, missing} =
      refs
      |> List.wrap()
      |> Enum.reduce({[], []}, fn ref, {present, absent} ->
        if is_map(ref) do
          slug = fetch(ref, :slug) || fetch(ref, :remote_key)
          missing? = fetch(ref, :missing) == true

          cond do
            is_binary(slug) and slug != "" and missing? ->
              {present, absent ++ [slug]}

            is_binary(slug) and slug != "" ->
              {present ++ [slug], absent}

            true ->
              {present, absent}
          end
        else
          {present, absent}
        end
      end)

    %Project{
      name: name,
      path: fetch(project, :path),
      description: fetch(project, :description),
      branch_template: fetch(project, :branch_template),
      default_ref: fetch(project, :default_ref),
      repos: Enum.uniq(repos),
      missing_repos: Enum.uniq(missing),
      workspaces: normalize_count(fetch(project, :workspaces))
    }
  end

  defp normalize_project(_), do: %Project{}

  defp normalize_workspace(workspace) when is_map(workspace) do
    name = fetch(workspace, :name)
    {split_project, split_topic} = split_name(name)

    members =
      workspace
      |> fetch(:member_details)
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(&normalize_member/1)

    %Source{
      name: name,
      project: fetch(workspace, :project) || split_project,
      topic: fetch(workspace, :topic) || split_topic,
      path: fetch(workspace, :path),
      labels: normalize_labels(fetch(workspace, :labels)),
      members: members
    }
  end

  defp normalize_workspace(_), do: %Source{}

  defp split_name(name) when is_binary(name) do
    case String.split(name, "@", parts: 2) do
      [project, topic] when project != "" and topic != "" -> {project, topic}
      _ -> {nil, name}
    end
  end

  defp split_name(_), do: {nil, nil}

  defp normalize_result(data) when is_map(data) do
    failures =
      (fetch(data, :failures) || [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)

    %Result{
      workspace: fetch(data, :workspace),
      project: fetch(data, :project),
      topic: fetch(data, :topic),
      path: fetch(data, :path),
      marker_path: fetch(data, :marker_path),
      created: fetch(data, :created) == true,
      dry_run: fetch(data, :dry_run) == true,
      from: fetch(data, :from),
      base: fetch(data, :base),
      labels: normalize_labels(fetch(data, :labels)),
      description: fetch(data, :description),
      members:
        data
        |> fetch(:members)
        |> List.wrap()
        |> Enum.filter(&is_map/1)
        |> Enum.map(&normalize_member/1),
      failures: failures
    }
  end

  defp normalize_result(_data), do: %Result{}

  defp normalize_member(member) do
    %Member{
      repo: fetch(member, :repo),
      # `remote_key` is the repository identity; gitspace used to spell it
      # `remote`, which reads like a URL. Accept both until no old gitspace
      # is in play.
      remote_key: fetch(member, :remote_key) || fetch(member, :remote),
      name: fetch(member, :name),
      ownership: fetch(member, :ownership),
      branch: fetch(member, :branch),
      detached: fetch(member, :detached) == true,
      ref: fetch(member, :ref),
      head: fetch(member, :head) || fetch(member, :head_sha),
      role: fetch(member, :role),
      action: fetch(member, :action),
      path: fetch(member, :path)
    }
  end

  defp normalize_labels(labels) when is_list(labels), do: Enum.map(labels, &to_string/1)
  defp normalize_labels(_), do: []

  defp normalize_count(count) when is_integer(count) and count >= 0, do: count
  defp normalize_count(_), do: 0

  defp normalize_error(%Error{} = error), do: error

  defp normalize_error(%{} = error) do
    %Error{
      code: string_value(fetch(error, :code)) || "error",
      message: string_value(fetch(error, :message)) || "gitspace command failed",
      hint: non_empty_string(fetch(error, :hint)),
      details: normalize_map(fetch(error, :details))
    }
  end

  defp normalize_error(reason) when is_binary(reason), do: error("error", reason)

  defp normalize_error(:gitspace_unavailable),
    do: error("unavailable", "gitspace CLI unavailable")

  defp normalize_error(:gitspace_timeout), do: error("timeout", "gitspace timed out")

  defp normalize_error({:gitspace_failed, status}),
    do: error("failed", "gitspace exited #{status}")

  defp normalize_error(reason) do
    error("error", "gitspace command failed: #{inspect(reason)}")
  end

  defp error(code, message, opts \\ []) do
    %Error{
      code: code,
      message: message,
      hint: Keyword.get(opts, :hint),
      details: normalize_map(Keyword.get(opts, :details, %{}))
    }
  end

  defp normalize_map(map) when is_map(map), do: map
  defp normalize_map(_), do: %{}

  defp fetch(map, key) when is_map(map) do
    cond do
      Map.has_key?(map, key) -> Map.get(map, key)
      Map.has_key?(map, Atom.to_string(key)) -> Map.get(map, Atom.to_string(key))
      true -> nil
    end
  end

  defp fetch(list, key) when is_list(list), do: Keyword.get(list, key)
  defp fetch(_, _), do: nil

  defp trim_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_nil(_), do: nil

  defp string_value(value) when is_binary(value), do: value
  defp string_value(value) when is_atom(value) and not is_nil(value), do: Atom.to_string(value)
  defp string_value(_), do: nil

  defp non_empty_string(value) when is_binary(value) and value != "", do: value
  defp non_empty_string(_), do: nil

  defp json_envelope?(output) do
    case Jason.decode(output) do
      {:ok, %{} = decoded} -> Map.has_key?(decoded, "ok") or Map.has_key?(decoded, :ok)
      _ -> false
    end
  end

  defp shell_quote(arg) do
    if arg != "" and Regex.match?(~r/^[A-Za-z0-9_@.\/:=+-]+$/, arg) do
      arg
    else
      "'" <> String.replace(to_string(arg), "'", "'\\''") <> "'"
    end
  end
end
