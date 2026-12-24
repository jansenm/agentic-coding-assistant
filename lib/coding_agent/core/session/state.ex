# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.State do
  @moduledoc """
  Plain-data session state (ADR 003: everything is data, so a session
  can be persisted and resumed at any loop boundary).
  """

  alias CodingAgent.Core.{Binding, Workspace}
  alias CodingAgent.Core.Workspace.Sandbox

  @enforce_keys [:id, :context, :model, :status]
  defstruct [
    :id,
    :context,
    :model,
    :status,
    :last_error,
    :current_binding_id,
    :policy,
    # Session lineage (phase 04 steps 4/5): root for a fresh session, :fork
    # for a fork/copy, :handoff for a cross-project handoff. parent_session_id
    # names the source session; forked_workspace/handoff_source_* record its
    # workspace/project; handoff_id names the reviewed artifact.
    title: nil,
    parent_session_id: nil,
    lineage_kind: :root,
    forked_workspace: nil,
    handoff_id: nil,
    handoff_source_workspace: nil,
    handoff_source_project: nil,
    # Workspace/sandbox context (ADR 049/050): every new session gets a
    # binding at init; old snapshots with `scope_root` are migrated lazily
    # at the persistence boundary (`restore/1`). The list is the binding
    # history, `current_binding_id` names the active entry.
    bindings: [],
    provider_config: %{},
    # The resolved agent definition (ADR 017), or nil when the session
    # runs without one. The UI reads name/model for the two slots (ADR
    # 018); the policy already carries the definition's permission layer.
    agent: nil,
    # The policy and system prompt BEFORE any agent layer was applied.
    # Switching agents (set_agent/2) recomputes from these, so applying a
    # second definition never compounds with the first (apply_agent is
    # narrowing, not idempotent).
    base_policy: nil,
    base_prompt: nil,
    # A caller-supplied system prompt that OVERRIDES the model-selected
    # framework prompt (ADR 024). Kept here (not just in the start opts)
    # so a model switch recomposes from it, and a resume carries it.
    # nil means "use the per-model prompt file".
    prompt_override: nil,
    # The model's todo list (ADR 031): a list of
    # `%{"content" => ..., "status" => "pending" | "in_progress" | "completed"}`
    # (maps with string keys, as they arrive from the tool arguments).
    # `todowrite` REPLACES the whole list each call; the session never
    # edits it. Injected into every request (Prompt.with_todos/2) and
    # rendered by the TUI sidebar. Durable: it round-trips in the store's
    # state BLOB, so there is no migration.
    todos: [],
    # Sandbox mount schema (ADR 015): %{rw: [...], ro: [...], hide: [...]}.
    # Read from UserConfig layers at start (rw only from shipped+global,
    # never the project layer). Empty means "no extra mounts".
    mounts: CodingAgent.Core.Sandbox.Mounts.empty(),
    pending_tool_calls: [],
    # The current round's tool exchange is appended ATOMICALLY: while any
    # call of the round waits at the gate, nothing goes on the wire yet.
    # These carry the already-known half across the pause — every call of
    # the round (so the assistant message can declare them all, in final
    # edited form) and the results already computed (auto-executed,
    # redirected, policy-denied). Without them a
    # mixed round appended bare tool results with no declaring assistant
    # message, and a resumed round lost the auto results.
    pending_round_calls: [],
    pending_round_results: [],
    # Parked at the tool-round budget (ADR 025): %{calls, rounds} when an
    # INTERACTIVE driver was asked "continue or stop?" and has not answered
    # yet. nil otherwise. `calls` is the round that tripped the budget —
    # "continue" executes it under a fresh budget; "stop" wraps up.
    budget_pause: nil,
    # Parked at a detected doom loop (three consecutive identical calls,
    # ADR 026): %{calls, tool} when the user was asked continue/reject.
    # nil otherwise.
    doom_pause: nil,
    # Parked on a question the model asked (ADR 027): %{calls, questions}
    # while the human is answering. nil otherwise. The whole round is held
    # so the exchange stays atomic.
    question_pause: nil,
    # File checkpoints for /undo (ADR 036), newest LAST: a list of
    # `%{ref, commit, tree, staged_tree, untracked, at}` (see
    # `CodingAgent.Core.Checkpoint.t/0`). A checkpoint is written before
    # every turn; `/undo` restores the newest and drops it, bounded by
    # `checkpoint_depth`. Durable (the store state BLOB), so a resumed
    # session can undo across a restart. Old snapshots heal to [].
    checkpoints: [],
    # Subagent seams (ADR 017/018). `depth` is 0 for a primary session and
    # 1 for a delegated child; depth 1 excludes the `task` tool (bounded
    # fan-out). `subagents` is what a `task` call may delegate to, as
    # `%{name, description}` — the description is the delegation hint the
    # tool advertises. `persist?` is false for a child: its summary is the
    # durable record (in the parent), not a picker entry of its own.
    depth: 0,
    subagents: [],
    persist?: true,
    # The last few tool-call ROUND signatures of the CURRENT turn, newest
    # last — each is a sorted list of {name, args}. The window the
    # doom-loop guard looks at (ADR 026). Runtime-only: reset per turn
    # and never persisted.
    recent_calls: [],
    # Sandbox ids already lazily checkpointed in the CURRENT turn. Runtime-only
    # (reset at begin_run and restore); phase 04 step 2 snapshots only the
    # sandboxes a turn actually mutates.
    checkpointed_sandboxes: [],
    # Whether a driver (the TUI) can answer a mid-turn question at all. A
    # non-interactive driver (future headless mode, a test) gets the
    # automatic wrap-up instead of a pause nobody can resolve.
    interactive: false,
    subscribers: [],
    tool_rounds: 0,
    # The session-level tool-round budget, resolved once at init from the
    # layered config.toml (`max_tool_rounds`, project over global), with
    # the app-env default as fallback. An agent definition's `max_turns`
    # overrides it per turn (`tool_budget/1`, ADR 025). nil means "use the
    # app-env default" — a directly-constructed State (tests) need not set it.
    max_tool_rounds: nil,
    # The session's reasoning effort (ADR 029): req_llm's canonical
    # `:reasoning_effort` atom (`:none | :minimal | ... | :default`) on
    # every request, or nil for the provider default. Resolved once at
    # init from the layered config.toml (project over global) or the app
    # env; like `max_tool_rounds`, a resume re-resolves it from config
    # rather than trusting the snapshot.
    reasoning_effort: nil,
    # The model context window and the two compaction limits (ADR 037),
    # resolved once at init from config (a layered `context_window`, the
    # catalog, the app-env fallback). Carried on the state so the
    # sidebar, the warning and the decision read the SAME numbers (ADR
    # 029: the display must not re-derive what the decision uses). nil
    # on a hand-built state — the Compactor falls back to Config.
    context_window: nil,
    compaction_soft_limit: nil,
    compaction_hard_limit: nil,
    # WHERE the window came from (ADR 037): `:configured`/`{:catalog, _}`
    # are verified, `:loading` self-heals, and `:fallback` means the model
    # is unknown to the catalog and the window is a possibly-wrong default
    # — surfaced once so "the compact window is too big" is visible, not
    # silent. nil on a hand-built state.
    context_window_source: nil,
    # set once the "window is unverified (uncataloged model)" note has been
    # broadcast — once per session, not per turn
    window_warned: false,
    test_mode: false,
    # cumulative usage across the session (sidebar + token-based
    # compaction trigger); cost only when the provider prices it. The
    # shape lives in Core.Session.Usage (P3: one home for the defaults
    # and last_input_tokens semantics).
    usage: CodingAgent.Core.Session.Usage.new(),
    # wall time per round (I1): the provider call and the work it caused,
    # cumulative for the session and for the current turn. Durable — the
    # slow turn is often the one a resumed session continues — so the
    # totals survive a load; only the in-flight stamp does not. The shape
    # and the invariants live in Core.Session.Timing.
    timing: CodingAgent.Core.Session.Timing.new(),
    # set once the 80%-of-trigger warning has been broadcast (once,
    # not every turn)
    compaction_warned: false,
    # the last drop reason the pinned compaction model was announced with
    # (review N67), or nil. One note PER REASON, not per compaction:
    # `:loading` heals on the catalog-ready re-resolve, and a later
    # `:unknown`/`:too_small` is a different fact worth saying. Reset on
    # restore (a resumed session re-resolves and must speak up again).
    compaction_pin_dropped: nil,
    # set once a checkpoint failure has been surfaced as a transcript note
    # (ADR 036; review F3): a snapshot that keeps failing (e.g. a linked
    # worktree whose git dir is not writable through the sandbox) must not
    # stay silent, or `/undo` reads as working. Warned once per session,
    # not per turn.
    checkpoint_warned: false,
    # ONE agent name (or nil) per USER turn, in execution order — the
    # agent that answered that turn. Persisted with the session so a
    # resumed/old session can attribute every user message and its
    # assistant reply to the agent that handled it (the UI's footer).
    # Synthetic user messages (compaction summaries) are NOT turns and
    # are never recorded here.
    turn_agents: [],
    # consecutive compaction failures: with 0..backoff_left, compaction
    # is SKIPPED (found live: GLM cloud needs minutes for an 80K-char
    # summary call and fails with reason:"timeout" — retrying every
    # turn meant 2+ minutes of dead silence before every real turn)
    compaction_backoff: 0,
    # -- runtime-only turn bookkeeping (never persisted; cleared on load).
    # The session process stays responsive while a turn streams by
    # running the blocking loop in a separate worker task. It holds only
    # the mailbox-level handles, never the worker's live state.
    #
    # the in-flight worker's monitor ref/pid, or nil when no turn is running
    worker_ref: nil,
    worker_pid: nil,
    # the GenServer.from of the caller whose run/decide is deferred until
    # the worker reports back (GenServer.reply/2)
    worker_from: nil,
    # A boundary operation (undo/move/fork) running in its own supervised
    # task (OTP review finding 2) so the session stays responsive while git
    # and config work runs. Runtime-only.
    boundary_ref: nil,
    boundary_pid: nil,
    boundary_from: nil,
    boundary_kind: nil,
    boundary_queue: [],
    # calls that arrived while a turn was already in flight, in arrival
    # order: {:run, from, prompt} | {:decide, from, decisions}. They run
    # once the current worker finishes, preserving the old mailbox
    # serialization without blocking the session.
    queued_calls: [],
    # agent/model switches requested mid-turn. They take effect at the
    # turn boundary (ADR 018: a running turn keeps its own agent), so
    # they are held here and applied when the worker's state merges back.
    # :none = nothing pending (nil is a meaningful "clear the agent").
    pending_agent: :none,
    pending_model: :none,
    # test-only seam: replaces the worker's blocking body, so a test can
    # hold a turn "in flight" without touching a provider. nil in
    # production. Runtime-only.
    turn_runner: nil,
    # test-only seam: replaces a CHILD session's blocking body (the
    # subagent path), so a test can exercise delegation without a provider.
    # nil in production. Runtime-only.
    subagent_runner: nil,
    # test-only seam: replaces the idle (soft-limit) compaction body
    # (ADR 037), so a test can exercise the background pass and its
    # fingerprint guard without a provider. nil in production.
    # Runtime-only.
    idle_compaction_runner: nil,
    # test-only seam: the module that answers the billing probe
    # (`snapshot/2`, `balance/2`), so a test never touches the network.
    # nil means `CodingAgent.Core.Costs`. Runtime-only.
    cost_module: nil,
    # The in-flight IDLE (soft-limit) compaction task (ADR 037) and the
    # context fingerprint captured when it started. The soft pass runs in
    # a background task after a turn ends; if the context changed while it
    # ran (a new turn started), the result is discarded rather than
    # applied to a context it no longer matches. Runtime-only.
    idle_compaction_ref: nil,
    idle_compaction_pid: nil,
    idle_compaction_fp: nil
  ]

  @type status :: :idle | :running | :interrupted | :error

  @type t :: %__MODULE__{
          id: String.t(),
          context: ReqLLM.Context.t(),
          model: String.t() | nil,
          status: status(),
          last_error: term() | nil,
          current_binding_id: String.t() | nil,
          title: String.t() | nil,
          parent_session_id: String.t() | nil,
          lineage_kind: :root | :fork | :handoff | nil,
          forked_workspace: String.t() | nil,
          handoff_id: String.t() | nil,
          handoff_source_workspace: String.t() | nil,
          handoff_source_project: String.t() | nil,
          bindings: [CodingAgent.Core.Binding.t()],
          policy: CodingAgent.Core.Permissions.t() | nil,
          provider_config: %{String.t() => term()} | nil,
          mounts: CodingAgent.Core.Sandbox.Mounts.t(),
          agent: CodingAgent.Core.Agent.t() | nil,
          base_policy: CodingAgent.Core.Permissions.t() | nil,
          base_prompt: String.t() | nil,
          prompt_override: String.t() | nil,
          todos: [map()],
          pending_tool_calls: [map()],
          pending_round_calls: [map()],
          pending_round_results: [map()],
          budget_pause: map() | nil,
          doom_pause: map() | nil,
          question_pause: map() | nil,
          depth: non_neg_integer(),
          subagents: [%{name: String.t(), description: String.t() | nil}],
          persist?: boolean(),
          recent_calls: [[{String.t(), map()}]],
          checkpointed_sandboxes: [String.t()],
          interactive: boolean(),
          subscribers: [reference()],
          tool_rounds: non_neg_integer(),
          max_tool_rounds: pos_integer() | nil,
          reasoning_effort: atom() | nil,
          context_window: pos_integer() | nil,
          compaction_soft_limit: pos_integer() | nil,
          compaction_hard_limit: pos_integer() | nil,
          context_window_source: CodingAgent.Core.Config.window_source() | nil,
          window_warned: boolean(),
          test_mode: boolean(),
          turn_agents: [String.t() | nil],
          usage: CodingAgent.Core.Session.Usage.t(),
          compaction_warned: boolean(),
          compaction_pin_dropped: :too_small | :loading | :unknown | nil,
          checkpoint_warned: boolean(),
          compaction_backoff: non_neg_integer(),
          worker_ref: reference() | nil,
          worker_pid: pid() | nil,
          worker_from: GenServer.from() | nil,
          boundary_ref: reference() | nil,
          boundary_pid: pid() | nil,
          boundary_from: GenServer.from() | nil,
          boundary_kind: atom() | term() | nil,
          boundary_queue: [tuple()],
          queued_calls: [tuple()],
          pending_agent: term(),
          pending_model: term(),
          turn_runner: (State.t() -> {State.t(), term()}) | nil,
          subagent_runner: (State.t() -> {State.t(), term()}) | nil,
          idle_compaction_runner: (State.t() -> {State.t(), boolean()}) | nil,
          cost_module: module() | nil,
          idle_compaction_ref: reference() | nil,
          idle_compaction_pid: pid() | nil,
          idle_compaction_fp: term()
        }

  @doc """
  Builds a new session state.

  The single-sandbox compatibility bridge accepts a legacy `:scope_root` (or
  a `:workspace`/`:sandboxes` context) and builds the default binding. The
  persisted shape carries `:bindings` + `:current_binding_id` only.
  """
  @spec new(keyword() | map()) :: t()
  def new(opts) do
    opts = Map.new(opts)
    legacy_root = Map.get(opts, :scope_root)
    workspace = Map.get(opts, :workspace)
    sandboxes = Map.get(opts, :sandboxes)
    binding = Map.get(opts, :binding)

    state =
      opts
      |> Map.drop([:scope_root, :workspace, :sandboxes, :binding])
      |> then(&struct!(__MODULE__, &1))

    cond do
      match?(%Binding{}, binding) ->
        put_state_fields(state, %{bindings: [binding], current_binding_id: binding.id})
        |> ensure_bindings()

      is_list(Map.get(opts, :bindings)) and Map.get(opts, :bindings) != [] ->
        ensure_bindings(state)

      is_binary(legacy_root) or match?(%Workspace{}, workspace) or is_list(sandboxes) ->
        binding = binding_from_context(workspace, sandboxes, legacy_root)

        put_state_fields(state, %{bindings: [binding], current_binding_id: binding.id})
        |> ensure_bindings()

      true ->
        ensure_bindings(state)
    end
  end

  defp binding_from_context(workspace, sandboxes, legacy_root) do
    workspace =
      case workspace do
        %Workspace{} = workspace -> workspace
        root when is_binary(root) -> Workspace.from_root(root)
        _ -> Workspace.from_root(legacy_root)
      end

    root = Workspace.root(workspace) || legacy_root || File.cwd!()

    sandboxes =
      case sandboxes do
        list when is_list(list) and list != [] ->
          Enum.map(list, &Sandbox.from_map/1)

        _ ->
          [Sandbox.from_root(root)]
      end

    Binding.new(workspace, sandboxes)
  end

  @doc "The active binding, else nil."
  @spec active_binding(t()) :: Binding.t() | nil
  def active_binding(%__MODULE__{} = state) do
    bindings = Map.get(state, :bindings) || []
    Binding.active(bindings, Map.get(state, :current_binding_id))
  end

  def active_binding(_), do: nil

  @doc "The active workspace, else nil."
  @spec workspace(t()) :: Workspace.t() | nil
  def workspace(%__MODULE__{} = state) do
    case active_binding(state) do
      %Binding{workspace: workspace} -> workspace
      _ -> nil
    end
  end

  def workspace(_), do: nil

  @doc "The active binding's sandboxes."
  @spec sandboxes(t()) :: [Sandbox.t()]
  def sandboxes(%__MODULE__{} = state) do
    case active_binding(state) do
      %Binding{sandboxes: sandboxes} when is_list(sandboxes) -> sandboxes
      _ -> []
    end
  end

  def sandboxes(_), do: []

  @doc "The active (single-sandbox bridge) or named sandbox."
  @spec sandbox(t(), String.t() | nil) :: Sandbox.t() | nil
  def sandbox(state, id \\ nil)

  def sandbox(%__MODULE__{} = state, id) do
    case active_binding(state) do
      nil ->
        nil

      binding ->
        if is_nil(id) do
          List.first(binding.sandboxes)
        else
          Enum.find(binding.sandboxes, &Sandbox.matches_repo?(&1, id))
        end
    end
  end

  def sandbox(_, _), do: nil

  @doc "The active sandbox root, falling back to the workspace root."
  @spec root(t()) :: String.t() | nil
  def root(%__MODULE__{} = state) do
    case active_binding(state) do
      %Binding{} = binding -> Binding.sandbox_root(binding)
      _ -> nil
    end
  end

  def root(_), do: nil

  @doc "The active workspace root (the workspace directory, not a member)."
  @spec workspace_root(t()) :: String.t() | nil
  def workspace_root(%__MODULE__{} = state), do: Workspace.root(workspace(state))
  def workspace_root(_), do: nil

  @doc "The distinct roots of the active binding's sandboxes."
  @spec sandbox_roots(t()) :: [String.t()]
  def sandbox_roots(%__MODULE__{} = state) do
    state
    |> sandboxes()
    |> Enum.map(&Sandbox.root/1)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  def sandbox_roots(_), do: []

  @doc """
  Updates the active sandbox with a function or a field map, preserving its
  id and the binding's identity. A state without a binding is unchanged.
  """
  @spec update_active_sandbox(t(), (Sandbox.t() -> Sandbox.t()) | map()) :: t()
  def update_active_sandbox(%__MODULE__{} = state, fun) when is_function(fun, 1) do
    case active_binding(state) do
      %Binding{sandboxes: [active | rest]} = binding ->
        updated = fun.(active)
        binding = %{binding | sandboxes: [updated | rest]}
        bindings = Enum.map(state.bindings, &if(&1.id == binding.id, do: binding, else: &1))
        %{state | bindings: bindings}

      _ ->
        state
    end
  end

  def update_active_sandbox(%__MODULE__{} = state, attrs) when is_map(attrs) do
    update_active_sandbox(state, fn sandbox -> struct(sandbox, attrs) end)
  end

  @doc """
  Updates the active (first) sandbox in the active binding. When the active
  sandbox's checkpoints change, the legacy top-level `checkpoints` mirror
  follows it. Use `update_sandbox/3` to target a sandbox by id.
  """
  @spec update_sandbox(t(), (Sandbox.t() -> Sandbox.t()) | map()) :: t()
  def update_sandbox(%__MODULE__{} = state, fun) when is_function(fun, 1) do
    case active_binding(state) do
      %Binding{sandboxes: [active | _rest]} -> put_sandbox(state, fun.(active))
      _ -> state
    end
  end

  def update_sandbox(%__MODULE__{} = state, attrs) when is_map(attrs) do
    update_sandbox(state, fn sandbox -> struct(sandbox, attrs) end)
  end

  @doc """
  Updates one sandbox by exact id in the active binding, preserving its
  position and mirroring the legacy checkpoints field when it is the active
  one. An unknown id leaves the state unchanged.
  """
  @spec update_sandbox(t(), String.t(), (Sandbox.t() -> Sandbox.t()) | map()) :: t()
  def update_sandbox(%__MODULE__{} = state, id, fun) when is_function(fun, 1) do
    case Enum.find(sandboxes(state), &(&1.id == id)) do
      %Sandbox{} = sandbox -> put_sandbox(state, fun.(sandbox))
      nil -> state
    end
  end

  def update_sandbox(%__MODULE__{} = state, id, attrs) when is_map(attrs) do
    update_sandbox(state, id, fn sandbox -> struct(sandbox, attrs) end)
  end

  @doc """
  Upserts a sandbox in the active binding: replaces the entry with the same
  id in place, or appends a new sandbox. Mirrors the legacy checkpoints
  field when the sandbox is the active/first one (including the empty-binding
  case).
  """
  @spec put_sandbox(t(), Sandbox.t()) :: t()
  def put_sandbox(%__MODULE__{} = state, %Sandbox{} = sandbox) do
    case active_binding(state) do
      %Binding{} = binding ->
        sandboxes =
          if Enum.any?(binding.sandboxes, &(&1.id == sandbox.id)) do
            Enum.map(binding.sandboxes, &if(&1.id == sandbox.id, do: sandbox, else: &1))
          else
            binding.sandboxes ++ [sandbox]
          end

        binding = %{binding | sandboxes: sandboxes}
        bindings = Enum.map(state.bindings, &if(&1.id == binding.id, do: binding, else: &1))

        state
        |> Map.put(:bindings, bindings)
        |> maybe_mirror_active_checkpoints(sandbox)

      _ ->
        state
    end
  end

  defp maybe_mirror_active_checkpoints(state, sandbox) do
    case sandbox(state) do
      %Sandbox{id: id} when id == sandbox.id -> Map.put(state, :checkpoints, sandbox.checkpoints)
      _ -> state
    end
  end

  @doc "Resolves a sandbox by repo/id/name/member in the active binding."
  @spec sandbox_by_repo(t(), String.t() | nil) :: Sandbox.t() | nil
  def sandbox_by_repo(%__MODULE__{} = state, repo) do
    case sandboxes(state) do
      [one] when repo in [nil, ""] -> one
      sandboxes -> Enum.find(sandboxes, &Sandbox.matches_repo?(&1, repo))
    end
  end

  @doc """
  Heals persisted bindings and fills the single-sandbox bridge from a legacy
  `scope_root` when no binding exists. Called at the persistence boundary
  (`restore/1`) and by `new/1`; safe to call on a current state.
  """
  @spec ensure_bindings(t()) :: t()
  def ensure_bindings(%__MODULE__{} = state) do
    put_context_defaults(state, legacy_scope_root(state))
  end

  def ensure_bindings(other), do: other

  # Reads the v2 `scope_root` key from a State-tagged map: an old snapshot
  # has that extra key, while the current struct type does not declare it
  # (so Map.get/2 would be typed as always-nil).
  defp legacy_scope_root(%__MODULE__{} = state) do
    case List.keyfind(Map.to_list(state), :scope_root, 0) do
      {:scope_root, root} -> root
      nil -> nil
    end
  end

  defp put_context_defaults(%__MODULE__{} = state, legacy_root) do
    bindings =
      case Map.get(state, :bindings) do
        list when is_list(list) -> Enum.map(list, &Binding.from_map/1)
        _ -> []
      end

    cond do
      bindings != [] ->
        current = active_binding_id(bindings, Map.get(state, :current_binding_id))

        state
        |> put_state_fields(%{bindings: bindings, current_binding_id: current})
        |> sync_checkpoints_into_sandbox()

      is_binary(legacy_root) and legacy_root != "" ->
        binding = legacy_binding(legacy_root, state)

        put_state_fields(state, %{bindings: [binding], current_binding_id: binding.id})

      true ->
        put_state_fields(state, %{bindings: [], current_binding_id: nil})
    end
  end

  defp active_binding_id(bindings, preferred) do
    cond do
      is_binary(preferred) and Enum.any?(bindings, &(&1.id == preferred)) ->
        preferred

      true ->
        case Enum.find(Enum.reverse(bindings), &is_nil(&1.closed_at)) || List.last(bindings) do
          %{id: id} -> id
          _ -> nil
        end
    end
  end

  defp legacy_binding(root, state) do
    session_id = Map.get(state, :id)
    policy = Map.get(state, :policy)
    base_policy = Map.get(state, :base_policy) || policy
    mounts = Map.get(state, :mounts) || CodingAgent.Core.Sandbox.Mounts.empty()

    shell_mode =
      case policy do
        %CodingAgent.Core.Permissions{} = policy ->
          CodingAgent.Core.Permissions.shell_mode(policy)

        _ ->
          :rw
      end

    profile = %{
      mounts: mounts,
      shell_mode: shell_mode,
      workspace_root: Path.expand(root),
      ownership: "owned",
      role: nil,
      read_only: false
    }

    Binding.for_root(root,
      id: "binding-" <> to_string(session_id || "legacy"),
      checkpoints: Map.get(state, :checkpoints, []),
      scratch:
        if(is_binary(session_id),
          do: CodingAgent.Core.Session.Scratch.path(session_id)
        ),
      policy: policy,
      base_policy: base_policy,
      profile: profile
    )
  end

  defp sync_checkpoints_into_sandbox(%__MODULE__{} = state) do
    checkpoints = Map.get(state, :checkpoints, [])

    case active_binding(state) do
      %Binding{} when checkpoints != [] ->
        update_active_sandbox(state, %{checkpoints: checkpoints})

      _ ->
        state
    end
  end

  defp put_state_fields(%__MODULE__{} = state, updates) do
    struct(__MODULE__, Map.merge(Map.delete(state, :__struct__), updates))
  end

  # The model a turn actually uses: the agent definition's model when it
  # sets one, otherwise the session's model (config / model menu /
  # resume). ADR 017 allows a definition to pin its own model; this is
  # where that becomes real (the field was parsed but unused).
  @doc """
  The model a turn actually uses: the agent definition's model when set,
  otherwise the session's model.
  """
  @spec effective_model(t()) :: String.t() | nil
  def effective_model(%__MODULE__{agent: %{model: model}}) when is_binary(model) and model != "",
    do: model

  def effective_model(%__MODULE__{model: model}), do: model

  @doc """
  The tool-round budget for a turn (ADR 025): an agent definition's
  ``max_turns`` when it sets one, otherwise the session's resolved
  ``max_tool_rounds``, otherwise `nil` (the caller falls back to the
  app-env default). Mirrors `effective_model/1` so the same definition
  that pins its model may also pin its budget.
  """
  @spec tool_budget(t()) :: pos_integer() | nil
  def tool_budget(%__MODULE__{agent: %{max_turns: n}}) when is_integer(n) and n > 0, do: n

  def tool_budget(%__MODULE__{max_tool_rounds: n}) when is_integer(n) and n > 0, do: n

  def tool_budget(_), do: nil

  @doc """
  Rebuilds a decoded snapshot into a complete `%State{}`, healing
  snapshots written by older builds. This is the persistence-format
  knowledge that used to live in `Store`, which should not know the
  shape of `State`'s nested structs.

  Two hazards, both found live:

  1. `struct!/1` (map form) stopped applying struct defaults in Elixir
     1.20 — a key the snapshot lacks stays missing and any access raises
     KeyError ("key :base_policy not found"). Use `struct!/2`
     (module + map) so every field the snapshot predates gets its
     default.
  2. Nested structs are the SAME trap one level down: an old snapshot
     carries a `%Permissions{}` without the later `:disabled` field, so
     Tab (`apply_agent/2` reading `policy.disabled`) crashed on load.

  Unknown keys are dropped FIRST: a NEWER snapshot (same
  format_version) carries fields this build does not know, and
  `struct!/2` raises KeyError on them. An old binary must fail closed,
  not crash.
  """
  @spec restore(term()) :: {:ok, t()} | {:error, term()}
  def restore(%__MODULE__{} = state) do
    # v2 snapshots carried `scope_root`; new snapshots carry bindings.
    legacy_root = legacy_scope_root(state)

    overrides = %{
      # runtime-only fields must not resurrect
      subscribers: [],
      # turn bookkeeping is process-local: a snapshot must never carry a
      # stale worker ref/queue back into a fresh process
      worker_ref: nil,
      worker_pid: nil,
      worker_from: nil,
      boundary_ref: nil,
      boundary_pid: nil,
      boundary_from: nil,
      boundary_kind: nil,
      boundary_queue: [],
      queued_calls: [],
      pending_agent: :none,
      pending_model: :none,
      turn_runner: nil,
      subagent_runner: nil,
      # the idle-compaction task is process-local (ADR 037): its ref and
      # fingerprint must not resurrect, and the test seam is a closure
      idle_compaction_runner: nil,
      idle_compaction_ref: nil,
      idle_compaction_pid: nil,
      idle_compaction_fp: nil,
      cost_module: nil,
      status: idle_or_interrupted(state),
      # runtime guard counter: a snapshot saved with tool_rounds 25 (the
      # old never-reset bug) resurrected as 25, so resuming and
      # approving a pending call died instantly at the gate
      tool_rounds: 0,
      # usage heals a legacy map into the struct (wire-compatible)
      usage: CodingAgent.Core.Session.Usage.from_map(Map.get(state, :usage)),
      # the round timing survives a load (the totals are the point); an
      # older snapshot without the field starts at zero, and the in-flight
      # stamp never resurrects
      timing: CodingAgent.Core.Session.Timing.restore(Map.get(state, :timing)),
      compaction_warned: Map.get(state, :compaction_warned, false),
      # re-arm the "pinned compaction model dropped" note (review N67):
      # like `window_warned`, a resumed session re-resolves and must speak
      # up again if the pin is still unusable
      compaction_pin_dropped: nil,
      checkpoint_warned: Map.get(state, :checkpoint_warned, false),
      compaction_backoff: Map.get(state, :compaction_backoff, 0),
      pending_round_calls: Map.get(state, :pending_round_calls, []),
      pending_round_results: Map.get(state, :pending_round_results, []),
      # A budget pause is durable like a gate pause: the round it carries
      # and the question survive, so a resumed session re-offers the
      # dialog instead of silently dropping the interrupted round.
      budget_pause: Map.get(state, :budget_pause),
      # a doom-loop pause is durable the same way (ADR 026)
      doom_pause: Map.get(state, :doom_pause),
      # a question pause is durable too (ADR 027)
      question_pause: Map.get(state, :question_pause),
      # the detection window is per-turn runtime state, never persisted
      recent_calls: [],
      checkpointed_sandboxes: [],
      # the interactivity of a live driver is not persisted state
      interactive: false,
      # per-turn agent attribution (old snapshots lack it)
      turn_agents: Map.get(state, :turn_agents, []),
      # the model's todo list (ADR 031); old snapshots lack it
      todos: Map.get(state, :todos, []),
      # file checkpoints (ADR 036); old snapshots lack them
      checkpoints: Map.get(state, :checkpoints, []),
      # the compaction window/limits (ADR 037) are re-resolved at init
      # (like max_tool_rounds/reasoning_effort), never trusted from the
      # snapshot: clear them so a directly-loaded state falls back to
      # Config and a resumed one gets the freshly resolved numbers.
      context_window: nil,
      compaction_soft_limit: nil,
      compaction_hard_limit: nil,
      context_window_source: nil,
      # re-arm the "unverified window" note: a resumed session re-resolves
      # at init and should speak up again if the model is still uncataloged
      window_warned: false,
      # nested structs: heal the Elixir 1.20 missing-default trap one
      # level down (see above)
      policy: heal(Map.get(state, :policy), CodingAgent.Core.Permissions),
      base_policy: heal(Map.get(state, :base_policy), CodingAgent.Core.Permissions),
      agent: heal(Map.get(state, :agent), CodingAgent.Core.Agent),
      mounts: heal_mounts(Map.get(state, :mounts)),
      provider_config: Map.get(state, :provider_config) || %{},
      bindings: Map.get(state, :bindings, []),
      current_binding_id: Map.get(state, :current_binding_id)
    }

    known =
      state
      |> Map.take(Map.keys(__struct__()))
      |> Map.drop([:__struct__])

    restored = struct!(__MODULE__, Map.merge(known, overrides))

    {:ok, put_context_defaults(restored, legacy_root)}
  rescue
    # A snapshot whose shape we cannot reconcile (e.g. a required key is
    # a foreign struct) is a load failure, not a crash: the caller shows
    # it and offers a fresh start.
    e -> {:error, {:bad_session_state, Exception.message(e)}}
  end

  def restore(other), do: {:error, {:bad_session_state, other}}

  # running/error sessions come back idle: the turn that was in flight is
  # gone with the process. A gate-parked session stays parked.
  defp idle_or_interrupted(%{status: :interrupted}), do: :interrupted
  defp idle_or_interrupted(_), do: :idle

  # Fill a nested struct's defaults when it lacks later fields. nil
  # stays nil (no agent / no base policy is a legitimate state).
  defp heal(nil, _mod), do: nil

  defp heal(%mod{} = nested, mod) do
    fields =
      nested
      |> Map.take(Map.keys(mod.__struct__()))
      |> Map.drop([:__struct__])

    struct!(mod, fields)
  end

  defp heal(other, _mod), do: other

  # mounts is a plain map (not a struct); a key added later must not
  # crash the sandbox resolver.
  defp heal_mounts(m) when is_map(m) do
    %{rw: Map.get(m, :rw, []), ro: Map.get(m, :ro, []), hide: Map.get(m, :hide, [])}
  end

  defp heal_mounts(_), do: CodingAgent.Core.Sandbox.Mounts.empty()
end
