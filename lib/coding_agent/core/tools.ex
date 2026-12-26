# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Tools do
  @moduledoc """
  Tool registry (slice 2a): the tools a session may use, as plain data.

  Per ADR 007 and the roadmap policy layer, a tool definition carries a
  `scope` alongside its name/description/schema. The permission gate
  governs state-changing tools (slice 2b); since ADR 030 the sandbox
  profile is what confines what every tool can reach.

  Tools are plain `ReqLLM.Tool` structs (req_llm streams, validates and
  schema-encodes them); this module only owns their construction and
  the tool registry.

  ADR 030: the **sandbox profile** is the one boundary. The native file
  tools run as confined processes (`Tools.FileExec`); `shell`/`git` and
  the `grep`/`glob` delegations run through `Core.Exec` under the same
  profile abstraction. `Tools.in_scope?/2` remains as a *discovery*
  filter (re-checking an engine's returned paths) — no tool relies on it
  for enforcement any more.
  """

  alias CodingAgent.Core.Tools.Compact
  alias CodingAgent.Core.Tools.DeleteFile
  alias CodingAgent.Core.Tools.Edit
  alias CodingAgent.Core.Tools.Git
  alias CodingAgent.Core.Tools.Glob
  alias CodingAgent.Core.Tools.Grep
  alias CodingAgent.Core.Tools.Handoff
  alias CodingAgent.Core.Tools.ListDir
  alias CodingAgent.Core.Tools.MoveFile
  alias CodingAgent.Core.Tools.MoveRegion
  alias CodingAgent.Core.Tools.ReadFile
  alias CodingAgent.Core.Tools.Question
  alias CodingAgent.Core.Tools.Shell
  alias CodingAgent.Core.Tools.Task
  alias CodingAgent.Core.Tools.TodoWrite
  alias CodingAgent.Core.Tools.WebFetch
  alias CodingAgent.Core.Tools.WriteFile
  alias CodingAgent.Core.Workspace.Sandbox

  @typedoc """
  A tool scope: the root directory the tool may operate in, the resolved
  mount schema, and the owning session id (ADR 022 — the id lets a
  confined tool bind a session-persistent scratch over `/tmp`; absent
  when there is no session).
  """
  @type scope :: %{
          required(:root) => String.t(),
          optional(:workspace_root) => String.t() | nil,
          optional(:workspace) => CodingAgent.Core.Workspace.t() | nil,
          optional(:sandboxes) => [Sandbox.t()],
          optional(:sandbox_id) => String.t() | nil,
          optional(:repo) => String.t() | nil,
          optional(:ownership) => String.t() | nil,
          optional(:role) => String.t() | nil,
          optional(:sandbox) => Sandbox.t() | nil,
          optional(:policy) => CodingAgent.Core.Permissions.t() | nil,
          optional(:mounts) => CodingAgent.Core.Sandbox.Mounts.t(),
          optional(:env) => %{String.t() => String.t()},
          optional(:sandbox_envs) => %{String.t() => %{String.t() => String.t()}},
          optional(:session_id) => String.t() | nil,
          optional(:scratch) => String.t() | nil,
          optional(:shell_mode) => CodingAgent.Core.Permissions.shell_mode(),
          optional(:depth) => non_neg_integer(),
          optional(:subagents) => [%{name: String.t(), description: String.t() | nil}]
        }

  @typedoc """
  One call argument that names a filesystem path, as the permission gate
  must see it: the key, plus the tool's own default for an optional one
  (`:required` when the call must carry it). A tool declares these; the
  gate never guesses a name (review of N134).
  """
  @type path_argument :: {atom(), String.t() | :required}

  # The registry, as modules. One list feeds both the tool structs and the
  # gate's path-argument lookup, so a tool cannot be exposed without its
  # declaration being discoverable.
  @read_only [
    ListDir,
    ReadFile,
    Grep,
    Glob,
    # asking is read-only, and the session intercepts the call before
    # execution (ADR 027); available to every agent including plan
    Question,
    # pure session state, intercepted before execution (ADR 031);
    # available to every agent including plan
    TodoWrite,
    # the model's own compaction lever (ADR 040 OQ1): pure session state,
    # intercepted before execution, no filesystem effect and no human
    # prompt; available to every agent including plan
    Compact,
    # session-scoped handoff draft artifact (phase 04 step 5, ADR 054);
    # intercepted before execution, writes only the store, never the repo
    Handoff
  ]

  @gated [
    WriteFile,
    Edit,
    DeleteFile,
    MoveFile,
    MoveRegion,
    Shell,
    Git,
    WebFetch
  ]

  @delegation [Task]

  @modules @read_only ++ @gated ++ @delegation

  @doc "Every tool module this build knows, in registry order."
  @spec modules() :: [module()]
  def modules, do: @modules

  @sandbox_bound ~w(read_file write_file edit delete_file move_file move_region
                    list_dir grep glob shell git)

  @doc "The tool names that must resolve an explicit sandbox/repo target."
  @spec sandbox_bound?(String.t()) :: boolean()
  def sandbox_bound?(name), do: name in @sandbox_bound

  @doc "The sandboxes carried by a tool scope, or the legacy single-sandbox fallback."
  @spec sandboxes(scope()) :: [Sandbox.t()]
  def sandboxes(scope) when is_map(scope) do
    case Map.get(scope, :sandboxes) do
      list when is_list(list) and list != [] ->
        if Enum.all?(list, &match?(%Sandbox{}, &1)) do
          list
        else
          Enum.map(list, &Sandbox.from_map/1)
        end

      _ ->
        [legacy_sandbox(scope)]
    end
  end

  @doc """
  Resolves a call's `repo` to a sandbox-specific scope. In a multi-sandbox
  workspace `repo` is required and must name a known sandbox; in the
  single-sandbox compatibility bridge an omitted `repo` resolves to that
  one sandbox, while an unknown explicit `repo` is still an error. No
  fallback to another sandbox exists.
  """
  @spec for_repo(scope(), map() | keyword() | term()) :: {:ok, scope()} | {:error, String.t()}
  def for_repo(scope, args) when is_map(scope) do
    case resolve_repo(scope, args) do
      {:ok, _sandbox, scope} -> {:ok, scope}
      {:error, message} -> error(message)
    end
  end

  def for_repo(_scope, _args), do: error("tool scope is invalid")

  @doc "Resolves the target sandbox and its scoped tool map, or explains why not."
  @spec resolve_repo(scope(), term()) ::
          {:ok, Sandbox.t(), scope()} | {:error, String.t()}
  def resolve_repo(scope, args) when is_map(scope) do
    sboxes = sandboxes(scope)
    repo = repo_arg(args)

    cond do
      is_binary(repo) and repo != "" ->
        case Enum.find(sboxes, &Sandbox.matches_repo?(&1, repo)) do
          nil -> {:error, unknown_repo_message(repo, sboxes)}
          sandbox -> {:ok, sandbox, scope_for_sandbox(scope, sandbox)}
        end

      repo != nil and repo != "" ->
        {:error, "repo must be a non-empty string. " <> available_message(sboxes)}

      length(sboxes) == 1 ->
        sandbox = hd(sboxes)
        {:ok, sandbox, scope_for_sandbox(scope, sandbox)}

      true ->
        {:error,
         "missing `repo`: a sandbox-bound tool needs the target repository. " <>
           available_message(sboxes)}
    end
  end

  def resolve_repo(_scope, _args),
    do: {:error, "tool scope is invalid"}

  @doc "The `repo` parameter schema fragment for a sandbox-bound tool."
  @spec repo_parameter(scope()) :: keyword()
  def repo_parameter(scope) do
    case sandboxes(scope) do
      [one] ->
        [
          repo: [
            type: :string,
            required: false,
            doc:
              "Repository/sandbox name (optional in this single-sandbox session: " <>
                "#{Sandbox.label(one)})."
          ]
        ]

      many ->
        [
          repo: [
            type: :string,
            required: true,
            doc:
              "Repository/sandbox name (required in a multi-repo workspace). One of: " <>
                Enum.map_join(many, ", ", &Sandbox.label/1)
          ]
        ]
    end
  end

  defp repo_arg(args) when is_map(args), do: Map.get(args, :repo) || Map.get(args, "repo")
  defp repo_arg(args) when is_list(args), do: Keyword.get(args, :repo)

  defp legacy_sandbox(scope) do
    root = Map.get(scope, :root) || File.cwd!()
    repo = Map.get(scope, :repo) || Path.basename(root)

    %Sandbox{
      id: Map.get(scope, :sandbox_id) || "local",
      repo: repo,
      member: repo,
      name: repo,
      root: Path.expand(root),
      ownership: Map.get(scope, :ownership) || "owned",
      role: Map.get(scope, :role),
      profile: %{
        mounts: Map.get(scope, :mounts) || CodingAgent.Core.Sandbox.Mounts.empty(),
        shell_mode: Map.get(scope, :shell_mode, :rw)
      },
      policy: Map.get(scope, :policy)
    }
  end

  defp scope_for_sandbox(scope, %Sandbox{} = sandbox) do
    profile = if is_map(sandbox.profile), do: sandbox.profile, else: %{}
    mounts = Sandbox.mounts(sandbox)

    mounts =
      if mounts == CodingAgent.Core.Sandbox.Mounts.empty(),
        do: Map.get(scope, :mounts) || mounts,
        else: mounts

    %{
      root: Sandbox.root(sandbox) || Map.fetch!(scope, :root),
      workspace_root: Map.get(scope, :workspace_root),
      workspace: Map.get(scope, :workspace),
      sandboxes: Map.get(scope, :sandboxes),
      sandbox_id: sandbox.id,
      repo: Sandbox.label(sandbox),
      ownership: sandbox.ownership,
      role: sandbox.role,
      sandbox: sandbox,
      policy: sandbox.policy || Map.get(scope, :policy),
      mounts: mounts,
      env: sandbox_env(scope, sandbox),
      sandbox_envs: Map.get(scope, :sandbox_envs, %{}),
      session_id: Map.get(scope, :session_id),
      shell_mode: Sandbox.shell_mode(sandbox),
      depth: Map.get(scope, :depth, 0),
      subagents: Map.get(scope, :subagents, []),
      read_only: Sandbox.read_only?(sandbox) or profile[:read_only] == true
    }
  end

  defp sandbox_env(scope, sandbox) do
    key = CodingAgent.Core.Workspace.Environment.key(sandbox)

    case Map.get(scope, :sandbox_envs, %{}) do
      envs when is_map(envs) and map_size(envs) > 0 ->
        Map.get(envs, key, Map.get(scope, :env, %{})) || %{}

      _ ->
        Map.get(scope, :env, %{}) || %{}
    end
  end

  defp available_message(sboxes) do
    "available sandboxes: " <>
      Enum.map_join(sboxes, ", ", fn sandbox ->
        "#{Sandbox.label(sandbox)} (#{Sandbox.root(sandbox)})"
      end)
  end

  defp unknown_repo_message(repo, sboxes) do
    "unknown repo #{inspect(repo)}. " <> available_message(sboxes)
  end

  @doc """
  The path arguments of a tool by name.

  `{:error, :unknown_tool}` for a name this build does not know — the gate
  must fail closed rather than fall back to the class default (review of
  N134).
  """
  @spec path_arguments(String.t()) :: {:ok, [path_argument()]} | {:error, :unknown_tool}
  def path_arguments(name) do
    case Enum.find(@modules, &(&1.name() == name)) do
      nil -> {:error, :unknown_tool}
      module -> {:ok, module.path_arguments()}
    end
  end

  @doc """
  Read-only tools enabled for phase 2a sessions.

  Every tool here is read-only by construction; the registry is THE
  policy point for that guarantee (a tool that writes must never be
  listed here and must not bypass the permission gate, slice 2b).
  """
  @spec read_only(scope() | nil) :: [ReqLLM.Tool.t()]
  def read_only(scope \\ nil) do
    scope = scope || default_scope()
    Enum.map(@read_only, & &1.tool(scope))
  end

  @doc """
  State-changing tools; always executed behind the permission gate.

  Since ADR 030 a session only exists under a confining sandbox, so the
  gate allows `shell`/`git` by default (only a stated escalation, e.g.
  `network`, asks). `git` runs with `.git` writable through its own
  sandbox profile; both are policy-configurable (`[permissions.shell]`
  etc.).
  """
  @spec gated(scope() | nil) :: [ReqLLM.Tool.t()]
  def gated(scope \\ nil) do
    scope = scope || default_scope()
    Enum.map(@gated, & &1.tool(scope))
  end

  @doc "All tools a session carries (read-only + gated + delegation)."
  @spec all(scope() | nil) :: [ReqLLM.Tool.t()]
  def all(scope \\ nil), do: read_only(scope) ++ gated(scope) ++ delegation(scope)

  @doc """
  Delegation tools (the `task` tool, ADR 017/018).

  Only a **primary** session (depth 0) may delegate: a subagent is depth
  1 and gets an empty list, which enforces the depth-1 fan-out bound at
  the same place the registry is narrowed. The gate intercepts a `task`
  call before execution (`Core.Session.Subagent`), so the callback here
  is a safety net.
  """
  @spec delegation(scope() | nil) :: [ReqLLM.Tool.t()]
  def delegation(scope \\ nil) do
    scope = scope || default_scope()

    if is_map(scope) and Map.get(scope, :depth, 0) == 0 do
      Enum.map(@delegation, & &1.tool(scope))
    else
      []
    end
  end

  @doc """
  Default scope: the process working directory.
  """
  @spec default_scope() :: scope()
  def default_scope do
    %{root: File.cwd!()}
  end

  @doc """
  The sandbox profile for the native file tools and the read-only
  delegations (`grep`/`glob`): the sandbox root plus its configured mounts,
  no network and no VCS write.

  ADR 030: this is the ONE profile for every non-git tool. A read-only
  agent (`shell_mode: :ro`, e.g. the plan agent) gets `root_ro: true`, so
  the profile itself refuses writes — the tool list is not relied on as
  an enforcement boundary.
  """
  @spec profile(scope()) :: CodingAgent.Core.Sandbox.profile()
  def profile(scope) do
    mounts = Map.get(scope, :mounts) || CodingAgent.Core.Sandbox.Mounts.empty()

    %{
      root: Map.fetch!(scope, :root),
      workspace_root: Map.get(scope, :workspace_root),
      # No call-level escalation on the file tools; the configured policy
      # still applies, so a `full` sandbox behaves the same everywhere.
      network: CodingAgent.Core.Sandbox.Network.full?(Map.get(scope, :network)),
      change_vcs: false,
      root_ro: Map.get(scope, :shell_mode) == :ro or Map.get(scope, :read_only) == true,
      # The owning session, so `Exec` can abort a running command when the
      # user presses esc (Core.Exec's cancellation note). A scope without
      # one (a bare test) simply keeps the deadline.
      session_id: Map.get(scope, :session_id),
      scratch: Map.get(scope, :scratch) || CodingAgent.Core.Session.Scratch.from_scope(scope),
      env: Map.get(scope, :env, %{}) || %{},
      rw: Map.get(mounts, :rw, []),
      ro: Map.get(mounts, :ro, []),
      hide: Map.get(mounts, :hide, [])
    }
  end

  @doc """
  Whether a path lies inside the sandbox tree — a DISCOVERY predicate
  (ADR 030), not a boundary.

  Used to filter enumerator output (a `grep`/`glob` result the search
  engine produced) and to anchor a relative path. Enforcement is the
  sandbox profile; do not treat a `true` here as permission to touch the
  path.

  `..` traversal must not leave `scope.root`, and **symlinks are
  resolved physically** before the check — a link inside the sandbox
  pointing outside it is rejected (a symlinked root itself is fine: the
  root is resolved first). That is what makes the result filter honest:
  an out-of-scope symlink's target can never be REPORTED, even if the
  engine read it.
  """
  @spec in_scope?(scope(), String.t()) :: boolean()
  def in_scope?(scope, path) do
    root = physical_path(Path.expand(scope.root))

    candidate = Path.expand(path, root)

    # Resolve the candidate physically: dot-dot segments are already
    # normalized by expand, and physical_path follows any symlinks
    # (final or ancestor) to their real target.
    resolved = physical_path(candidate)

    String.starts_with?(resolved <> "/", root <> "/") or resolved == root
  end

  # Physical path resolution: walk every component from the filesystem
  # root, following symlinks (including symlinked *directories* inside
  # the path). Returns the fully-resolved path; dangling links are
  # followed textually as far as possible.
  defp physical_path(path, hops \\ 0) do
    # realpath-style resolution: walk components from the root; when a
    # component is a symlink, restart resolution with the link target
    # followed by all remaining segments (handles chains, and links
    # whose targets contain further links). Dangling links continue
    # textually; the sandbox check still applies and execution fails
    # naturally on the missing file.
    if hops > 16 do
      raise ArgumentError, "too many symlink hops resolving #{inspect(path)}"
    end

    walk_segments(split_path(Path.expand(path, "/")), "/", hops)
  end

  defp walk_segments([], acc, _hops), do: acc

  defp walk_segments([seg | rest], acc, hops) do
    next = Path.join(acc, seg)

    case :file.read_link_info(String.to_charlist(next)) do
      {:ok, info} when elem(info, 2) == :symlink ->
        case :file.read_link(String.to_charlist(next)) do
          {:ok, target} ->
            target_str = List.to_string(target)

            base =
              if Path.type(target_str) == :absolute,
                do: target_str,
                else: Path.expand(target_str, acc)

            # target + everything not yet walked, resolved as one path
            physical_path(Enum.join([base | rest], "/"), hops + 1)

          {:error, _} ->
            # dangling link: continue textually with the remaining path
            Enum.reduce(rest, next, &Path.join(&2, &1))
        end

      _ ->
        walk_segments(rest, next, hops)
    end
  end

  defp split_path(path) do
    path
    |> Path.split()
    |> Enum.reject(&(&1 in ["/", "."]))
  end

  @doc """
  Formats a tool execution error the way the model should see it.
  """
  @spec error(String.t()) :: {:error, String.t()}
  def error(message), do: {:error, message}
end
