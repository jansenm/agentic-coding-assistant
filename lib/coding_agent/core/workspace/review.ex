# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Review do
  @moduledoc """
  Read-only per-sandbox review snapshot for one session (phase 05).

  For every sandbox of the active binding this collects the live git
  worktree state — changed/untracked files, a unified diff against HEAD,
  insertion/deletion counts — together with the sandbox metadata and its
  checkpoint stack. The UI renders that as one grouped, scrollable view;
  nothing here writes the worktree, the index or the git refs.

  Git runs through the same confinement profile as the git tool, but with
  `root_ro` and without `change_vcs` / network; `GIT_OPTIONAL_LOCKS=0`
  keeps `git status` from refreshing the index behind the human's back.
  A sandbox that is not a git worktree (or a missing root) is reported as
  a per-sandbox error instead of failing the whole snapshot.
  """

  alias CodingAgent.Core.Exec
  alias CodingAgent.Core.Session.{State, ToolRunner}
  alias CodingAgent.Core.Tools.Git
  alias CodingAgent.Core.Workspace
  alias CodingAgent.Core.Workspace.Sandbox, as: MemberSandbox

  @git_timeout_secs 10
  @max_status_bytes 1_048_576

  defmodule Change do
    @moduledoc "One `git status --porcelain=v1 -z` entry."

    @type t :: %__MODULE__{
            path: String.t(),
            old_path: String.t() | nil,
            status: String.t(),
            staged?: boolean(),
            unstaged?: boolean(),
            untracked?: boolean()
          }

    defstruct [
      :path,
      :old_path,
      :status,
      staged?: false,
      unstaged?: false,
      untracked?: false
    ]
  end

  defmodule Sandbox do
    @moduledoc "One sandbox section of the review snapshot."

    @type t :: %__MODULE__{
            id: String.t() | nil,
            label: String.t(),
            repo: String.t() | nil,
            member: String.t() | nil,
            name: String.t() | nil,
            root: String.t() | nil,
            branch: String.t() | nil,
            ref: String.t() | nil,
            base: String.t() | nil,
            head_sha: String.t() | nil,
            ownership: String.t() | nil,
            role: String.t() | nil,
            read_only: boolean(),
            policy_short: String.t() | nil,
            checkpoint_count: non_neg_integer(),
            last_checkpoint_at: integer() | nil,
            changes: [CodingAgent.Core.Workspace.Review.Change.t()],
            changed_files: non_neg_integer(),
            insertions: non_neg_integer(),
            deletions: non_neg_integer(),
            diff: String.t(),
            diff_truncated?: boolean(),
            error: String.t() | nil
          }

    defstruct [
      :id,
      :label,
      :repo,
      :member,
      :name,
      :root,
      :branch,
      :ref,
      :base,
      :head_sha,
      :ownership,
      :role,
      :read_only,
      :policy_short,
      checkpoint_count: 0,
      last_checkpoint_at: nil,
      changes: [],
      changed_files: 0,
      insertions: 0,
      deletions: 0,
      diff: "",
      diff_truncated?: false,
      error: nil
    ]
  end

  defmodule Snapshot do
    @moduledoc "A review of all sandboxes in a session's active binding."

    @type t :: %__MODULE__{
            session_id: String.t() | nil,
            workspace_name: String.t() | nil,
            project: String.t() | nil,
            topic: String.t() | nil,
            workspace_root: String.t() | nil,
            generated_at: integer(),
            sandboxes: [CodingAgent.Core.Workspace.Review.Sandbox.t()]
          }

    defstruct [
      :session_id,
      :workspace_name,
      :project,
      :topic,
      :workspace_root,
      generated_at: 0,
      sandboxes: []
    ]
  end

  @doc """
  Builds the per-sandbox review for `state`.

  Options: `:timeout` (seconds per git call, default #{@git_timeout_secs}).
  """
  @spec snapshot(State.t(), keyword()) :: Snapshot.t()
  def snapshot(%State{} = state, opts \\ []) do
    workspace = State.workspace(state) || Workspace.from_root(State.root(state))

    %Snapshot{
      session_id: state.id,
      workspace_name: workspace.name,
      project: workspace.project,
      topic: workspace.topic,
      workspace_root: Workspace.root(workspace) || State.root(state),
      generated_at: System.system_time(:millisecond),
      sandboxes: Enum.map(State.sandboxes(state), &review_sandbox(state, &1, opts))
    }
  end

  defp review_sandbox(state, sandbox, opts) do
    checkpoints = List.wrap(sandbox.checkpoints)
    last = List.last(checkpoints)

    base = %Sandbox{
      id: sandbox.id,
      label: MemberSandbox.label(sandbox),
      repo: sandbox.repo || MemberSandbox.label(sandbox),
      member: sandbox.member,
      name: sandbox.name,
      root: MemberSandbox.root(sandbox),
      branch: sandbox.branch,
      ref: sandbox.ref,
      base: sandbox.base,
      head_sha: sandbox.head_sha,
      ownership: sandbox.ownership,
      role: sandbox.role,
      read_only: MemberSandbox.read_only?(sandbox),
      policy_short: MemberSandbox.policy_short(sandbox),
      checkpoint_count: length(checkpoints),
      last_checkpoint_at: last && Map.get(last, :at)
    }

    root = MemberSandbox.root(sandbox)

    cond do
      not is_binary(root) or root == "" ->
        %{base | error: "sandbox root is not set"}

      not File.dir?(root) ->
        %{base | error: "root not found: #{root}"}

      true ->
        inspect_git(base, state, sandbox, root, opts)
    end
  end

  defp inspect_git(base, state, sandbox, root, opts) do
    scope = ToolRunner.scope_for_sandbox(state, sandbox)
    profile = review_profile(scope)
    timeout = Keyword.get(opts, :timeout, @git_timeout_secs)

    case git(profile, root, ["rev-parse", "--is-inside-work-tree"], timeout, false) do
      {:ok, output} ->
        if String.trim(output) == "true" do
          inspect_tree(base, profile, root, timeout)
        else
          %{base | error: "not a git work tree"}
        end

      {:error, {:exit, _status, _output}} ->
        %{base | error: "not a git work tree"}

      {:error, reason} ->
        %{base | error: git_error_text(reason)}
    end
  end

  defp inspect_tree(base, profile, root, timeout) do
    case git(
           profile,
           root,
           ["status", "--porcelain=v1", "-z", "--untracked-files=all"],
           timeout,
           false
         ) do
      {:ok, status_output} ->
        changes = parse_status(status_output)

        case diff_text(profile, root, timeout) do
          {:ok, diff} ->
            {insertions, deletions} = diff_counts(diff)

            %{
              base
              | changes: changes,
                changed_files: length(changes),
                insertions: insertions,
                deletions: deletions,
                diff: diff,
                diff_truncated?: truncated_diff?(diff)
            }

          {:error, reason} ->
            %{
              base
              | changes: changes,
                changed_files: length(changes),
                error: "diff failed: " <> git_error_text(reason)
            }
        end

      {:error, reason} ->
        %{base | error: git_error_text(reason)}
    end
  end

  defp review_profile(scope) do
    scope
    |> Git.profile(%{})
    |> Map.merge(%{network: false, change_vcs: false, root_ro: true})
  end

  defp git(profile, cwd, args, timeout, truncate?) do
    opts =
      [
        env: Exec.agent_env() ++ [{"GIT_OPTIONAL_LOCKS", "0"}],
        truncate: truncate?,
        label: nil
      ]
      |> then(fn opts ->
        if truncate?, do: opts, else: Keyword.put(opts, :max_output, @max_status_bytes)
      end)

    case Exec.run({:exec, "git", args}, cwd, timeout, profile, opts) do
      {:ok, output, 0} -> {:ok, output}
      {:ok, output, status} -> {:error, {:exit, status, output}}
      {:timeout, partial} -> {:error, {:timeout, partial}}
      {:stopped, partial} -> {:error, {:stopped, partial}}
      {:raw_too_large, size} -> {:error, {:too_large, size}}
      {:sandbox_error, reason} -> {:error, {:sandbox, reason}}
      {:error, reason} -> {:error, {:exec, reason}}
    end
  end

  defp diff_text(profile, root, timeout) do
    args = ["diff", "--no-ext-diff", "--no-color", "--unified=3"]

    case git(profile, root, ["rev-parse", "--verify", "--quiet", "HEAD"], timeout, false) do
      {:ok, _head} ->
        git(profile, root, args ++ ["HEAD", "--"], timeout, true)

      {:error, {:exit, _status, _output}} ->
        diff_without_head(profile, root, args, timeout)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp diff_without_head(profile, root, args, timeout) do
    with {:ok, cached} <- git(profile, root, args ++ ["--cached", "--"], timeout, true),
         {:ok, unstaged} <- git(profile, root, args ++ ["--"], timeout, true) do
      combined =
        [String.trim_trailing(cached), String.trim_trailing(unstaged)]
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n")

      {:ok, combined}
    end
  end

  defp parse_status(output) when is_binary(output) do
    output
    |> String.split("\0", trim: true)
    |> parse_status_entries()
  end

  defp parse_status_entries([]), do: []

  defp parse_status_entries([<<x::binary-size(1), y::binary-size(1), " ", path::binary>> | rest]) do
    if x in ["R", "C"] or y in ["R", "C"] do
      case rest do
        [old_path | tail] -> [change(x, y, path, old_path) | parse_status_entries(tail)]
        [] -> [change(x, y, path, nil)]
      end
    else
      [change(x, y, path, nil) | parse_status_entries(rest)]
    end
  end

  defp parse_status_entries([_other | rest]), do: parse_status_entries(rest)

  defp change(x, y, path, old_path) do
    untracked? = x == "?" and y == "?"

    status =
      cond do
        untracked? -> "??"
        String.trim(x <> y) == "" -> "M"
        true -> String.trim(x <> y)
      end

    %Change{
      path: path,
      old_path: old_path,
      status: status,
      staged?: x not in [" ", "?"],
      unstaged?: y not in [" ", "?"],
      untracked?: untracked?
    }
  end

  defp diff_counts(diff) do
    diff
    |> String.split("\n")
    |> Enum.reduce({0, 0}, fn line, {insertions, deletions} ->
      cond do
        String.starts_with?(line, "+++") or String.starts_with?(line, "---") ->
          {insertions, deletions}

        String.starts_with?(line, "+") ->
          {insertions + 1, deletions}

        String.starts_with?(line, "-") ->
          {insertions, deletions + 1}

        true ->
          {insertions, deletions}
      end
    end)
  end

  defp truncated_diff?(diff), do: String.contains?(diff, "[... output truncated:")

  defp git_error_text({:exit, status, output}) do
    case output |> String.trim() |> String.slice(0, 120) do
      "" -> "git exited #{status}"
      text -> text
    end
  end

  defp git_error_text({:timeout, _partial}), do: "git timed out"
  defp git_error_text({:stopped, _partial}), do: "git stopped"
  defp git_error_text({:too_large, size}), do: "git output too large (#{size} bytes)"
  defp git_error_text({:sandbox, reason}), do: "cannot confine git: #{inspect(reason)}"

  defp git_error_text({:exec, reason}) when is_atom(reason) do
    "cannot run git: #{:file.format_error(reason)}"
  end

  defp git_error_text({:exec, reason}), do: "cannot run git: #{inspect(reason)}"
end
