# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.Transition do
  @moduledoc """
  Move and Fork state transitions (phase 04 step 4).

  Both operations require a turn boundary, a target workspace in the same
  project with the identical workspace shape (the manifest `shape` emitted by
  Gitspace), an existing target workspace/checkout, free target sandboxes
  (writer lock) and a clean source unless `on_dirty: :allow` confirms leaving
  uncommitted changes behind.

  `move/2` keeps the session id and transcript, archives the current binding
  (`closed_at` + reason) and creates a fresh binding for the target workspace;
  it reloads workspace config/AGENTS/permissions/prompt while keeping model
  and agent selection. Old bindings keep their checkpoints and scratch.

  `fork/2` builds a new state with a new session id, lineage
  (`parent_session_id`/`lineage_kind: :fork`/`forked_workspace`) and a copied
  conversation, TODOs, model/agent choice and turn attribution. It carries
  no checkpoints, scratch, open tools/pauses, and resets usage/timing for the
  copy. The caller persists/copies display rows/starts the new session.
  """

  alias CodingAgent.Core.{Agent, Binding, Config, Exec, Permissions, Repo, Workspace}
  alias CodingAgent.Core.Session.{Prompt, Scratch, State, Subagent, Timing, Usage}
  alias CodingAgent.Core.Tools.Git
  alias CodingAgent.Core.Workspace.{Manifest, Sandbox, WriterLock}

  @type meta :: map()

  @doc "Moves a state to a target workspace/sandboxes (same session id)."
  @spec move(State.t(), keyword()) :: {:ok, State.t(), meta()} | {:error, term()}
  def move(%State{} = state, opts) when is_list(opts) do
    with :ok <- boundary(state),
         {:ok, workspace, sandboxes} <- target_context(opts),
         :ok <- validate_target(state, workspace, sandboxes),
         :ok <- check_locks(state, sandboxes, :move),
         :ok <- check_dirty(state, opts),
         {:ok, built} <- build_transition(state, workspace, sandboxes, opts, :move) do
      old = State.active_binding(state)

      if old == nil do
        {:error, :no_binding}
      else
        now = DateTime.utc_now()
        reason = Keyword.get(opts, :reason, "moved")

        archived = %{old | closed_at: now, reason: reason}

        bindings =
          Enum.map(state.bindings, fn binding ->
            if binding.id == old.id, do: archived, else: binding
          end) ++ [built.binding]

        first = hd(built.sandboxes)

        new_state = %{
          state
          | bindings: bindings,
            current_binding_id: built.binding.id,
            policy: first.policy,
            base_policy: first.base_policy,
            agent: built.agent,
            base_prompt: built.base_prompt,
            context: Prompt.replace_in_context(state.context, built.system_prompt),
            mounts: first.profile.mounts || built.base_snapshot.mounts,
            provider_config: built.base_snapshot.providers,
            max_tool_rounds: built.config.max_tool_rounds,
            reasoning_effort: built.config.reasoning_effort,
            context_window: built.config.context_window,
            compaction_soft_limit: built.config.compaction_soft_limit,
            compaction_hard_limit: built.config.compaction_hard_limit,
            context_window_source: built.config.context_window_source,
            subagents: built.config.subagents,
            checkpoints: [],
            checkpointed_sandboxes: [],
            pending_tool_calls: [],
            pending_round_calls: [],
            pending_round_results: [],
            budget_pause: nil,
            doom_pause: nil,
            question_pause: nil,
            recent_calls: [],
            tool_rounds: 0,
            status: :idle,
            worker_ref: nil,
            worker_from: nil,
            queued_calls: [],
            pending_agent: :none,
            pending_model: :none,
            window_warned: false
        }

        meta = %{
          operation: :move,
          session_id: state.id,
          from_binding_id: old.id,
          to_binding_id: built.binding.id,
          workspace: workspace.name,
          workspace_root: Workspace.root(workspace),
          project: workspace.project,
          active_sandbox: Sandbox.label(first),
          reason: reason
        }

        {:ok, new_state, meta}
      end
    end
  end

  @doc "Forks a state into a new session id with a fresh binding."
  @spec fork(State.t(), keyword()) :: {:ok, State.t(), meta()} | {:error, term()}
  def fork(%State{} = state, opts) when is_list(opts) do
    new_id = Keyword.get(opts, :id) || CodingAgent.Core.ID.new("tui")
    opts = Keyword.put(opts, :id, new_id)

    with :ok <- boundary(state),
         {:ok, workspace, sandboxes} <- target_context(opts),
         :ok <- validate_target(state, workspace, sandboxes),
         :ok <- check_locks(state, sandboxes, :fork),
         :ok <- check_dirty(state, opts),
         {:ok, built} <- build_transition(state, workspace, sandboxes, opts, :fork) do
      old = State.active_binding(state)
      source_workspace = State.workspace(state) || Workspace.from_root(State.root(state))
      first = hd(built.sandboxes)

      new_state = %{
        state
        | id: new_id,
          title: state.title,
          parent_session_id: state.id,
          lineage_kind: :fork,
          forked_workspace: source_workspace.name || source_workspace.root,
          bindings: [built.binding],
          current_binding_id: built.binding.id,
          policy: first.policy,
          base_policy: first.base_policy,
          agent: built.agent,
          base_prompt: built.base_prompt,
          context: Prompt.replace_in_context(state.context, built.system_prompt),
          mounts: first.profile.mounts || built.base_snapshot.mounts,
          provider_config: built.base_snapshot.providers,
          max_tool_rounds: built.config.max_tool_rounds,
          reasoning_effort: built.config.reasoning_effort,
          context_window: built.config.context_window,
          compaction_soft_limit: built.config.compaction_soft_limit,
          compaction_hard_limit: built.config.compaction_hard_limit,
          context_window_source: built.config.context_window_source,
          subagents: built.config.subagents,
          todos: state.todos,
          turn_agents: state.turn_agents,
          checkpoints: [],
          checkpointed_sandboxes: [],
          pending_tool_calls: [],
          pending_round_calls: [],
          pending_round_results: [],
          budget_pause: nil,
          doom_pause: nil,
          question_pause: nil,
          recent_calls: [],
          tool_rounds: 0,
          status: :idle,
          worker_ref: nil,
          worker_from: nil,
          queued_calls: [],
          pending_agent: :none,
          pending_model: :none,
          turn_runner: nil,
          subagent_runner: nil,
          idle_compaction_runner: nil,
          idle_compaction_ref: nil,
          idle_compaction_fp: nil,
          cost_module: nil,
          usage: Usage.new(),
          timing: Timing.new(),
          compaction_warned: false,
          compaction_pin_dropped: nil,
          checkpoint_warned: false,
          compaction_backoff: 0,
          window_warned: false,
          depth: 0,
          persist?: true
      }

      meta = %{
        operation: :fork,
        parent_session_id: state.id,
        session_id: new_id,
        from_binding_id: old && old.id,
        to_binding_id: built.binding.id,
        workspace: workspace.name,
        workspace_root: Workspace.root(workspace),
        project: workspace.project,
        active_sandbox: Sandbox.label(first)
      }

      {:ok, new_state, meta}
    end
  end

  @doc "Whether the state is at a turn boundary (no active turn/pause/compaction)."
  @spec boundary(State.t()) :: :ok | {:error, :busy}
  def boundary(%State{} = state) do
    if state.status == :idle and not is_reference(state.worker_ref) and
         not is_reference(state.idle_compaction_ref) and state.pending_tool_calls == [] and
         state.pending_round_calls == [] and state.pending_round_results == [] and
         state.budget_pause == nil and state.doom_pause == nil and state.question_pause == nil do
      :ok
    else
      {:error, :busy}
    end
  end

  # -- Target resolution and validation --------------------------------------

  defp target_context(opts) do
    if Keyword.has_key?(opts, :manifest) or Keyword.has_key?(opts, :manifest_path) do
      manifest_opts =
        Keyword.take(opts, [:manifest, :manifest_path, :env, :cwd, :gitspace_runner, :auto_detect])

      case Workspace.Resolver.resolve(manifest_opts) do
        {:ok, %{workspace: workspace, sandboxes: sandboxes}} ->
          normalize_target(workspace, sandboxes)

        {:error, reason} ->
          {:error, {:invalid_target, reason}}
      end
    else
      target = Keyword.get(opts, :target)
      workspace = Keyword.get(opts, :workspace)
      sandboxes = Keyword.get(opts, :sandboxes)

      {workspace, sandboxes} =
        cond do
          match?(%Workspace{}, workspace) ->
            {workspace, sandboxes}

          is_binary(workspace) ->
            {Workspace.from_root(workspace), sandboxes}

          is_map(target) and Map.has_key?(target, :workspace) ->
            {Map.get(target, :workspace), Map.get(target, :sandboxes)}

          match?(%Workspace{}, target) ->
            {target, sandboxes}

          is_binary(target) ->
            {Workspace.from_root(target), sandboxes}

          true ->
            {nil, nil}
        end

      normalize_target(workspace, sandboxes)
    end
  end

  defp normalize_target(%Workspace{} = workspace, sandboxes) do
    root = Workspace.root(workspace)

    cond do
      not is_binary(root) ->
        {:error, {:invalid_target, :missing_root}}

      true ->
        list =
          case sandboxes do
            list when is_list(list) and list != [] ->
              Enum.map(list, &Sandbox.from_map/1)

            _ ->
              sandboxes_from_workspace(workspace, root)
          end

        if list == [],
          do: {:error, {:invalid_target, :no_sandboxes}},
          else: {:ok, workspace, list}
    end
  end

  defp normalize_target(_other, _sandboxes), do: {:error, {:invalid_target, :missing_workspace}}

  defp sandboxes_from_workspace(%Workspace{} = workspace, root) do
    members = workspace.members

    if is_list(members) and members != [] and Enum.all?(members, &is_map/1) and
         Enum.any?(members, &(field(&1, :path) != nil)) do
      Enum.map(members, &Sandbox.from_manifest_member/1)
    else
      [Sandbox.from_root(root)]
    end
  end

  defp validate_target(%State{} = state, %Workspace{} = workspace, sandboxes) do
    source = State.workspace(state) || Workspace.from_root(State.root(state))
    source_project = source.project
    target_project = workspace.project

    cond do
      source_project != target_project ->
        {:error,
         {:conflict, :different_project, %{source: source_project, target: target_project}}}

      true ->
        case Manifest.compare_shape(source.shape || [], workspace.shape || []) do
          :ok ->
            missing =
              [Workspace.root(workspace) | Enum.map(sandboxes, &Sandbox.root/1)]
              |> Enum.find(fn root -> not is_binary(root) or not File.dir?(root) end)

            if missing,
              do: {:error, {:target_not_found, missing}},
              else: :ok

          {:error, {:workspace_shape_mismatch, diffs}} ->
            {:error, {:conflict, :workspace_shape_mismatch, diffs}}

          {:error, reason} ->
            {:error, {:conflict, :workspace_shape_mismatch, reason}}
        end
    end
  end

  defp check_locks(%State{} = state, sandboxes, operation) do
    roots =
      sandboxes
      |> Enum.map(&Sandbox.root/1)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    except = if operation == :move, do: state.id, else: nil

    case WriterLock.conflicts(roots, except: except) do
      [] -> :ok
      conflicts -> {:error, {:conflict, :sandbox_locked, conflicts}}
    end
  end

  defp check_dirty(%State{} = state, opts) do
    case Keyword.get(opts, :on_dirty, :refuse) do
      :refuse ->
        case dirty_report(state) do
          [] -> :ok
          report when is_list(report) -> {:error, {:conflict, :dirty, report}}
          {:error, reason} -> {:error, reason}
        end

      value when value in [:allow, :confirm, :ignore, true] ->
        :ok

      other ->
        {:error, {:invalid_option, :on_dirty, other}}
    end
  end

  defp dirty_report(%State{} = state) do
    workspace_root = State.workspace_root(state)

    state
    |> State.sandboxes()
    |> Enum.reduce_while([], fn sandbox, acc ->
      case sandbox_dirty(workspace_root, sandbox) do
        :clean ->
          {:cont, acc}

        {:dirty, status} ->
          {:cont,
           [
             %{
               sandbox: Sandbox.label(sandbox),
               repo: sandbox.repo,
               root: sandbox.root,
               status: status
             }
             | acc
           ]}

        {:error, reason} ->
          {:halt, {:error, {:dirty_check_failed, Sandbox.label(sandbox), reason}}}
      end
    end)
    |> case do
      list when is_list(list) -> Enum.reverse(list)
      {:error, _} = error -> error
    end
  end

  defp sandbox_dirty(workspace_root, %Sandbox{} = sandbox) do
    root = Sandbox.root(sandbox)

    if is_binary(root) and File.dir?(root) and Repo.root(root) != nil do
      profile =
        Git.profile(%{
          root: root,
          workspace_root: workspace_root,
          shell_mode: :ro
        })

      case Exec.run({:exec, "git", ["status", "--porcelain"]}, root, 30, profile,
             env: Exec.agent_env()
           ) do
        {:ok, out, 0} ->
          lines =
            out
            |> String.split("\n", trim: true)
            |> Enum.map(&String.trim_trailing/1)

          if lines == [], do: :clean, else: {:dirty, lines}

        {:ok, out, status} ->
          {:error, {:git_status_failed, status, String.trim(out)}}

        other ->
          {:error, other}
      end
    else
      :clean
    end
  end

  # -- Binding building --------------------------------------------------------

  defp build_transition(%State{} = state, workspace, raw_sandboxes, opts, operation) do
    session_id =
      if operation == :fork,
        do: Keyword.fetch!(opts, :id),
        else: state.id

    binding_id = Keyword.get(opts, :binding_id) || CodingAgent.Core.ID.new("binding")

    first_binding? =
      if operation == :move, do: state.bindings == [], else: true

    first_sandbox = hd(raw_sandboxes)
    base_snapshot = Config.snapshot(workspace, first_sandbox)

    base_prompt =
      Prompt.base(
        state.prompt_override,
        workspace,
        state.model,
        Keyword.put(store_row(), :sandboxes, raw_sandboxes)
      )

    active_base_policy = base_snapshot.permissions
    agent = choose_agent(state.agent, base_snapshot.agents)
    primary_policy = Permissions.apply_agent(active_base_policy, agent)
    single_sandbox? = length(raw_sandboxes) == 1

    prepared =
      Enum.map(raw_sandboxes, fn sandbox ->
        snapshot =
          if sandbox.id == first_sandbox.id,
            do: base_snapshot,
            else: Config.snapshot(workspace, sandbox)

        base = snapshot.permissions
        final = Permissions.apply_agent(base, agent)
        read_only = Sandbox.read_only?(sandbox)

        profile = %{
          mounts: snapshot.mounts,
          shell_mode: if(read_only, do: :ro, else: Permissions.shell_mode(final)),
          workspace_root: Workspace.root(workspace),
          ownership: sandbox.ownership,
          role: sandbox.role,
          read_only: read_only,
          checkpoint_depth: Config.checkpoint_depth(snapshot)
        }

        %{
          sandbox
          | base_policy: base,
            policy: final,
            profile: profile,
            scratch:
              Scratch.for_binding(session_id, binding_id, sandbox.id,
                first_binding: first_binding?,
                single_sandbox: single_sandbox?
              ),
            checkpoints: []
        }
      end)

    prepared =
      case prepared do
        [first | rest] -> [%{first | policy: primary_policy} | rest]
        [] -> []
      end

    binding = Binding.new(workspace, prepared, id: binding_id)
    system_prompt = compose_system_prompt(base_prompt, agent)

    config = config_fields(state, base_snapshot, agent)

    {:ok,
     %{
       binding: binding,
       sandboxes: prepared,
       base_snapshot: base_snapshot,
       base_prompt: base_prompt,
       system_prompt: system_prompt,
       agent: agent,
       config: config
     }}
  end

  defp choose_agent(nil, _agents), do: nil

  defp choose_agent(%Agent{} = existing, {:ok, definitions}) do
    Enum.find(definitions, &(&1.name == existing.name)) || existing
  end

  defp choose_agent(%Agent{} = existing, _agents), do: existing

  defp compose_system_prompt(base_prompt, nil), do: base_prompt

  defp compose_system_prompt(base_prompt, %Agent{} = agent),
    do: Prompt.compose_agent(base_prompt, agent.prompt)

  defp config_fields(%State{} = state, base_snapshot, agent) do
    effective_model = State.effective_model(%{state | agent: agent})

    {{window, soft, hard}, source} =
      Config.compaction_limits_resolved(base_snapshot, effective_model)

    %{
      max_tool_rounds: Config.max_tool_rounds(base_snapshot),
      reasoning_effort: Config.reasoning_effort(base_snapshot),
      context_window: window,
      compaction_soft_limit: soft,
      compaction_hard_limit: hard,
      context_window_source: source,
      subagents: delegatable_names(base_snapshot.agents)
    }
  end

  defp delegatable_names({:ok, definitions}) do
    definitions
    |> Subagent.delegatable()
    |> Enum.map(&%{name: &1.name, description: &1.description})
  end

  defp delegatable_names(_), do: []

  defp store_row do
    [store: Config.store_path()]
  rescue
    _ -> []
  end

  defp field(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, to_string(key))
  end
end
