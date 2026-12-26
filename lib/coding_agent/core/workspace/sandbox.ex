# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Sandbox do
  @moduledoc """
  One member checkout inside a workspace binding (ADR 049/050).

  A sandbox is the repo-level unit: root, git directories, ownership/role,
  branch/ref/base, policy/profile and — in the later phase-04 steps — its own
  scratch and checkpoints. The process-confinement abstraction stays in
  `CodingAgent.Core.Sandbox`; this struct is the workspace-member record that
  a confinement profile is built for.

  `from_root/1` is the single-sandbox compatibility bridge for a legacy
  session root. Git metadata is resolved from the filesystem (`.git` file or
  directory and `commondir`), never by invoking git; branch/ref/base/head
  remain nil until a Gitspace manifest supplies them (phase 03/04 step 3).
  """

  alias CodingAgent.Core.Repo

  @ownership ~w(owned borrowed)

  @typedoc "One member checkout in a binding."
  @type t :: %__MODULE__{
          id: String.t() | nil,
          repo: String.t() | nil,
          member: String.t() | nil,
          name: String.t() | nil,
          remote_key: String.t() | nil,
          root: String.t() | nil,
          ownership: String.t(),
          role: String.t() | nil,
          branch: String.t() | nil,
          ref: String.t() | nil,
          base: String.t() | nil,
          head_sha: String.t() | nil,
          git_dir: String.t() | nil,
          git_common_dir: String.t() | nil,
          profile: term(),
          policy: CodingAgent.Core.Permissions.t() | nil,
          base_policy: CodingAgent.Core.Permissions.t() | nil,
          scratch: String.t() | nil,
          checkpoints: [CodingAgent.Core.Checkpoint.t()]
        }

  defstruct id: nil,
            repo: nil,
            member: nil,
            name: nil,
            remote_key: nil,
            root: nil,
            ownership: "owned",
            role: nil,
            branch: nil,
            ref: nil,
            base: nil,
            head_sha: nil,
            git_dir: nil,
            git_common_dir: nil,
            profile: nil,
            policy: nil,
            base_policy: nil,
            scratch: nil,
            checkpoints: []

  @doc "Builds a sandbox from keyword/map options."
  @spec new(keyword() | map()) :: t()
  def new(opts) do
    opts = Map.new(opts)
    root = expand_root(Map.get(opts, :root))
    supplied_git_dir = Map.get(opts, :git_dir)
    supplied_git_common_dir = Map.get(opts, :git_common_dir)

    {resolved_git_dir, resolved_git_common_dir} =
      if is_binary(supplied_git_dir) and is_binary(supplied_git_common_dir) do
        {nil, nil}
      else
        git_metadata(root)
      end

    build(
      opts,
      supplied_git_dir || resolved_git_dir,
      supplied_git_common_dir || resolved_git_common_dir
    )
  end

  # Builds the struct from already-resolved fields. `new/1` resolves the
  # checkout metadata from disk; `from_map/1` only heals a persisted shape
  # and must not re-read the filesystem or overwrite the recorded git dirs.
  defp build(fields, git_dir, git_common_dir) do
    %__MODULE__{
      id: Map.get(fields, :id),
      repo: Map.get(fields, :repo),
      member: Map.get(fields, :member),
      name: Map.get(fields, :name),
      remote_key: Map.get(fields, :remote_key) || Map.get(fields, :remote),
      root: expand_root(Map.get(fields, :root)),
      ownership: Map.get(fields, :ownership) || "owned",
      role: Map.get(fields, :role),
      branch: Map.get(fields, :branch),
      ref: Map.get(fields, :ref),
      base: Map.get(fields, :base),
      head_sha: Map.get(fields, :head_sha),
      git_dir: git_dir,
      git_common_dir: git_common_dir,
      profile: Map.get(fields, :profile),
      policy: Map.get(fields, :policy),
      base_policy: Map.get(fields, :base_policy),
      scratch: Map.get(fields, :scratch),
      checkpoints: List.wrap(Map.get(fields, :checkpoints))
    }
  end

  @doc """
  The single-sandbox compatibility sandbox for a legacy session root.

  `id` defaults to `"local"`; the repo/member/name all default to the root's
  basename. `profile`, `policy`, `scratch` and `checkpoints` may be filled
  later by the session or a manifest.
  """
  @spec from_root(String.t() | nil, keyword()) :: t()
  def from_root(root, opts \\ [])

  def from_root(nil, _opts), do: %__MODULE__{}

  def from_root(root, opts) when is_binary(root) do
    root = Path.expand(root)
    repo = Keyword.get(opts, :repo) || basename(root)

    new(
      Keyword.merge(
        [
          id: "local",
          repo: repo,
          member: repo,
          name: repo,
          # no remote_key: a legacy single-directory root has no identity
          # beyond its path, and a made-up one would collide across checkouts.
          root: root,
          ownership: "owned"
        ],
        opts
      )
    )
  end

  @doc """
  Builds a sandbox from one Gitspace manifest member (phase 03 shape).
  Accepts string-keyed JSON maps or atom-keyed maps.
  """
  @spec from_manifest_member(map(), keyword()) :: t()
  def from_manifest_member(member, opts \\ []) when is_map(member) do
    get = fn key ->
      Map.get(member, key) || Map.get(member, Atom.to_string(key))
    end

    name = get.(:name)
    root = get.(:path)

    new(
      Keyword.merge(
        [
          id: get.(:id) || name,
          repo: get.(:repo),
          member: get.(:member) || name,
          name: name,
          # Gitspace's member field: the repository IDENTITY
          # ("github.com/jansenm/gitspace"), not a URL and not the local
          # name. Grants and the prompt key on it, so a fork (a new topic
          # over the same repos) needs no re-approval.
          remote_key: get.(:remote_key) || get.(:remote),
          root: root,
          ownership: get.(:ownership) || "owned",
          role: get.(:role),
          branch: get.(:branch),
          ref: get.(:ref),
          base: get.(:base),
          head_sha: get.(:head_sha),
          git_dir: get.(:git_dir),
          git_common_dir: get.(:git_common_dir)
        ],
        opts
      )
    )
  end

  @doc """
  Heals a persisted/map shape into a sandbox struct (defaults filled). The
  recorded `git_dir`/`git_common_dir` are kept as-is: healing is a pure
  data operation and never touches the checkout on disk.
  """
  @spec from_map(t() | map() | nil) :: t()
  def from_map(nil), do: %__MODULE__{}

  def from_map(%__MODULE__{} = sandbox) do
    fields =
      sandbox
      |> Map.from_struct()
      |> Map.take(Map.keys(%__MODULE__{}))

    build(fields, Map.get(fields, :git_dir), Map.get(fields, :git_common_dir))
  end

  def from_map(sandbox) when is_map(sandbox) do
    fields = Map.take(sandbox, Map.keys(%__MODULE__{}) -- [:__struct__])
    build(fields, Map.get(fields, :git_dir), Map.get(fields, :git_common_dir))
  end

  @doc "Whether the sandbox ownership is one the model knows."
  @spec valid_ownership?(term()) :: boolean()
  def valid_ownership?(ownership), do: ownership in @ownership

  @doc """
  The identifiers a tool call's `repo` argument may name (id, repo,
  member, name, deduplicated).
  """
  @spec target_names(t() | nil) :: [String.t()]
  def target_names(nil), do: []

  def target_names(%__MODULE__{} = sandbox) do
    [sandbox.id, sandbox.repo, sandbox.member, sandbox.name]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  @doc "Whether `repo` names this sandbox."
  @spec matches_repo?(t() | nil, term()) :: boolean()
  def matches_repo?(sandbox, repo) when is_binary(repo), do: repo in target_names(sandbox)
  def matches_repo?(_sandbox, _repo), do: false

  @doc "The canonical human/model-facing label for a sandbox."
  @spec label(t() | map() | nil) :: String.t()
  def label(nil), do: "unknown"
  def label(path) when is_binary(path), do: Path.basename(path)

  def label(%__MODULE__{} = sandbox) do
    sandbox.name || sandbox.member || sandbox.repo || sandbox.id || "sandbox"
  end

  def label(%{} = sandbox) do
    Map.get(sandbox, :name) || Map.get(sandbox, :member) || Map.get(sandbox, :repo) ||
      Map.get(sandbox, :id) || "sandbox"
  end

  @doc """
  Whether the sandbox policy makes the checkout read-only for the agent:
  borrowed member checkouts, research/detached sessions and role/config
  checkouts are never written by the agent.
  """
  @spec read_only?(t() | nil) :: boolean()
  def read_only?(nil), do: false

  def read_only?(%__MODULE__{ownership: ownership, role: role}) do
    ownership != "owned" or role in ~w(research detached config role hooks tasks)
  end

  @doc "The mount schema stored in the sandbox profile (empty when absent)."
  @spec mounts(t() | nil) :: CodingAgent.Core.Sandbox.Mounts.t()
  def mounts(nil), do: CodingAgent.Core.Sandbox.Mounts.empty()

  def mounts(%__MODULE__{profile: %{mounts: %{} = mounts}}), do: mounts
  def mounts(%__MODULE__{profile: %{mounts: nil}}), do: CodingAgent.Core.Sandbox.Mounts.empty()
  def mounts(%__MODULE__{}), do: CodingAgent.Core.Sandbox.Mounts.empty()

  @doc """
  The network policy stored in the sandbox profile (`:off` when absent).

  The profile carries it from the session's config snapshot, so every tool
  that builds a sandbox profile for this sandbox reads the same answer.
  """
  @spec network(t() | nil) :: CodingAgent.Core.Sandbox.Network.policy()
  def network(nil), do: CodingAgent.Core.Sandbox.Network.default()

  def network(%__MODULE__{profile: %{network: policy}}),
    do: CodingAgent.Core.Sandbox.Network.normalize(policy)

  def network(%__MODULE__{}), do: CodingAgent.Core.Sandbox.Network.default()

  @doc """
  The repository's identity (`github.com/jansenm/gitspace`), `nil` for a
  root without a remote.

  A network grant is recorded against this, never against a path, so it
  holds in every topic, branch and worktree of the repository.
  """
  @spec remote_key(t() | nil) :: String.t() | nil
  def remote_key(nil), do: nil

  def remote_key(%__MODULE__{remote_key: key}) when is_binary(key) and key != "", do: key
  def remote_key(%__MODULE__{}), do: nil

  @doc "A compact policy description for the approval dialog."
  @spec policy_short(t() | nil) :: String.t()
  def policy_short(nil), do: "read-only"

  def policy_short(%__MODULE__{} = sandbox) do
    if read_only?(sandbox) or shell_mode(sandbox) == :ro do
      "read-only"
    else
      "writable"
    end
  end

  @doc "A short policy description for prompts, approvals and the sidebar."
  @spec policy_summary(t() | nil) :: String.t()
  def policy_summary(nil), do: "read-only"

  def policy_summary(%__MODULE__{} = sandbox) do
    if read_only?(sandbox) do
      "read-only (shell ro)"
    else
      mode = shell_mode(sandbox)

      if mode == :ro do
        "read-only (shell ro)"
      else
        "writable worktree (shell #{mode})"
      end
    end
  end

  @doc "A plain-data summary mirrored into the UI (no policy tables copied)."
  @spec summary(t() | nil) :: map() | nil
  def summary(nil), do: nil

  def summary(%__MODULE__{} = sandbox) do
    %{
      id: sandbox.id,
      repo: label(sandbox),
      path: root(sandbox),
      branch: sandbox.branch,
      base: sandbox.base,
      ownership: sandbox.ownership,
      role: sandbox.role,
      policy: policy_summary(sandbox),
      policy_short: policy_short(sandbox),
      read_only: read_only?(sandbox)
    }
  end

  @doc "The effective shell mode of a sandbox."
  @spec shell_mode(t() | nil) :: CodingAgent.Core.Permissions.shell_mode()
  def shell_mode(nil), do: :rw

  def shell_mode(%__MODULE__{} = sandbox) do
    if read_only?(sandbox) do
      :ro
    else
      case sandbox.profile do
        %{shell_mode: mode} when mode in [:rw, :ro] ->
          mode

        _ ->
          if sandbox.policy,
            do: CodingAgent.Core.Permissions.shell_mode(sandbox.policy),
            else: :rw
      end
    end
  end

  @doc "The sandbox's filesystem root, expanded."
  @spec root(t() | String.t() | nil) :: String.t() | nil
  def root(%__MODULE__{root: root}), do: expand_root(root)
  def root(root) when is_binary(root), do: Path.expand(root)
  def root(nil), do: nil

  defp expand_root(nil), do: nil
  defp expand_root(root) when is_binary(root), do: Path.expand(root)
  defp expand_root(root), do: root

  defp basename(root) do
    case Path.basename(root) do
      "" -> root
      name -> name
    end
  end

  # Resolve `.git` / `commondir` from the checkout without invoking git. A
  # legacy session root may be a subdirectory of the checkout; `Repo.root/1`
  # walks up to the git root just like the Bwrap bind does.
  defp git_metadata(nil), do: {nil, nil}

  defp git_metadata(root) do
    case Repo.root(root) do
      nil ->
        {nil, nil}

      git_root ->
        dot_git = Path.join(git_root, ".git")

        cond do
          File.dir?(dot_git) ->
            git_dir = Path.expand(dot_git)
            {git_dir, common_dir(git_dir) || git_dir}

          File.regular?(dot_git) ->
            case gitfile_target(dot_git) do
              nil -> {nil, nil}
              git_dir -> {git_dir, common_dir(git_dir) || git_dir}
            end

          true ->
            {nil, nil}
        end
    end
  end

  defp gitfile_target(path) do
    with {:ok, body} <- File.read(path),
         [_, raw] <- Regex.run(~r/^gitdir:\s*(.+)$/m, body) do
      case String.trim(raw) do
        "" -> nil
        target -> Path.expand(target, Path.dirname(path))
      end
    else
      _ -> nil
    end
  end

  defp common_dir(git_dir) do
    case File.read(Path.join(git_dir, "commondir")) do
      {:ok, body} ->
        case String.trim(body) do
          "" -> nil
          raw -> Path.expand(raw, git_dir)
        end

      _ ->
        nil
    end
  end
end
