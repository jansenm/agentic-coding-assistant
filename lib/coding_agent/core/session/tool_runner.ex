# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.ToolRunner do
  @moduledoc """
  Tool execution for one session round, extracted from `Session`.

  Owns the two things that are not policy: which tools the session
  exposes (the registry narrowed by the policy's enabled/disabled sets)
  and how each call is executed, sequentially, honoring a user stop
  between calls. The permission decision itself belongs to
  `CodingAgent.Core.Session.Gate`.
  """

  alias CodingAgent.Core.{Interrupt, Permissions, Sandbox}
  alias CodingAgent.Core.Session.State
  alias CodingAgent.Core.Text
  alias CodingAgent.Core.ToolCall
  alias CodingAgent.Core.Workspace
  alias CodingAgent.Core.Workspace.Sandbox, as: MemberSandbox

  @doc """
  The tools a session exposes: the full registry, narrowed by
  `[tools] enabled` (a real whitelist; empty = every tool) and by the
  agent definition's `disallowedTools` (ADR 017).
  """
  @spec tools(Permissions.t(), CodingAgent.Core.Tools.scope()) :: [ReqLLM.Tool.t()]
  def tools(policy, scope) do
    all = CodingAgent.Core.Tools.all(scope)

    narrowed =
      case Permissions.enabled(policy) do
        :default -> all
        names -> Enum.filter(all, &(&1.name in names))
      end

    case Permissions.disabled(policy) do
      [] -> narrowed
      disabled -> Enum.reject(narrowed, &(&1.name in disabled))
    end
  end

  @doc """
  Executes `calls` in order under `tools`. A stop requested between two
  calls is honored: already-run tools keep their real result, everything
  after gets a synthetic result (the exchange still needs one result per
  call to stay valid on the wire). Mid-tool cancellation is out of scope
  — see `CodingAgent.Core.Interrupt`.
  """
  @spec execute(String.t(), [ReqLLM.Tool.t()], [term()]) :: [map()]
  def execute(session_id, tools, calls) do
    {results, _stopped?} =
      Enum.reduce(calls, {[], false}, fn call, {acc, stopped?} ->
        {id, name, args} = ToolCall.normalize(call)
        # `arguments` rides along on the result so the display view can
        # record what a tool was ASKED to do (a transcript that shows only
        # the output — "read_file -> text" — cannot say which file).
        executing = %{id: id, name: name, arguments: args}

        cond do
          stopped? or Interrupt.requested?(session_id) ->
            {[Map.put(executing, :content, "error: stopped by the user") | acc], true}

          true ->
            # Announce THIS call immediately before it runs, so
            # start/result interleave correctly (started A, executed A,
            # started B, executed B). Announcing all starts up-front made
            # the status show the LAST call of the round while an earlier
            # one ran, and the result of A cleared B's label (review F2).
            CodingAgent.Core.Events.publish(session_id, {:tool_started, name})
            {[run_one(executing, name, args, tools) | acc], false}
        end
      end)

    Enum.reverse(results)
  end

  @doc "Executes one tool call, resolving it against the exposed registry."
  @spec run_one(map(), String.t(), map(), [ReqLLM.Tool.t()]) :: map()
  def run_one(executing, name, args, tools) do
    case Enum.find(tools, &(&1.name == name)) do
      nil ->
        # list the valid names: the model can self-correct in one round
        # (found live: GLM emitted tool calls named "assistant" —
        # provider-side mislabeling; with the names in the error it
        # retries with the right tool instead of spiraling)
        names = tools |> Enum.map(& &1.name) |> Enum.sort()

        Map.put(
          executing,
          :content,
          "error: unknown tool #{inspect(name)} — available tools: #{Enum.join(names, ", ")}"
        )

      tool ->
        case ReqLLM.Tool.execute(tool, args) do
          {:ok, output} -> Map.put(executing, :content, Text.to_text(output))
          {:error, msg} -> Map.put(executing, :content, "error: #{Text.to_text(msg)}")
        end
    end
  end

  @doc """
  The sandbox scope for a session: the active sandbox root, its configured
  mounts, the session id (ADR 022 — the id lets the sandbox bind a
  session-persistent scratch over `/tmp`), the shell mode, plus the
  delegation fields (ADR 017/018): `depth` gates the `task` tool and
  `subagents` is what it advertises.
  """
  @spec scope(
          CodingAgent.Core.Workspace.context(),
          Sandbox.Mounts.t() | nil,
          String.t() | nil,
          Permissions.shell_mode(),
          keyword()
        ) :: CodingAgent.Core.Tools.scope()
  def scope(workspace, mounts, session_id \\ nil, shell_mode \\ :rw, extras \\ []) do
    %{
      root: Workspace.root!(workspace),
      workspace_root: Keyword.get(extras, :workspace_root),
      workspace: Keyword.get(extras, :workspace),
      sandboxes: Keyword.get(extras, :sandboxes, []),
      sandbox_id: Keyword.get(extras, :sandbox_id),
      repo: Keyword.get(extras, :repo),
      ownership: Keyword.get(extras, :ownership),
      role: Keyword.get(extras, :role),
      policy: Keyword.get(extras, :policy),
      mounts: mounts || Sandbox.Mounts.empty(),
      network: Keyword.get(extras, :network, CodingAgent.Core.Sandbox.Network.default()),
      # the repository IDENTITY: `Network.Trust` keys a human's grant on it,
      # so a fork over the same repos needs no re-approval
      remote_key: Keyword.get(extras, :remote_key),
      env: Keyword.get(extras, :env, %{}),
      sandbox_envs: Keyword.get(extras, :sandbox_envs, %{}),
      session_id: session_id,
      scratch: Keyword.get(extras, :scratch),
      shell_mode: shell_mode,
      depth: Keyword.get(extras, :depth, 0),
      subagents: Keyword.get(extras, :subagents, [])
    }
  end

  @doc """
  The full multi-sandbox scope for a session state. The active/first sandbox
  is the default root for compatibility; every sandbox-bound tool resolves
  its explicit `repo` against `:sandboxes`.
  """
  @spec session_scope(State.t(), keyword()) :: CodingAgent.Core.Tools.scope()
  def session_scope(%State{} = state, overrides \\ []) do
    binding = State.active_binding(state)
    workspace = State.workspace(state)
    sandbox = State.sandbox(state)

    scope(
      sandbox || State.root(state) || File.cwd!(),
      if(sandbox, do: MemberSandbox.mounts(sandbox), else: state.mounts),
      state.id,
      if(sandbox, do: MemberSandbox.shell_mode(sandbox), else: state.policy.shell_mode),
      Keyword.merge(
        [
          workspace_root: Workspace.root(workspace),
          workspace: workspace,
          sandboxes: State.sandboxes(state),
          sandbox_id: sandbox && sandbox.id,
          repo: sandbox && MemberSandbox.label(sandbox),
          ownership: sandbox && sandbox.ownership,
          role: sandbox && sandbox.role,
          policy: (sandbox && sandbox.policy) || state.policy,
          scratch: sandbox && sandbox.scratch,
          network: MemberSandbox.network(sandbox),
          remote_key: MemberSandbox.remote_key(sandbox),
          env: env_for(state, sandbox),
          sandbox_envs: CodingAgent.Core.Workspace.Environment.runtime_env(state.id),
          depth: state.depth,
          subagents: state.subagents
        ],
        overrides
      )
    )
    |> Map.put(:binding, binding)
    |> Map.merge(Map.new(overrides))
  end

  @doc """
  The tool scope for one explicit member sandbox of a session state. Used by
  the gate, checkpoints and per-sandbox undo.
  """
  @spec scope_for_sandbox(State.t(), MemberSandbox.t()) :: CodingAgent.Core.Tools.scope()
  def scope_for_sandbox(%State{} = state, %MemberSandbox{} = sandbox) do
    session_scope(state,
      root: MemberSandbox.root(sandbox) || State.root(state),
      mounts: MemberSandbox.mounts(sandbox),
      shell_mode: MemberSandbox.shell_mode(sandbox),
      sandbox_id: sandbox.id,
      repo: MemberSandbox.label(sandbox),
      ownership: sandbox.ownership,
      role: sandbox.role,
      policy: sandbox.policy || state.policy,
      scratch: sandbox.scratch,
      network: MemberSandbox.network(sandbox),
      remote_key: MemberSandbox.remote_key(sandbox),
      env: env_for(state, sandbox),
      sandbox_envs: CodingAgent.Core.Workspace.Environment.runtime_env(state.id)
    )
  end

  defp env_for(%State{} = state, sandbox) do
    CodingAgent.Core.Workspace.Environment.env_for_sandbox(state.id, sandbox)
  end
end
