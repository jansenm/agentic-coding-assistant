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
          scratch: String.t() | nil,
          checkpoints: [CodingAgent.Core.Checkpoint.t()]
        }

  defstruct id: nil,
            repo: nil,
            member: nil,
            name: nil,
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
            scratch: nil,
            checkpoints: []

  @doc "Builds a sandbox from keyword/map options."
  @spec new(keyword() | map()) :: t()
  def new(opts) do
    opts = Map.new(opts)
    root = expand_root(Map.get(opts, :root))
    {git_dir, git_common_dir} = git_metadata(root)

    %__MODULE__{
      id: Map.get(opts, :id),
      repo: Map.get(opts, :repo),
      member: Map.get(opts, :member),
      name: Map.get(opts, :name),
      root: root,
      ownership: Map.get(opts, :ownership) || "owned",
      role: Map.get(opts, :role),
      branch: Map.get(opts, :branch),
      ref: Map.get(opts, :ref),
      base: Map.get(opts, :base),
      head_sha: Map.get(opts, :head_sha),
      git_dir: Map.get(opts, :git_dir) || git_dir,
      git_common_dir: Map.get(opts, :git_common_dir) || git_common_dir,
      profile: Map.get(opts, :profile),
      policy: Map.get(opts, :policy),
      scratch: Map.get(opts, :scratch),
      checkpoints: List.wrap(Map.get(opts, :checkpoints))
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

  @doc "Heals a persisted/map shape into a sandbox struct (defaults filled)."
  @spec from_map(t() | map() | nil) :: t()
  def from_map(nil), do: %__MODULE__{}

  def from_map(%__MODULE__{} = sandbox) do
    sandbox
    |> Map.from_struct()
    |> Map.take(Map.keys(%__MODULE__{}))
    |> new()
  end

  def from_map(sandbox) when is_map(sandbox) do
    sandbox
    |> Map.take(Map.keys(%__MODULE__{}) -- [:__struct__])
    |> new()
  end

  @doc "Whether the sandbox ownership is one the model knows."
  @spec valid_ownership?(term()) :: boolean()
  def valid_ownership?(ownership), do: ownership in @ownership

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
