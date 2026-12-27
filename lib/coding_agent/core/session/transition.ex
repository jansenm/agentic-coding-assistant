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

  Target resolution is fail-closed for identity and shape: an empty/unknown
  project, an empty shape, a malformed explicit sandbox list, an explicit
  sandbox that does not match the target shape/members, or a nil root is
  rejected instead of being treated as "same". The writer lock check and
  reservation happen atomically via `WriterLock.claim/4`; an unavailable
  registry refuses the transition.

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
  alias CodingAgent.Core.Handoff.Artifact
  alias CodingAgent.Core.Session.{Prompt, Scratch, State, Subagent, Timing, Usage}
  alias CodingAgent.Core.Tools.Git
  alias CodingAgent.Core.Workspace.{Environment, Manifest, Sandbox, WriterLock}

  @type meta :: map()

  @doc "Moves a state to a target workspace/sandboxes (same session id)."
  @spec move(State.t(), keyword()) :: {:ok, State.t(), meta()} | {:error, term()}
  def move(%State{} = state, opts) when is_list(opts) do
    case move_with_env(state, opts) do
      {:ok, new_state, meta, _runtime_env} -> {:ok, new_state, meta}
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec move_with_env(State.t(), keyword()) ::
          {:ok, State.t(), meta(), map()} | {:error, term()}
  def move_with_env(%State{} = state, opts) when is_list(opts) do
    do_move(state, opts)
  rescue
    error -> {:error, {:transition_failed, Exception.message(error)}}
  end

  @doc "Forks a state into a new session id with a fresh binding."
  @spec fork(State.t(), keyword()) :: {:ok, State.t(), meta()} | {:error, term()}
  def fork(%State{} = state, opts) when is_list(opts) do
    case fork_with_env(state, opts) do
      {:ok, new_state, meta, _runtime_env} -> {:ok, new_state, meta}
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec fork_with_env(State.t(), keyword()) ::
          {:ok, State.t(), meta(), map()} | {:error, term()}
  def fork_with_env(%State{} = state, opts) when is_list(opts) do
    do_fork(state, opts)
  rescue
    error -> {:error, {:transition_failed, Exception.message(error)}}
  end

  defp do_move(%State{} = state, opts) do
    with {:ok, old} <- active_binding(state),
         :ok <- boundary(state),
         {:ok, workspace, sandboxes, runtime_env} <- target_context(opts),
         :ok <- validate_target(state, workspace, sandboxes),
         :ok <- check_dirty(state, opts),
         {:ok, built} <- safe_build_transition(state, workspace, sandboxes, opts, :move),
         :ok <- claim_locks(state.id, sandboxes, lock_owner(opts), except: state.id) do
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
          window_warned: false,
          compaction_warned: false,
          compaction_pin_dropped: nil,
          checkpoint_warned: false,
          compaction_backoff: 0,
          last_error: nil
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

      {:ok, new_state, meta, runtime_env}
    end
  end

  defp do_fork(%State{} = state, opts) do
    new_id = Keyword.get(opts, :id) || CodingAgent.Core.ID.new("tui")
    opts = Keyword.put(opts, :id, new_id)

    with {:ok, old} <- active_binding(state),
         :ok <- boundary(state),
         {:ok, workspace, sandboxes, runtime_env} <- target_context(opts),
         :ok <- validate_target(state, workspace, sandboxes),
         :ok <- check_dirty(state, opts),
         {:ok, built} <- safe_build_transition(state, workspace, sandboxes, opts, :fork),
         :ok <- claim_new_locks(new_id, sandboxes, lock_owner(opts)) do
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
          last_error: nil,
          depth: 0,
          persist?: true
      }

      meta = %{
        operation: :fork,
        parent_session_id: state.id,
        session_id: new_id,
        from_binding_id: old.id,
        to_binding_id: built.binding.id,
        workspace: workspace.name,
        workspace_root: Workspace.root(workspace),
        project: workspace.project,
        active_sandbox: Sandbox.label(first)
      }

      {:ok, new_state, meta, runtime_env}
    end
  end

  @doc """
  Builds a fresh target-workspace session state for a reviewed handoff
  artifact (phase 04 step 5). Copies NOTHING from the source session: target
  config/AGENTS/permissions/agent/prompt and a new context containing only
  the target system prompt plus the artifact as untrusted user context.
  Claims the target writer lock for the new session id.
  """
  @spec handoff(Artifact.t(), keyword()) :: {:ok, State.t(), meta()} | {:error, term()}
  def handoff(%Artifact{} = artifact, opts) when is_list(opts) do
    case handoff_with_env(artifact, opts) do
      {:ok, new_state, meta, _runtime_env} -> {:ok, new_state, meta}
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec handoff_with_env(Artifact.t(), keyword()) ::
          {:ok, State.t(), meta(), map()} | {:error, term()}
  def handoff_with_env(%Artifact{} = artifact, opts) when is_list(opts) do
    do_handoff(artifact, opts)
  rescue
    error -> {:error, {:transition_failed, Exception.message(error)}}
  end

  defp do_handoff(%Artifact{} = artifact, opts) do
    new_id = Keyword.get(opts, :id) || CodingAgent.Core.ID.new("tui")
    opts = Keyword.put(opts, :id, new_id)

    with {:ok, workspace, sandboxes, runtime_env} <- target_context(opts),
         :ok <- validate_handoff_project(artifact, workspace),
         :ok <- validate_handoff_target(workspace, sandboxes),
         {:ok, built} <- safe_build_handoff(artifact, workspace, sandboxes, new_id, opts),
         :ok <- claim_new_locks(new_id, sandboxes, lock_owner(opts)) do
      first = hd(built.sandboxes)
      handoff_message = Artifact.context_message(artifact)

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.system(built.system_prompt),
          ReqLLM.Context.user(handoff_message)
        ])

      state =
        State.new(
          id: new_id,
          context: context,
          model: built.model,
          status: :idle,
          bindings: [built.binding],
          current_binding_id: built.binding.id,
          policy: first.policy,
          base_policy: first.base_policy,
          provider_config: built.base_snapshot.providers,
          mounts: first.profile.mounts || built.base_snapshot.mounts,
          agent: built.agent,
          base_prompt: built.base_prompt,
          prompt_override: nil,
          checkpoints: [],
          max_tool_rounds: built.config.max_tool_rounds,
          reasoning_effort: built.config.reasoning_effort,
          context_window: built.config.context_window,
          compaction_soft_limit: built.config.compaction_soft_limit,
          compaction_hard_limit: built.config.compaction_hard_limit,
          context_window_source: built.config.context_window_source,
          subagents: built.config.subagents,
          todos: [],
          turn_agents: [],
          title: artifact.title,
          parent_session_id: artifact.source_session_id,
          lineage_kind: :handoff,
          forked_workspace: nil,
          handoff_id: artifact.id,
          handoff_source_workspace: artifact.source_workspace,
          handoff_source_project: artifact.source_project,
          usage: Usage.new(),
          timing: Timing.new(),
          depth: 0,
          persist?: true,
          test_mode: Keyword.get(opts, :test_mode, false)
        )

      meta = %{
        operation: :handoff,
        artifact_id: artifact.id,
        session_id: new_id,
        parent_session_id: artifact.source_session_id,
        source_workspace: artifact.source_workspace,
        source_project: artifact.source_project,
        to_binding_id: built.binding.id,
        workspace: workspace.name,
        workspace_root: Workspace.root(workspace),
        project: workspace.project,
        active_sandbox: Sandbox.label(first)
      }

      {:ok, state, meta, runtime_env}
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
    manifest = Keyword.get(opts, :manifest)
    manifest_path = Keyword.get(opts, :manifest_path)

    cond do
      manifest != nil ->
        if is_map(manifest) or is_binary(manifest) do
          resolve_manifest_target(opts)
        else
          {:error, {:invalid_target, {:invalid_manifest, manifest}}}
        end

      manifest_path != nil ->
        if is_binary(manifest_path) and manifest_path != "" do
          resolve_manifest_target(opts)
        else
          {:error, {:invalid_target, {:invalid_manifest_path, manifest_path}}}
        end

      Keyword.has_key?(opts, :manifest) or Keyword.has_key?(opts, :manifest_path) ->
        {:error, {:invalid_target, :missing_manifest}}

      true ->
        resolve_inline_target(opts)
    end
  end

  defp resolve_manifest_target(opts) do
    manifest_opts =
      opts
      |> Keyword.take([
        :manifest,
        :manifest_path,
        :env,
        :cwd,
        :gitspace_runner,
        :gitspace_env_runner,
        :resolve_env
      ])
      |> Keyword.put(:auto_detect, false)

    case Workspace.Resolver.resolve(manifest_opts) do
      {:ok, %{workspace: workspace, sandboxes: sandboxes} = resolved} ->
        normalize_target(workspace, sandboxes, Map.get(resolved, :env, %{}))

      {:error, reason} ->
        {:error, {:invalid_target, reason}}
    end
  end

  defp resolve_inline_target(opts) do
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

    normalize_target(workspace, sandboxes, Keyword.get(opts, :runtime_env, %{}))
    |> resolve_inline_env(opts)
  end

  defp resolve_inline_env({:ok, %Workspace{} = workspace, sandboxes, runtime_env}, opts)
       when is_map(runtime_env) and map_size(runtime_env) == 0 do
    if Map.get(workspace, :gitspace?, false) do
      case Environment.resolve_for_workspace(workspace, sandboxes, opts) do
        {:ok, env} -> {:ok, workspace, sandboxes, env}
        {:error, _} = error -> error
      end
    else
      {:ok, workspace, sandboxes, runtime_env}
    end
  end

  defp resolve_inline_env(result, _opts), do: result

  defp normalize_target(%Workspace{} = workspace, sandboxes, runtime_env) do
    root = Workspace.root(workspace)

    cond do
      not is_binary(root) or root == "" ->
        {:error, {:invalid_target, :missing_root}}

      is_list(sandboxes) and sandboxes != [] ->
        if Enum.all?(sandboxes, &is_map/1) do
          {:ok, workspace, Enum.map(sandboxes, &Sandbox.from_map/1), runtime_env}
        else
          {:error, {:invalid_target, :invalid_sandboxes}}
        end

      sandboxes in [nil, []] ->
        list = sandboxes_from_workspace(workspace, root)

        if list == [],
          do: {:error, {:invalid_target, :no_sandboxes}},
          else: {:ok, workspace, list, runtime_env}

      true ->
        {:error, {:invalid_target, :invalid_sandboxes}}
    end
  end

  defp normalize_target(_other, _sandboxes, _runtime_env),
    do: {:error, {:invalid_target, :missing_workspace}}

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
    source_shape = source.shape
    target_shape = workspace.shape

    cond do
      blank?(source_project) or blank?(target_project) ->
        {:error, {:conflict, :unknown_project, %{source: source_project, target: target_project}}}

      source_project != target_project ->
        {:error,
         {:conflict, :different_project, %{source: source_project, target: target_project}}}

      not valid_shape?(source_shape) or not valid_shape?(target_shape) ->
        {:error,
         {:conflict, :unknown_workspace_shape, %{source: source_shape, target: target_shape}}}

      true ->
        case Manifest.compare_shape(source_shape, target_shape) do
          :ok ->
            with :ok <- validate_workspace_root(workspace),
                 :ok <- validate_sandboxes(workspace, sandboxes),
                 :ok <- validate_sandbox_roots(sandboxes) do
              :ok
            end

          {:error, {:workspace_shape_mismatch, diffs}} ->
            {:error, {:conflict, :workspace_shape_mismatch, diffs}}

          {:error, reason} ->
            {:error, {:conflict, :workspace_shape_mismatch, reason}}
        end
    end
  end

  defp validate_workspace_root(%Workspace{} = workspace) do
    root = Workspace.root(workspace)

    cond do
      not is_binary(root) or root == "" -> {:error, {:invalid_target, :missing_root}}
      not File.dir?(root) -> {:error, {:target_not_found, root}}
      true -> :ok
    end
  end

  defp validate_sandbox_roots(sandboxes) do
    missing =
      Enum.reduce_while(sandboxes, nil, fn sandbox, _acc ->
        root = Sandbox.root(sandbox)

        if not is_binary(root) or root == "" or not File.dir?(root) do
          {:halt, {:missing, root}}
        else
          {:cont, nil}
        end
      end)

    case missing do
      nil ->
        :ok

      {:missing, root} when is_nil(root) or root == "" ->
        {:error, {:invalid_target, :missing_root}}

      {:missing, root} ->
        {:error, {:target_not_found, root}}
    end
  end

  defp validate_handoff_project(%Artifact{} = artifact, %Workspace{} = workspace) do
    expected = artifact.target_project
    actual = workspace.project

    cond do
      blank?(expected) ->
        :ok

      expected == actual ->
        :ok

      true ->
        {:error, {:conflict, :target_project_mismatch, %{expected: expected, actual: actual}}}
    end
  end

  defp validate_handoff_target(%Workspace{} = workspace, sandboxes) do
    with :ok <- validate_workspace_root(workspace),
         :ok <- validate_sandboxes_for_handoff(workspace, sandboxes),
         :ok <- validate_sandbox_roots(sandboxes) do
      :ok
    end
  end

  defp validate_sandboxes_for_handoff(%Workspace{} = workspace, sandboxes) do
    ws_root = Workspace.root(workspace)
    shape = workspace.shape
    members = if is_list(workspace.members), do: workspace.members, else: []

    with :ok <- validate_sandbox_entries(sandboxes, ws_root) do
      cond do
        valid_shape?(shape) ->
          with :ok <- validate_sandboxes_against_shape(workspace, sandboxes),
               :ok <- validate_sandboxes_against_members(workspace, sandboxes) do
            :ok
          end

        # Only a missing/empty shape may use the single-root/member
        # fallback. A non-empty MALFORMED shape is rejected fail-closed,
        # exactly like Move/Fork, instead of being treated as absent.
        shape in [nil, []] and members != [] ->
          validate_sandboxes_against_members(workspace, sandboxes)

        shape in [nil, []] ->
          if fallback_handoff_sandbox?(sandboxes, ws_root),
            do: :ok,
            else: {:error, {:invalid_target, :unknown_workspace_shape}}

        true ->
          {:error, {:invalid_target, :unknown_workspace_shape}}
      end
    end
  end

  defp fallback_handoff_sandbox?([sandbox], ws_root) do
    Path.expand(Sandbox.root(sandbox) || "") == Path.expand(ws_root)
  end

  defp fallback_handoff_sandbox?(_sandboxes, _ws_root), do: false

  defp validate_sandboxes(%Workspace{} = workspace, sandboxes) do
    ws_root = Workspace.root(workspace)

    with :ok <- validate_sandbox_entries(sandboxes, ws_root),
         :ok <- validate_sandboxes_against_shape(workspace, sandboxes),
         :ok <- validate_sandboxes_against_members(workspace, sandboxes) do
      :ok
    end
  end

  defp validate_sandbox_entries([], _ws_root), do: {:error, {:invalid_target, :no_sandboxes}}

  defp validate_sandbox_entries(sandboxes, ws_root) do
    result =
      Enum.reduce_while(sandboxes, {:ok, MapSet.new(), MapSet.new()}, fn sandbox,
                                                                         {:ok, ids, roots} ->
        root = Sandbox.root(sandbox)
        id = sandbox.id
        label = Sandbox.label(sandbox)

        cond do
          not is_binary(root) or root == "" ->
            {:halt, {:error, {:invalid_target, {:missing_sandbox_root, label}}}}

          not Scratch.valid_segment?(id) ->
            {:halt, {:error, {:invalid_target, {:invalid_sandbox_id, id}}}}

          sandbox.ownership == "owned" and not within_root?(root, ws_root) ->
            {:halt, {:error, {:invalid_target, {:sandbox_outside_workspace, label, root}}}}

          MapSet.member?(ids, id) ->
            {:halt, {:error, {:invalid_target, {:duplicate_sandbox_id, id}}}}

          MapSet.member?(roots, Path.expand(root)) ->
            {:halt, {:error, {:invalid_target, {:duplicate_sandbox_root, Path.expand(root)}}}}

          true ->
            {:cont, {:ok, MapSet.put(ids, id), MapSet.put(roots, Path.expand(root))}}
        end
      end)

    case result do
      {:ok, _ids, _roots} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp validate_sandboxes_against_shape(%Workspace{} = workspace, sandboxes) do
    ws_root = Workspace.root(workspace)
    shape = workspace.shape || []
    members = if is_list(workspace.members), do: workspace.members, else: []
    shape_names = shape |> Enum.map(&field(&1, :name)) |> Enum.filter(&is_binary/1)

    result =
      Enum.reduce_while(shape, :ok, fn entry, :ok ->
        name = field(entry, :name)

        cond do
          not is_binary(name) or name == "" ->
            {:halt, {:error, {:invalid_target, {:invalid_shape_entry, entry}}}}

          true ->
            member = Enum.find(members, fn m -> member_name(m) == name end)

            ownership =
              cond do
                field_present?(entry, :ownership) -> field(entry, :ownership)
                member && field_present?(member, :ownership) -> field(member, :ownership)
                true -> "owned"
              end

            role =
              if field_present?(entry, :role),
                do: field(entry, :role),
                else: member && field(member, :role)

            member_path = member && field(member, :path)
            location = field(entry, :location)

            expected_root =
              cond do
                is_binary(member_path) and member_path != "" ->
                  Path.expand(member_path, ws_root)

                is_binary(location) and location != "" ->
                  Path.expand(location, ws_root)

                true ->
                  nil
              end

            cond do
              is_nil(expected_root) ->
                {:halt, {:error, {:invalid_target, {:missing_sandbox_location, name}}}}

              true ->
                case matching_sandboxes(sandboxes, name) do
                  [] ->
                    {:halt, {:error, {:invalid_target, {:missing_sandbox, name}}}}

                  [sandbox] ->
                    validate_sandbox_metadata(
                      sandbox,
                      name,
                      expected_root,
                      ownership,
                      role
                    )

                  many ->
                    {:halt, {:error, {:invalid_target, {:ambiguous_sandbox, name, length(many)}}}}
                end
            end
        end
      end)

    with :ok <- result,
         :ok <- validate_no_extra_sandboxes(sandboxes, shape_names) do
      :ok
    end
  end

  defp validate_no_extra_sandboxes(sandboxes, shape_names) do
    extra =
      Enum.find(sandboxes, fn sandbox ->
        names = sandbox_names(sandbox)
        not Enum.any?(shape_names, &(&1 in names))
      end)

    if extra,
      do: {:error, {:invalid_target, {:unexpected_sandbox, Sandbox.label(extra)}}},
      else: :ok
  end

  defp validate_sandboxes_against_members(%Workspace{} = workspace, sandboxes) do
    ws_root = Workspace.root(workspace)
    members = if is_list(workspace.members), do: workspace.members, else: []

    Enum.reduce_while(members, :ok, fn member, :ok ->
      name = member_name(member)
      path = field(member, :path)
      ownership = field(member, :ownership) || "owned"
      role = field(member, :role)

      cond do
        not is_binary(name) or name == "" or not is_binary(path) or path == "" ->
          {:halt, {:error, {:invalid_target, {:invalid_member, member}}}}

        true ->
          expected_root = Path.expand(path, ws_root)

          case matching_sandboxes(sandboxes, name) do
            [sandbox] ->
              validate_sandbox_metadata(sandbox, name, expected_root, ownership, role)

            [] ->
              {:halt, {:error, {:invalid_target, {:missing_sandbox, name}}}}

            many ->
              {:halt, {:error, {:invalid_target, {:ambiguous_sandbox, name, length(many)}}}}
          end
      end
    end)
  end

  defp validate_sandbox_metadata(sandbox, name, expected_root, ownership, role) do
    cond do
      Path.expand(Sandbox.root(sandbox) || "") != expected_root ->
        {:halt,
         {:error,
          {:invalid_target,
           {:sandbox_location_mismatch, name, expected_root, Sandbox.root(sandbox)}}}}

      sandbox.ownership != ownership ->
        {:halt,
         {:error,
          {:invalid_target,
           {:sandbox_metadata_mismatch, name, :ownership, ownership, sandbox.ownership}}}}

      sandbox.role != role ->
        {:halt,
         {:error,
          {:invalid_target, {:sandbox_metadata_mismatch, name, :role, role, sandbox.role}}}}

      true ->
        {:cont, :ok}
    end
  end

  defp matching_sandboxes(sandboxes, name) do
    Enum.filter(sandboxes, fn sandbox -> name in sandbox_names(sandbox) end)
  end

  defp sandbox_names(%Sandbox{} = sandbox) do
    [sandbox.id, sandbox.member, sandbox.name]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  defp member_name(member) when is_map(member),
    do: field(member, :name) || field(member, :id)

  defp member_name(_member), do: nil

  # A Move/Fork boundary task runs off the session process (OTP review 2)
  # but the writer lock must stay owned by the SESSION pid; otherwise the
  # task's exit would immediately release a lock the session still uses.
  defp lock_owner(opts), do: Keyword.get(opts, :lock_owner, self())

  defp claim_locks(session_id, sandboxes, pid, opts) do
    roots = lock_roots(sandboxes)

    case WriterLock.claim(session_id, roots, pid, except: Keyword.get(opts, :except)) do
      :ok ->
        :ok

      {:error, :not_running} ->
        {:error, :writer_lock_unavailable}

      {:error, :exists} ->
        {:error, :exists}

      {:error, {:conflict, conflicts}} ->
        {:error, {:conflict, :sandbox_locked, conflicts}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp claim_new_locks(session_id, sandboxes, pid) do
    roots = lock_roots(sandboxes)

    case WriterLock.claim_new(session_id, roots, pid) do
      :ok ->
        :ok

      {:error, :not_running} ->
        {:error, :writer_lock_unavailable}

      {:error, :exists} ->
        {:error, :exists}

      {:error, {:conflict, conflicts}} ->
        {:error, {:conflict, :sandbox_locked, conflicts}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp lock_roots(sandboxes) do
    sandboxes
    |> Enum.map(&Sandbox.root/1)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp check_dirty(%State{} = state, opts) do
    case Keyword.get(opts, :on_dirty, :refuse) do
      :refuse ->
        case dirty_report(state) do
          [] -> :ok
          report when is_list(report) -> {:error, {:conflict, :dirty, report}}
          {:error, reason} -> {:error, reason}
        end

      :allow ->
        :ok

      other ->
        {:error, {:invalid_option, :on_dirty, other}}
    end
  end

  defp dirty_report(%State{} = state) do
    workspace_root = State.workspace_root(state)

    state
    |> State.sandboxes()
    # A BORROWED member is a checkout that belongs to ANOTHER workspace; the
    # changes in it stay where they are whatever this session does, so they
    # are not "left behind by the move" and the human has nothing to decide.
    # Only an owned member's work is at stake.
    |> Enum.reject(&(&1.ownership == "borrowed"))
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

  defp safe_build_handoff(artifact, workspace, sandboxes, session_id, opts) do
    try do
      build_handoff(artifact, workspace, sandboxes, session_id, opts)
    rescue
      error ->
        {:error, {:invalid_target, {:target_config_error, Exception.message(error)}}}
    catch
      kind, reason ->
        {:error, {:invalid_target, {:target_config_error, {kind, reason}}}}
    end
  end

  defp build_handoff(_artifact, workspace, raw_sandboxes, session_id, opts) do
    binding_id = Keyword.get(opts, :binding_id) || CodingAgent.Core.ID.new("binding")

    with :ok <- validate_id_segment(session_id, :session_id),
         :ok <- validate_id_segment(binding_id, :binding_id) do
      first_sandbox = hd(raw_sandboxes)
      base_snapshot = Config.snapshot(workspace, first_sandbox)

      with :ok <- validate_agents(base_snapshot.agents),
           {:ok, agent} <- resolve_handoff_agent(Keyword.get(opts, :agent), base_snapshot.agents),
           {:ok, model} <- resolve_handoff_model(opts, base_snapshot) do
        base_prompt =
          Prompt.base(
            nil,
            workspace,
            model,
            Keyword.put(store_row(), :sandboxes, raw_sandboxes)
          )

        active_base_policy = base_snapshot.permissions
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
              network: snapshot.network,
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
                    first_binding: true,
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
        config = handoff_config_fields(model, base_snapshot, agent)

        {:ok,
         %{
           binding: binding,
           sandboxes: prepared,
           base_snapshot: base_snapshot,
           base_prompt: base_prompt,
           system_prompt: system_prompt,
           agent: agent,
           model: model,
           config: config
         }}
      end
    end
  end

  defp resolve_handoff_agent(nil, _agents), do: {:ok, nil}
  defp resolve_handoff_agent(%Agent{} = agent, _agents), do: {:ok, agent}

  defp resolve_handoff_agent(name, {:ok, definitions}) when is_binary(name) do
    case Agent.resolve_selectable(definitions, name) do
      {:ok, agent} -> {:ok, agent}
      {:error, reason} -> {:error, {:invalid_target, {:invalid_agent, reason}}}
    end
  end

  defp resolve_handoff_agent(other, _agents),
    do: {:error, {:invalid_target, {:invalid_agent, other}}}

  defp resolve_handoff_model(opts, snapshot) do
    case Keyword.get(opts, :model) || Config.model(snapshot) do
      model when is_binary(model) and model != "" -> {:ok, model}
      _ -> {:error, {:no_model, Config.no_model_message()}}
    end
  end

  defp handoff_config_fields(model, base_snapshot, agent) do
    effective_model =
      case agent do
        %{model: pinned} when is_binary(pinned) and pinned != "" -> pinned
        _ -> model
      end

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

  defp safe_build_transition(state, workspace, sandboxes, opts, operation) do
    try do
      build_transition(state, workspace, sandboxes, opts, operation)
    rescue
      error ->
        {:error, {:invalid_target, {:target_config_error, Exception.message(error)}}}
    catch
      kind, reason ->
        {:error, {:invalid_target, {:target_config_error, {kind, reason}}}}
    end
  end

  defp build_transition(%State{} = state, workspace, raw_sandboxes, opts, operation) do
    session_id =
      if operation == :fork,
        do: Keyword.fetch!(opts, :id),
        else: state.id

    binding_id = Keyword.get(opts, :binding_id) || CodingAgent.Core.ID.new("binding")

    with :ok <- validate_id_segment(session_id, :session_id),
         :ok <- validate_id_segment(binding_id, :binding_id) do
      first_binding? =
        if operation == :move, do: state.bindings == [], else: true

      first_sandbox = hd(raw_sandboxes)
      base_snapshot = Config.snapshot(workspace, first_sandbox)

      with :ok <- validate_agents(base_snapshot.agents) do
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
              network: snapshot.network,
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
    end
  end

  defp validate_id_segment(value, label) do
    if Scratch.valid_segment?(value),
      do: :ok,
      else: {:error, {:invalid_target, {:invalid_id, label, value}}}
  end

  defp validate_agents({:ok, _definitions}), do: :ok

  defp validate_agents({:error, errors}),
    do: {:error, {:invalid_target, {:invalid_agents, errors}}}

  defp validate_agents(other), do: {:error, {:invalid_target, {:invalid_agents, other}}}

  defp choose_agent(nil, _agents), do: nil

  defp choose_agent(%Agent{} = existing, {:ok, definitions}) do
    case Agent.resolve_selectable(definitions, existing.name) do
      {:ok, agent} -> agent
      {:error, _reason} -> nil
    end
  end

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

  defp active_binding(%State{} = state) do
    case State.active_binding(state) do
      nil -> {:error, :no_binding}
      binding -> {:ok, binding}
    end
  end

  defp store_row do
    [store: Config.store_path()]
  rescue
    _ -> []
  end

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(nil), do: true
  defp blank?(_value), do: false

  defp valid_shape?(shape) when is_list(shape) and shape != [] do
    Enum.all?(shape, &is_map/1)
  end

  defp valid_shape?(_shape), do: false

  defp within_root?(root, workspace_root)
       when is_binary(root) and is_binary(workspace_root) do
    root = Path.expand(root)
    workspace_root = Path.expand(workspace_root)

    cond do
      root == workspace_root ->
        true

      true ->
        relative = Path.relative_to(root, workspace_root)

        Path.type(relative) == :relative and relative != ".." and
          not String.starts_with?(relative, "../")
    end
  end

  defp within_root?(_root, _workspace_root), do: false

  defp field(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, to_string(key))
  end

  defp field(_other, _key), do: nil

  defp field_present?(map, key) when is_map(map) do
    Map.has_key?(map, key) or Map.has_key?(map, to_string(key))
  end

  defp field_present?(_other, _key), do: false
end
