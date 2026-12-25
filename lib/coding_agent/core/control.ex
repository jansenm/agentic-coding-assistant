# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Control do
  @moduledoc """
  Transport-independent Control API facade for sessions and bindings
  (phase 02 step 2, ADR 058).

  Every function here runs in the process/VM where the Core lives: embedded
  mode calls it directly, while a Node client can invoke the same functions
  remotely through `CodingAgent.Control.Transport` (or plain `:rpc`). The
  facade owns no transport state; event subscriptions and client-PID cleanup
  live in `CodingAgent.Control.Server`.
  """

  alias CodingAgent.Core.{Config, Handoff, Session, Workspace}
  alias CodingAgent.Core.Workspace.Lifecycle
  alias CodingAgent.Core.Session.{Index, Store}
  alias CodingAgent.Core.Workspace.{Creation, Environment, Review, Sandbox}

  # -- Query / listing --------------------------------------------------------

  @doc "Distinct project names observed in the session index."
  @spec list_projects() :: [String.t()]
  def list_projects do
    list_workspaces()
    |> Enum.map(& &1.project)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
  end

  @doc "Distinct workspaces observed in the session binding index."
  @spec list_workspaces() :: [Index.WorkspaceRef.t()]
  def list_workspaces, do: Store.list_workspaces()

  @doc """
  Project/workspace inventory for the navigator: Gitspace's workspace list
  (via the JSON CLI contract, when available) merged with session-index
  workspaces. Options: `:current` (workspace/root to include), `:cwd`,
  `:env`, `:gitspace_runner` (test/integration seam).
  """
  @spec list_workspace_inventory(keyword()) :: [Workspace.Inventory.Entry.t()]
  def list_workspace_inventory(opts \\ []) when is_list(opts),
    do: Workspace.Inventory.list(opts)

  @doc "Workspace inventory plus the optional Gitspace probe warning."
  @spec list_workspace_inventory_snapshot(keyword()) :: Workspace.Inventory.snapshot()
  def list_workspace_inventory_snapshot(opts \\ []) when is_list(opts),
    do: Workspace.Inventory.snapshot(opts)

  @doc """
  Gitspace projects available for workspace creation (CLI/JSON contract).
  Options are those of `Workspace.Creation.list_projects/1`.
  """
  @spec list_gitspace_projects(keyword()) ::
          {:ok, [Creation.Project.t()]} | {:error, Creation.Error.t()}
  def list_gitspace_projects(opts \\ []) when is_list(opts),
    do: Creation.list_projects(opts)

  @doc "List Gitspace workspaces for the creation source picker."
  @spec list_gitspace_workspaces(keyword()) ::
          {:ok, [Creation.Source.t()]} | {:error, Creation.Error.t()}
  def list_gitspace_workspaces(opts \\ []) when is_list(opts),
    do: Creation.list_workspaces(opts)

  @doc "The `gitspace workspace new` command line for a creation spec."
  @spec workspace_creation_command(Creation.spec() | map() | keyword(), keyword()) ::
          {:ok, [String.t()]} | {:error, Creation.Error.t()}
  def workspace_creation_command(spec, opts \\ []), do: Creation.command(spec, opts)

  @doc "A shell-rendered `gitspace workspace new` command for confirmation previews."
  @spec workspace_creation_command_line(Creation.spec() | map() | keyword(), keyword()) ::
          String.t()
  def workspace_creation_command_line(spec, opts \\ []), do: Creation.command_line(spec, opts)

  @doc "Dry-run preview of a workspace creation (writes nothing)."
  @spec preview_workspace_creation(Creation.spec() | map() | keyword(), keyword()) ::
          {:ok, Creation.Result.t()}
          | {:error, {:partial, Creation.Result.t(), Creation.Error.t()} | Creation.Error.t()}
  def preview_workspace_creation(spec, opts \\ []), do: Creation.preview(spec, opts)

  @doc "Create a Gitspace workspace through the CLI/JSON contract."
  @spec create_workspace(Creation.spec() | map() | keyword(), keyword()) ::
          {:ok, Creation.Result.t()}
          | {:error, {:partial, Creation.Result.t(), Creation.Error.t()} | Creation.Error.t()}
  def create_workspace(spec, opts \\ []), do: Creation.create(spec, opts)

  @doc "Build the resolved workspace context from a successful creation result."
  @spec resolve_workspace_creation_context(Creation.Result.t()) ::
          {:ok, map()} | {:error, Creation.Error.t()}
  def resolve_workspace_creation_context(%Creation.Result{} = result),
    do: Creation.to_context(result)

  def resolve_workspace_creation_context(_other),
    do: {:error, %Creation.Error{code: "error", message: "workspace creation result is missing"}}

  @doc """
  Read-only per-sandbox review snapshot for a session (changed files,
  unified diff, checkpoint counts). Works for live and persisted sessions;
  options are those of `Workspace.Review.snapshot/2`.
  """
  @spec session_review(String.t(), keyword()) ::
          {:ok, Review.Snapshot.t()} | {:error, term()}
  def session_review(id, opts \\ []) when is_binary(id) do
    case review_state(id) do
      {:ok, state} ->
        {:ok, Review.snapshot(state, opts)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp review_state(id) do
    case Session.state(id) do
      {:ok, state} ->
        {:ok, state}

      {:error, :not_found} ->
        case Store.load(id) do
          {:ok, state} -> {:ok, state}
          {:error, :enoent} -> {:error, :not_found}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Resolves a navigator workspace entry into a fresh session context.

  Prefers the Gitspace manifest at the entry root. When the manifest/CLI is
  unavailable it reuses an indexed session's persisted workspace/binding
  (preserving name, project/topic and multi-sandbox shape), and only for a
  simple single-sandbox workspace falls back to the entry metadata. An entry
  without a root is rejected rather than silently mapped to another
  workspace.
  """
  @spec resolve_workspace_context(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def resolve_workspace_context(target, opts \\ [])

  def resolve_workspace_context(%Workspace.Inventory.Entry{} = entry, opts) do
    root = entry.root

    if not is_binary(root) or root == "" do
      {:error, {:missing_workspace_root, entry.name}}
    else
      resolver_opts =
        opts
        |> Keyword.take([
          :env,
          :gitspace_runner,
          :gitspace_env_runner,
          :resolve_env,
          :auto_detect
        ])
        |> Keyword.put_new(:env, %{})
        |> Keyword.put(:cwd, root)

      case Workspace.Resolver.resolve(resolver_opts) do
        {:ok, %{source: :manifest} = resolved} ->
          {:ok, resolved}

        {:ok, %{source: source} = resolved} when source in [:fallback, :env] ->
          persisted_workspace_context(root) || fallback_entry_context(entry, resolved, root)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def resolve_workspace_context(_other, _opts), do: {:error, :invalid_workspace_target}

  defp persisted_workspace_context(root) do
    root = Path.expand(root)

    case Store.query(workspace_root: root, limit: 1) do
      [summary | _] ->
        case Store.load(summary.id) do
          {:ok, state} ->
            workspace = Session.State.workspace(state) || Workspace.from_root(root)
            sandboxes = Session.State.sandboxes(state)

            if sandboxes == [] do
              nil
            else
              {:ok, %{workspace: workspace, sandboxes: sandboxes, source: :persisted, env: %{}}}
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp fallback_entry_context(entry, resolved, root) do
    {workspace, sandboxes} =
      case entry_member_context(entry, resolved, root) do
        {:ok, workspace, sandboxes} ->
          {workspace, sandboxes}

        :none ->
          workspace =
            build_fallback_workspace(
              entry,
              resolved,
              root,
              [],
              Map.get(resolved, :workspace) || Workspace.from_root(root)
            )

          {workspace, List.wrap(Map.get(resolved, :sandboxes))}
      end

    count = entry.member_count

    if is_integer(count) and count > length(sandboxes) do
      {:error,
       {:workspace_context_unavailable,
        %{
          name: entry.name || Workspace.root(workspace) || root,
          expected_sandboxes: count,
          found_sandboxes: length(sandboxes)
        }}}
    else
      {:ok,
       %{
         workspace: workspace,
         sandboxes: sandboxes,
         source: :fallback,
         env: Map.get(resolved, :env, %{})
       }}
    end
  end

  # Older Gitspace CLIs lack `workspace manifest`, but their `workspace ls
  # --json` already carries member_details. Use those (when the entry came
  # from the Gitspace inventory) to build the multi-sandbox context instead of
  # collapsing to the single-directory fallback.
  defp entry_member_context(entry, resolved, root) do
    members =
      entry
      |> Map.get(:members, [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)

    normalized =
      members
      |> Enum.map(&normalize_entry_member(&1, root))
      |> Enum.reduce_while({:ok, []}, fn
        {:ok, member}, {:ok, acc} -> {:cont, {:ok, [member | acc]}}
        :error, _acc -> {:halt, :error}
      end)

    case normalized do
      {:ok, [_ | _] = normalized} ->
        normalized = Enum.reverse(normalized)
        sandboxes = Enum.map(normalized, &Sandbox.from_manifest_member/1)

        workspace =
          build_fallback_workspace(
            entry,
            resolved,
            root,
            normalized,
            Map.get(resolved, :workspace) || Workspace.from_root(root)
          )

        {:ok, workspace, sandboxes}

      _ ->
        :none
    end
  end

  defp normalize_entry_member(member, root) do
    get = fn key -> Map.get(member, key) || Map.get(member, Atom.to_string(key)) end
    path = get.(:path)
    ownership = get.(:ownership) || "owned"

    if is_binary(path) and path != "" and Sandbox.valid_ownership?(ownership) do
      path = Path.expand(path)
      name = get.(:name) || get.(:repo) || Path.basename(path)
      repo = get.(:repo) || name
      branch = get.(:branch)

      {:ok,
       %{
         name: name,
         repo: repo,
         remote_key: get.(:remote_key) || get.(:remote) || repo,
         ownership: ownership,
         role: get.(:role),
         rel_path: if(ownership == "owned", do: Path.relative_to(path, root), else: nil),
         path: path,
         branch: branch,
         ref: get.(:ref) || branch,
         base: get.(:base),
         head_sha: get.(:head_sha) || get.(:head),
         detached: get.(:detached) == true
       }}
    else
      :error
    end
  end

  defp build_fallback_workspace(entry, _resolved, root, members, workspace) do
    Workspace.new(
      name: entry.name || workspace.name,
      project: entry.project || workspace.project,
      topic: entry.topic || workspace.topic,
      root: root,
      marker_path: workspace.marker_path,
      labels:
        if(entry.labels == [],
          do: workspace.labels,
          else: entry.labels
        ),
      description: workspace.description,
      members: members,
      shape: if(members == [], do: [], else: Workspace.shape_from_members(members)),
      gitspace?: workspace.gitspace? or entry.source == :gitspace,
      env_source: :env
    )
  end

  @doc "Lists indexed sessions, newest first; filters are those of `Store.query/1`."
  @spec list_sessions(keyword() | map()) :: [Index.Summary.t()]
  def list_sessions(filters \\ []), do: Store.query(filters)

  @doc "Indexed session detail (summary + bindings/sandboxes/checkpoints)."
  @spec session_detail(String.t()) :: {:ok, Index.Detail.t()} | {:error, term()}
  def session_detail(id) when is_binary(id), do: Store.get_index(id)

  # -- Session lifecycle ------------------------------------------------------

  @doc """
  Creates a fresh session for a workspace context and starts it under the
  session supervisor. `workspace` may be a `%Workspace{}` (with `:sandboxes`
  or the single-directory fallback), a resolved `%{workspace: ..., sandboxes:
  ...}` map, or a Gitspace manifest map/JSON/path.

  Options are session options (`:model`, `:agent`, `:sandboxes`, `:id`,
  `:interactive`, `:test_mode`, test seams such as `:turn_runner`) plus
  `:manifest_path`/`:env`/`:cwd` when the workspace is a manifest.

  The new session is persisted/indexed before returning, so it is
  immediately visible to `list_sessions/1`.
  """
  @spec create_session(term(), keyword()) :: {:ok, Session.State.t()} | {:error, term()}
  def create_session(workspace, opts \\ []) when is_list(opts) do
    with {:ok, workspace, sandboxes, runtime_env} <- resolve_context(workspace, opts),
         :ok <- validate_sandboxes(sandboxes),
         {:ok, id} <- reserve_session_id(Keyword.get(opts, :id)),
         snapshot <- Config.snapshot(workspace, List.first(sandboxes)),
         model when is_binary(model) <-
           Keyword.get(opts, :model) || Config.model(snapshot) || {:error, :no_model},
         agent <- Keyword.get(opts, :agent, "build") do
      session_opts =
        opts
        |> Keyword.drop([
          :workspace,
          :sandboxes,
          :model,
          :agent,
          :id,
          :manifest,
          :manifest_path,
          :env,
          :cwd,
          :runtime_env
        ])
        |> Keyword.merge(
          id: id,
          workspace: workspace,
          sandboxes: sandboxes,
          runtime_env: runtime_env,
          model: model,
          agent: agent,
          interactive: Keyword.get(opts, :interactive, true),
          test_mode: Keyword.get(opts, :test_mode, false)
        )

      case Session.Supervisor.start_new_session(session_opts) do
        {:ok, _pid} ->
          case Session.state(id) do
            {:ok, state} ->
              case Store.save(state) do
                :ok ->
                  {:ok, state}

                {:error, reason} ->
                  Session.stop(id)
                  {:error, reason}
              end

            {:error, reason} ->
              Session.stop(id)
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Attaches to a session: returns the live state, resuming it from the store
  when it is not currently running. Inactive sessions stay resumable from
  the durable store; live turns/gates keep running.
  """
  @spec attach(String.t(), keyword()) :: {:ok, Session.State.t()} | {:error, term()}
  def attach(id, opts \\ []) when is_binary(id) and is_list(opts) do
    case Session.state(id) do
      {:ok, state} -> {:ok, state}
      {:error, :not_found} -> attach_from_store(id, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  defp attach_from_store(id, opts) do
    with {:ok, stored} <- Store.load(id),
         {:ok, runtime_env} <- stored_runtime_env(stored, opts),
         {:ok, _pid} <-
           Session.resume(stored,
             interactive: Keyword.get(opts, :interactive, true),
             test_mode: Keyword.get(opts, :test_mode, stored.test_mode),
             runtime_env: runtime_env
           ),
         {:ok, state} <- Session.state(id) do
      {:ok, state}
    else
      {:error, :enoent} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  defp stored_runtime_env(stored, opts) do
    workspace = Session.State.workspace(stored) || Workspace.from_root(Session.State.root(stored))
    Environment.resolve_for_workspace(workspace, Session.State.sandboxes(stored), opts)
  end

  @doc """
  Host lifecycle hook: purges all Coding Agent state for a deleted Gitspace
  workspace root (or `%Workspace{}` / context): stops live sessions and removes
  sessions, display/message rows, scratch, checkpoints and handoff artifacts.
  Exposed through the Control API so a separate service/orchestrator host can
  call it after `gitspace workspace rm`; the periodic workspace reaper remains
  the fallback for out-of-band deletions.
  """
  @spec purge_workspace(Workspace.context()) ::
          {:ok, %{sessions: non_neg_integer(), handoffs: non_neg_integer()}}
          | {:error, term()}
  def purge_workspace(workspace), do: Lifecycle.purge_deleted(workspace)

  @doc """
  Rehydrates persisted sessions into live processes (service startup / explicit
  warm-up). By default only `:interrupted` (parked approval/budget/doom/question)
  sessions are resumed so waiting gates remain processes without eagerly loading
  every idle transcript; `only: :all` resumes every indexed session. Live
  sessions are reported as skipped. Resume runs with `interactive: true` so a
  client attaching later sees the same parked dialogs.

  Options: `:only` (`:parked` default | `:all` | list of status atoms),
  `:filter` (Store.query filter list/map, e.g. `[workspace_root: root]`).
  """
  @spec rehydrate_sessions(keyword()) ::
          {:ok,
           %{
             resumed: [String.t()],
             skipped: [String.t()],
             failed: [{String.t(), term()}]
           }}
  def rehydrate_sessions(opts \\ []) when is_list(opts) do
    only = Keyword.get(opts, :only, :parked)
    filters = Keyword.get(opts, :filter, [])

    summaries =
      Store.query(filters)
      |> Enum.filter(&rehydrate_candidate?(&1, only))

    report =
      Enum.reduce(summaries, %{resumed: [], skipped: [], failed: []}, fn summary, acc ->
        case Session.state(summary.id) do
          {:ok, _live} ->
            %{acc | skipped: [summary.id | acc.skipped]}

          {:error, :not_found} ->
            case resume_persisted(summary.id, opts) do
              {:ok, _pid} -> %{acc | resumed: [summary.id | acc.resumed]}
              {:error, reason} -> %{acc | failed: [{summary.id, reason} | acc.failed]}
            end

          {:error, reason} ->
            %{acc | failed: [{summary.id, reason} | acc.failed]}
        end
      end)

    {:ok,
     %{
       resumed: Enum.reverse(report.resumed),
       skipped: Enum.reverse(report.skipped),
       failed: Enum.reverse(report.failed)
     }}
  end

  defp rehydrate_candidate?(_summary, :all), do: true
  defp rehydrate_candidate?(%{status: status}, :parked), do: status == :interrupted

  defp rehydrate_candidate?(%{status: status}, statuses) when is_list(statuses),
    do: status in statuses

  defp rehydrate_candidate?(_summary, _only), do: false

  defp resume_persisted(id, opts) do
    with {:ok, stored} <- Store.load(id),
         {:ok, runtime_env} <- stored_runtime_env(stored, opts),
         {:ok, pid} <-
           Session.resume(stored, interactive: true, runtime_env: runtime_env) do
      {:ok, pid}
    else
      {:error, :enoent} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  @doc """
  Detaches a client view from a session: drops local/control event
  subscriptions for `client_pid` without stopping the session.
  """
  @spec detach(String.t(), pid()) :: :ok
  def detach(id, client_pid \\ self()) when is_binary(id) and is_pid(client_pid) do
    # Session.unsubscribe/1 removes the CALLING process's EventRegistry
    # registration; only do that when detaching the caller itself. A
    # remote/service control process detaching a client must not drop its
    # own local subscription.
    if client_pid == self(), do: _ = Session.unsubscribe(id)

    if Process.whereis(CodingAgent.Control.Server) do
      _ = CodingAgent.Control.Server.unsubscribe(id, client_pid)
    end

    :ok
  end

  @doc "Subscribes `client_pid` to session events; forwarded as `{:coding_agent_event, id, event}`."
  @spec subscribe(String.t(), pid()) :: :ok | {:error, term()}
  def subscribe(session_id, client_pid \\ self())
      when is_binary(session_id) and is_pid(client_pid) do
    CodingAgent.Control.Server.subscribe(session_id, client_pid)
  end

  @doc "Removes one session event subscription for `client_pid`."
  @spec unsubscribe(String.t(), pid()) :: :ok
  def unsubscribe(session_id, client_pid \\ self())
      when is_binary(session_id) and is_pid(client_pid) do
    CodingAgent.Control.Server.unsubscribe(session_id, client_pid)
  end

  @doc "Removes all control event subscriptions for `client_pid`."
  @spec unsubscribe_all(pid()) :: :ok
  def unsubscribe_all(client_pid \\ self()) when is_pid(client_pid) do
    CodingAgent.Control.Server.unsubscribe_all(client_pid)
  end

  # -- Session operations -----------------------------------------------------

  def run(id, prompt), do: Session.run(id, prompt)
  def interrupt(id), do: Session.interrupt(id)
  def decide(id, decisions), do: Session.decide(id, decisions)
  def budget_decision(id, decision), do: Session.budget_decision(id, decision)
  def doom_decision(id, decision), do: Session.doom_decision(id, decision)
  def answer_question(id, answers), do: Session.answer_question(id, answers)
  def set_agent(id, name), do: Session.set_agent(id, name)
  def set_model(id, model), do: Session.set_model(id, model)
  def undo(id, opts \\ []), do: Session.undo(id, opts)
  def compact(id), do: Session.compact(id)
  def stop_session(id), do: Session.stop(id)

  @doc "Moves a session to another workspace (same project/shape)."
  def move_session(id, opts \\ []), do: Session.move(id, opts)

  @doc "Forks a session into a fresh target session (source unchanged)."
  def fork_session(id, opts \\ []), do: Session.fork(id, opts)

  # -- Handoff wrappers -------------------------------------------------------

  def handoff_create(session_id, opts \\ []), do: Handoff.draft(session_id, opts)
  def handoff_create_from_state(state, opts \\ []), do: Handoff.draft_from_state(state, opts)
  def handoff_list(opts \\ []), do: Handoff.list(opts)
  def handoff_get(id), do: Handoff.get(id)
  def handoff_update(id, opts), do: Handoff.update(id, opts)
  def handoff_review(id, opts \\ []), do: Handoff.review(id, opts)
  def handoff_deliver(id, opts \\ []), do: Handoff.deliver(id, opts)
  def handoff_delete(id), do: Handoff.delete(id)

  @doc "The event envelope delivered by the control subscription server."
  @spec event_type(term()) :: :session_status_changed | :binding_changed | :session_updated
  def event_type({:status_changed, _status}), do: :session_status_changed
  def event_type({:status_changed, _status, _detail}), do: :session_status_changed
  def event_type({:binding_changed, _meta}), do: :binding_changed
  def event_type(_event), do: :session_updated

  # -- Context/validation helpers --------------------------------------------

  defp resolve_context(%Workspace{} = workspace, opts) do
    cond do
      Keyword.has_key?(opts, :sandboxes) ->
        sandboxes = List.wrap(Keyword.get(opts, :sandboxes))

        with {:ok, runtime_env} <- workspace_runtime_env(workspace, sandboxes, opts) do
          {:ok, workspace, sandboxes, runtime_env}
        end

      workspace.shape not in [nil, []] ->
        {:error, {:missing_sandboxes, workspace.name}}

      true ->
        case Workspace.root(workspace) do
          nil ->
            {:error, :invalid_workspace}

          root ->
            sandboxes = [Sandbox.from_root(root)]

            with {:ok, runtime_env} <- workspace_runtime_env(workspace, sandboxes, opts) do
              {:ok, workspace, sandboxes, runtime_env}
            end
        end
    end
  end

  defp resolve_context(
         %{workspace: %Workspace{} = workspace, sandboxes: sandboxes} = resolved,
         opts
       ) do
    env = Map.get(resolved, :env) || Keyword.get(opts, :runtime_env, %{})
    {:ok, workspace, List.wrap(sandboxes), env}
  end

  defp resolve_context(manifest, opts) when is_map(manifest) or is_binary(manifest) do
    resolver_opts =
      opts
      |> Keyword.take([
        :manifest_path,
        :env,
        :cwd,
        :gitspace_runner,
        :gitspace_env_runner,
        :resolve_env,
        :auto_detect
      ])
      |> Keyword.put(:manifest, manifest)

    case Workspace.Resolver.resolve(resolver_opts) do
      {:ok, %{workspace: workspace, sandboxes: sandboxes, env: env}} ->
        {:ok, workspace, sandboxes, env}

      {:error, reason} ->
        {:error, {:invalid_workspace, reason}}
    end
  end

  defp resolve_context(nil, _opts), do: {:error, :invalid_workspace}

  defp workspace_runtime_env(workspace, sandboxes, opts) do
    case Keyword.fetch(opts, :runtime_env) do
      {:ok, env} when is_map(env) ->
        {:ok, env}

      _ ->
        Environment.resolve_for_workspace(workspace, sandboxes, opts)
    end
  end

  defp validate_sandboxes([]), do: {:error, :no_sandboxes}

  defp validate_sandboxes(sandboxes) when is_list(sandboxes) do
    if Enum.all?(sandboxes, &match?(%Sandbox{}, &1)),
      do: :ok,
      else: {:error, :invalid_sandboxes}
  end

  defp validate_sandboxes(_), do: {:error, :invalid_sandboxes}

  defp reserve_session_id(nil), do: {:ok, Session.new_id()}

  defp reserve_session_id(id) when is_binary(id) and id != "" do
    cond do
      match?({:ok, _}, Session.state(id)) ->
        {:error, :exists}

      match?({:ok, _}, Store.load(id)) ->
        {:error, :exists}

      true ->
        {:ok, id}
    end
  end

  defp reserve_session_id(_), do: {:error, :invalid_session_id}
end
