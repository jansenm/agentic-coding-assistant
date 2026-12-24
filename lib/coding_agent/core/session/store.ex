# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.Store do
  @moduledoc """
  Session persistence (ADR 020/023): save and resume conversations.

  ADR 003 made the session state plain data precisely so this slice could
  exist: persisting is writing the state, resuming is reading it back —
  not an exception path.

  ## Engine

  One **SQLite database file per store** (ADR 020 R16); many sessions
  live inside it. The driver is `Exqlite.Sqlite3` — the one core-path
  NIF, isolated behind this module (ADR 023). Every `Exqlite` call stays
  in here; nothing else references it.

  The schema is the dual view from ADR 020:

      sessions(                        -- one row per session (metadata)
        id TEXT PRIMARY KEY,
        format_version INTEGER,
        saved_at INTEGER,       -- unix seconds (list ordering, prune by age)
        model TEXT, status TEXT,
        workspace_root TEXT, workspace_name TEXT, project TEXT, binding_id TEXT,
        scope_root TEXT,        -- legacy v1/v2 column only
        size_bytes INTEGER,     -- whole footprint incl. message rows (R13)
        state BLOB              -- the %State{} WITHOUT its context
      )
      messages(session_id, seq, data BLOB)  -- the agent view: one row per
                                            -- context message; compaction
                                            -- mutates THIS
      display(session_id, seq, kind, text, agent, meta)  -- immutable record
      handoffs(id, source_session_id, ..., title, content, status,
               created_at, updated_at, reviewed_at, delivered_session_id)
      session_bindings(session_id, binding_id, ..., current_flag, sandbox_count)
      session_sandboxes(session_id, binding_id, sandbox_id, ..., checkpoints_count)
      session_checkpoints(session_id, binding_id, sandbox_id, seq, ref, ...)

  The v1 `CREATE TABLE` below still declares the legacy ``scope_root`` column;
  migration v3 adds ``workspace_root``/``workspace_name``/``project``/
  ``binding_id`` with ``ALTER TABLE`` and backfills ``workspace_root`` from
  ``scope_root``. New saves write the workspace/binding columns and leave
  ``scope_root`` unused. Migration v8 (ADR 057) adds the session-index
  metadata columns and the binding/sandbox/checkpoint mirror tables; they are
  derived from the state on every save and read by `list/0`, `query/1` and
  `get_index/1` without decoding state BLOBs.

  The **agent view** (the context the next request is built from) is one
  `messages` row per `ReqLLM.Message`, each that message's exact
  `term_to_binary`. The row is the appendable/addressable unit: appending
  a turn is one `INSERT`, compaction a seq-range rewrite of the changed
  suffix, instead of re-serializing the whole context at every boundary.
  The `sessions.state` BLOB holds the rest of `%State{}` (policy, pending
  calls, usage) — small and rarely the bulk.

  The metadata columns exist so that **listing reads columns, never
  decodes a state** — the ADR 020 ``R9`` requirement. The picker's
  ``:size`` is ``size_bytes``, not a ``File.stat``.

  ``@format_version`` 3 replaces the persisted ``scope_root`` with the
  workspace binding model (ADR 049/050). A v2 blob is still accepted at the
  load edge and migrated lazily by ``State.restore/1``: its old root becomes
  a workspace with one sandbox and a binding. A v1 blob (context inside)
  still fails closed, so a pre-3b-ii session is never read with an empty
  context.

  ## Evolving a persisted struct

  The version covers the payload's shape, not the shapes INSIDE it: a
  ``%State{}`` carrying a ``%Usage{}`` that gained a field is still
  version 2, and `binary_to_term/1` hands back the old field set with no
  warning. Two rules, both cheap to follow:

    * **Additive is free.** A new persisted field WITH A DEFAULT is healed
      on read by the struct's `from_map/1` (it compares the key count with
      the current shape and fills what an older build did not write). Pin
      the new name in `store_test`'s shape lock and do NOT bump the
      version.
    * **Anything else costs a version.** Removing, renaming, retyping or
      changing the MEANING of a persisted field is a format change: bump
      ``@format_version``, and every older snapshot fails closed at load
      with "not a session file". That is the honest outcome — the picker
      offers a fresh session instead of resuming half-understood state.

  This rule exists because of one bug: `%Usage{}` gained `cached_tokens`
  and `from_map/1`'s fast path kept returning the old four-key struct, so
  the sidebar raised `KeyError` on every frame while the session itself
  was intact. Additive fields are cheap; silence about them is not.

  ## Fail-closed

  A missing row, a foreign DB, a corrupt/too-new BLOB, or a wrong format
  version all return an error tuple, never a half state (``R5``) — the
  same discipline as the permission loader.
  """

  alias CodingAgent.Core.Binding
  alias CodingAgent.Core.Handoff.Artifact
  alias CodingAgent.Core.Session.{Scratch, State}
  alias CodingAgent.Core.Session.Index
  alias CodingAgent.Core.Workspace
  alias Exqlite.Sqlite3
  alias ReqLLM.Context

  require Logger

  # Versions the agent-view encoding. v2 (ADR 020 slice 3b-ii) moves the
  # context messages OUT of the state BLOB into the `messages` table, so
  # a `sessions.state` BLOB is now the state WITHOUT its context. A v1
  # blob therefore fails closed (its context would be silently empty);
  # there is no compatibility reader — a pre-v2 session is deleted, not
  # migrated (one user, unreleased). The messages' own encoding is that
  # message's term_to_binary, versioned by this same constant.
  #
  # EVOLUTION RULE (see "Evolving a persisted struct" in the moduledoc):
  # a new field with a default inside a persisted struct is healed by
  # `from_map/1` and does NOT bump this; any other change to a persisted
  # struct's shape (remove, rename, retype, reinterpret) DOES. v3 is the one
  # explicit migration exception required by phase 04: v2 `scope_root`
  # snapshots are accepted at the boundary and healed lazily.
  @format_version 3

  # Columns read for a listing; deliberately no `state`.
  @summary_columns "id, saved_at, model, status, workspace_root, workspace_name, project, binding_id, size_bytes, title, agent, parent_session_id, lineage_kind, forked_workspace, handoff_id, handoff_source_workspace, handoff_source_project, binding_count, sandbox_count, checkpoint_count"

  @handoff_columns "id, source_session_id, source_workspace, source_workspace_root, source_project, target_project, target_workspace_root, title, content, status, created_at, updated_at, reviewed_at, delivered_session_id"

  # The SQLite SCHEMA version (ADR 020, "Schema versioning"). Independent
  # of @format_version, which versions the agent-view BLOB's shape. This
  # one is stored in the DB header via `PRAGMA user_version` — the
  # idiomatic SQLite slot, no extra table.
  @schema_version 8

  # A `delivering` handoff reservation is a lease: if the process dies
  # between reserve and complete/release, a later reserve/reaper can roll
  # an expired reservation back to `reviewed` instead of wedging the
  # artifact forever (ADR 054).
  @handoff_delivery_lease_ms 15 * 60 * 1000

  # -- Store location ---------------------------------------------------------

  @doc """
  The store DB path (created, with its schema, on first use). Decided in
  `Core.Config` (one reader); this is the typed accessor.
  """
  @spec path() :: String.t()
  def path, do: CodingAgent.Core.Config.store_path()

  # -- Schema -----------------------------------------------------------------

  # Ordered, forward-only migrations (ADR 020, "Schema versioning").
  # Append only; never edit a shipped entry. `migrate/1` runs the pending
  # ones in a transaction, then stamps `PRAGMA user_version`. v1 is the
  # original slice-3a schema (idempotent, so it also converges an old store
  # that predates the version marker).
  defp migrations do
    [
      {1, &migrate_v1/1},
      {2, &migrate_v2/1},
      {3, &migrate_v3/1},
      {4, &migrate_v4/1},
      {5, &migrate_v5/1},
      {6, &migrate_v6/1},
      {7, &migrate_v7/1},
      {8, &migrate_v8/1}
    ]
  end

  # The v1 DDL is historical and must stay unchanged (migrations are append
  # only). `scope_root` is the legacy column here; migrate_v3/1 adds the
  # workspace/binding columns above with ALTER TABLE and backfills them.
  @schema """
  CREATE TABLE IF NOT EXISTS sessions (
    id             TEXT PRIMARY KEY,
    format_version INTEGER NOT NULL,
    saved_at       INTEGER NOT NULL,
    model          TEXT,
    status         TEXT,
    scope_root     TEXT,
    size_bytes     INTEGER NOT NULL,
    state          BLOB NOT NULL
  );
  CREATE INDEX IF NOT EXISTS sessions_saved_at ON sessions(saved_at DESC);
  CREATE INDEX IF NOT EXISTS sessions_scope ON sessions(scope_root);

  -- The display view (ADR 020): what the USER saw, append-only, never
  -- touched by compaction. Plain TEXT (searchable with SQL LIKE); the
  -- agent view lives in sessions.state and is never grepped.
  CREATE TABLE IF NOT EXISTS display (
    session_id TEXT NOT NULL,
    seq        INTEGER NOT NULL,
    kind       TEXT NOT NULL,   -- user|assistant|reasoning|tool|info|summary
    text       TEXT NOT NULL,
    agent      TEXT,
    meta       TEXT,            -- kind-specific extras (e.g. tool name), as a term
    PRIMARY KEY (session_id, seq)
  );
  CREATE INDEX IF NOT EXISTS display_session ON display(session_id, seq);
  """

  # The agent view (ADR 020 slice 3b-ii): the context messages, one row
  # PER MESSAGE, each the exact `term_to_binary` of that `ReqLLM.Message`.
  # This is the compaction-mutable side (the display view above is the
  # immutable record). The row is the appendable/addressable unit, so
  # appending a turn is one INSERT and compaction is a seq-range delete,
  # instead of rewriting the whole context on every boundary.
  @messages_schema """
  CREATE TABLE IF NOT EXISTS messages (
    session_id TEXT NOT NULL,
    seq        INTEGER NOT NULL,
    data       BLOB NOT NULL,
    PRIMARY KEY (session_id, seq)
  );
  """

  @handoffs_schema """
  CREATE TABLE IF NOT EXISTS handoffs (
    id                   TEXT PRIMARY KEY,
    source_session_id    TEXT NOT NULL,
    source_workspace     TEXT,
    source_project       TEXT,
    target_project       TEXT,
    title                TEXT NOT NULL,
    content              TEXT NOT NULL,
    status               TEXT NOT NULL, -- draft|reviewed
    created_at           INTEGER NOT NULL,
    updated_at           INTEGER NOT NULL,
    reviewed_at          INTEGER,
    delivered_session_id TEXT
  );
  CREATE INDEX IF NOT EXISTS handoffs_source_session ON handoffs(source_session_id);
  CREATE INDEX IF NOT EXISTS handoffs_created_at ON handoffs(created_at DESC);
  """

  @missing_workspaces_schema """
  CREATE TABLE IF NOT EXISTS missing_workspaces (
    root       TEXT PRIMARY KEY,
    first_seen INTEGER NOT NULL,
    last_seen  INTEGER NOT NULL
  );
  """

  @missing_handoffs_schema """
  CREATE TABLE IF NOT EXISTS missing_handoffs (
    id         TEXT PRIMARY KEY,
    first_seen INTEGER NOT NULL,
    last_seen  INTEGER NOT NULL
  );
  """

  # Schema v8 (ADR 057): read-side session index for phase 02. The derived
  # tables mirror the bindings/sandboxes/checkpoints inside the state BLOB;
  # sessions columns carry list/filter metadata. Rebuilt atomically on save.
  @session_bindings_schema """
  CREATE TABLE IF NOT EXISTS session_bindings (
    session_id    TEXT NOT NULL,
    binding_id    TEXT NOT NULL,
    position      INTEGER NOT NULL,
    workspace_name TEXT,
    project       TEXT,
    root          TEXT,
    manifest_hash TEXT,
    current_flag  INTEGER NOT NULL DEFAULT 0,
    open_flag     INTEGER NOT NULL DEFAULT 1,
    created_at    INTEGER,
    closed_at     INTEGER,
    reason        TEXT,
    sandbox_count INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (session_id, binding_id)
  );
  CREATE INDEX IF NOT EXISTS session_bindings_session ON session_bindings(session_id, position);
  CREATE INDEX IF NOT EXISTS session_bindings_root ON session_bindings(root);
  """

  @session_sandboxes_schema """
  CREATE TABLE IF NOT EXISTS session_sandboxes (
    session_id      TEXT NOT NULL,
    binding_id      TEXT NOT NULL,
    sandbox_id      TEXT NOT NULL,
    position        INTEGER NOT NULL,
    repo            TEXT,
    member          TEXT,
    name            TEXT,
    root            TEXT,
    ownership       TEXT,
    role            TEXT,
    branch          TEXT,
    ref             TEXT,
    head_sha        TEXT,
    checkpoints_count INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (session_id, binding_id, sandbox_id)
  );
  CREATE INDEX IF NOT EXISTS session_sandboxes_session
    ON session_sandboxes(session_id, binding_id, position);
  """

  @session_checkpoints_schema """
  CREATE TABLE IF NOT EXISTS session_checkpoints (
    session_id  TEXT NOT NULL,
    binding_id  TEXT NOT NULL,
    sandbox_id  TEXT NOT NULL,
    seq         INTEGER NOT NULL,
    ref         TEXT,
    commit_sha  TEXT,
    tree_sha    TEXT,
    staged_tree TEXT,
    checkpoint_at INTEGER,
    PRIMARY KEY (session_id, binding_id, sandbox_id, seq)
  );
  CREATE INDEX IF NOT EXISTS session_checkpoints_session
    ON session_checkpoints(session_id, binding_id, sandbox_id, seq);
  """

  # -- Persistence ------------------------------------------------------------

  @doc """
  Persists the session state (atomic upsert). Returns `:ok` or
  `{:error, reason}` — persistence failure never crashes the session;
  the in-memory session stays usable (``R7``).

  ADR 020 slice 3b-ii: the agent view's context lives in the
  `messages` table (one row per message) and the `sessions.state` BLOB
  holds everything BUT the context. Appending a turn writes one message
  row; compaction deletes a seq range. Both the metadata row and the
  message rows are written in ONE transaction, so a crash never leaves
  them disagreeing.
  """
  @spec save(State.t()) :: :ok | {:error, term()}
  def save(%State{} = state) do
    encoded = state.context |> Context.to_list() |> Enum.map(&:erlang.term_to_binary/1)
    base = %{state | context: Context.new()}
    payload = :erlang.term_to_binary({@format_version, base})

    # The metadata row and the message rows must land together or not at
    # all (a half-save is a session that lists but loads with an
    # empty/partial context). Any failure ROLLBACKs: an abandoned open
    # write transaction holds a lock and would wedge later writes.
    result =
      with_db(fn db ->
        transaction(db, fn ->
          with :ok <- write(db, state, payload, encoded),
               :ok <- sync_messages(db, state.id, encoded),
               :ok <- sync_session_index(db, state) do
            :ok
          end
        end)
      end)

    case result do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("session store save failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # size_bytes is the whole session footprint: the metadata BLOB PLUS the
  # message rows it no longer contains (the picker's R13 figure).
  defp write(db, state, payload, encoded_messages) do
    message_bytes = Enum.reduce(encoded_messages, 0, fn b, acc -> acc + byte_size(b) end)
    {workspace_root, workspace_name, project, binding_id} = context_columns(state)
    meta = index_metadata(state)

    sql = """
    INSERT INTO sessions
      (id, format_version, saved_at, model, status,
       workspace_root, workspace_name, project, binding_id, size_bytes,
       title, agent, parent_session_id, lineage_kind, forked_workspace,
       handoff_id, handoff_source_workspace, handoff_source_project,
       binding_count, sandbox_count, checkpoint_count, state)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(id) DO UPDATE SET
      format_version = excluded.format_version,
      saved_at       = excluded.saved_at,
      model          = excluded.model,
      status         = excluded.status,
      workspace_root = excluded.workspace_root,
      workspace_name = excluded.workspace_name,
      project        = excluded.project,
      binding_id     = excluded.binding_id,
      size_bytes     = excluded.size_bytes,
      title          = excluded.title,
      agent          = excluded.agent,
      parent_session_id = excluded.parent_session_id,
      lineage_kind   = excluded.lineage_kind,
      forked_workspace = excluded.forked_workspace,
      handoff_id     = excluded.handoff_id,
      handoff_source_workspace = excluded.handoff_source_workspace,
      handoff_source_project = excluded.handoff_source_project,
      binding_count  = excluded.binding_count,
      sandbox_count  = excluded.sandbox_count,
      checkpoint_count = excluded.checkpoint_count,
      state          = excluded.state
    """

    params = [
      state.id,
      @format_version,
      now_ms(),
      state.model,
      to_string(state.status),
      workspace_root,
      workspace_name,
      project,
      binding_id,
      byte_size(payload) + message_bytes,
      meta.title,
      meta.agent,
      meta.parent_session_id,
      meta.lineage_kind,
      meta.forked_workspace,
      meta.handoff_id,
      meta.handoff_source_workspace,
      meta.handoff_source_project,
      meta.binding_count,
      meta.sandbox_count,
      meta.checkpoint_count,
      {:blob, payload}
    ]

    exec(db, sql, params)
  end

  defp context_columns(%State{} = state) do
    case State.active_binding(state) do
      nil ->
        {nil, nil, nil, nil}

      binding ->
        workspace = binding.workspace

        {binding.root || Workspace.root(workspace), workspace && workspace.name,
         workspace && workspace.project, binding.id}
    end
  end

  defp index_metadata(%State{} = state) do
    bindings = Map.get(state, :bindings) || []

    checkpoint_count =
      Enum.reduce(bindings, 0, fn raw_binding, acc ->
        binding = Binding.from_map(raw_binding)

        acc +
          Enum.reduce(binding.sandboxes, 0, fn raw_sandbox, sum ->
            sandbox = CodingAgent.Core.Workspace.Sandbox.from_map(raw_sandbox)
            sum + length(sandbox.checkpoints)
          end)
      end)

    sandbox_count =
      case State.active_binding(state) do
        %{sandboxes: sandboxes} when is_list(sandboxes) -> length(sandboxes)
        _ -> 0
      end

    agent =
      case Map.get(state, :agent) do
        %{name: name} when is_binary(name) -> name
        _ -> nil
      end

    %{
      title: Map.get(state, :title),
      agent: agent,
      parent_session_id: Map.get(state, :parent_session_id),
      lineage_kind: lineage_kind_column(Map.get(state, :lineage_kind)),
      forked_workspace: Map.get(state, :forked_workspace),
      handoff_id: Map.get(state, :handoff_id),
      handoff_source_workspace: Map.get(state, :handoff_source_workspace),
      handoff_source_project: Map.get(state, :handoff_source_project),
      binding_count: length(bindings),
      sandbox_count: sandbox_count,
      checkpoint_count: checkpoint_count
    }
  end

  defp lineage_kind_column(nil), do: nil
  defp lineage_kind_column(kind) when kind in [:root, :fork, :handoff], do: Atom.to_string(kind)
  defp lineage_kind_column(kind) when is_binary(kind), do: kind
  defp lineage_kind_column(_), do: nil

  defp sync_session_index(db, %State{} = state) do
    with :ok <- exec(db, "DELETE FROM session_checkpoints WHERE session_id = ?", [state.id]),
         :ok <- exec(db, "DELETE FROM session_sandboxes WHERE session_id = ?", [state.id]),
         :ok <- exec(db, "DELETE FROM session_bindings WHERE session_id = ?", [state.id]) do
      bindings = Map.get(state, :bindings) || []
      active_id = Index.active_binding_id(state)

      bindings
      |> Enum.with_index()
      |> Enum.reduce_while(:ok, fn {raw_binding, position}, _acc ->
        case write_binding_index(db, state.id, raw_binding, position, active_id) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp write_binding_index(db, session_id, raw_binding, position, active_id) do
    binding = Binding.from_map(raw_binding)
    workspace = binding.workspace || Workspace.from_root(binding.root)
    binding_id = binding.id || "binding-#{session_id}-#{position}"
    workspace_name = binding.workspace_name || workspace.name
    project = binding.project || workspace.project
    root = binding.root || Workspace.root(workspace)
    manifest_hash = binding.manifest_hash || workspace.manifest_hash
    current = if active_id != nil and binding_id == active_id, do: 1, else: 0
    open = if is_nil(binding.closed_at), do: 1, else: 0
    sandbox_count = length(binding.sandboxes)

    binding_sql = """
    INSERT INTO session_bindings
      (session_id, binding_id, position, workspace_name, project, root,
       manifest_hash, current_flag, open_flag, created_at, closed_at,
       reason, sandbox_count)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    """

    with :ok <-
           exec(db, binding_sql, [
             session_id,
             binding_id,
             position,
             workspace_name,
             project,
             root,
             manifest_hash,
             current,
             open,
             to_ms(binding.created_at),
             to_ms(binding.closed_at),
             reason_text(binding.reason),
             sandbox_count
           ]) do
      binding.sandboxes
      |> Enum.with_index()
      |> Enum.reduce_while(:ok, fn {raw_sandbox, sandbox_position}, _acc ->
        case write_sandbox_index(
               db,
               session_id,
               binding_id,
               raw_sandbox,
               sandbox_position
             ) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp write_sandbox_index(db, session_id, binding_id, raw_sandbox, position) do
    sandbox = CodingAgent.Core.Workspace.Sandbox.from_map(raw_sandbox)
    sandbox_id = sandbox.id || sandbox.repo || sandbox.member || sandbox.name || "sandbox"
    checkpoints = sandbox.checkpoints

    sandbox_sql = """
    INSERT INTO session_sandboxes
      (session_id, binding_id, sandbox_id, position, repo, member, name, root,
       ownership, role, branch, ref, head_sha, checkpoints_count)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    """

    with :ok <-
           exec(db, sandbox_sql, [
             session_id,
             binding_id,
             sandbox_id,
             position,
             sandbox.repo,
             sandbox.member,
             sandbox.name,
             sandbox.root,
             sandbox.ownership,
             sandbox.role,
             sandbox.branch,
             sandbox.ref,
             sandbox.head_sha,
             length(checkpoints)
           ]) do
      checkpoints
      |> Enum.with_index()
      |> Enum.reduce_while(:ok, fn {checkpoint, seq}, _acc ->
        checkpoint_sql = """
        INSERT INTO session_checkpoints
          (session_id, binding_id, sandbox_id, seq, ref, commit_sha, tree_sha,
           staged_tree, checkpoint_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """

        case exec(db, checkpoint_sql, [
               session_id,
               binding_id,
               sandbox_id,
               seq,
               field(checkpoint, :ref),
               field(checkpoint, :commit),
               field(checkpoint, :tree),
               field(checkpoint, :staged_tree),
               field(checkpoint, :at)
             ]) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp field(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp field(_, _), do: nil

  defp reason_text(nil), do: nil
  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  # Bring the stored message rows in line with the in-memory list. The
  # common PREFIX (unchanged bytes at unchanged indexes) is left on disk;
  # everything from the first difference is rewritten with DENSE seqs.
  #
  # Rewriting from the first difference (not just the changed span) keeps
  # `seq` dense and monotonic, which is what ORDER BY seq requires. The
  # rewrite is bounded by the changed suffix: an append rewrites nothing
  # (prefix = all stored rows) and writes only the new messages, while
  # compaction rewrites one summary plus the recent tail (kept short by
  # the compaction boundary). The bulk history — the prefix — is never
  # touched. Correct for every mutation (append, compaction's prefix
  # rewrite, an agent switch replacing the system message in place),
  # because it compares actual bytes.
  defp sync_messages(db, session_id, encoded) do
    case fetch_all(db, "SELECT data FROM messages WHERE session_id = ? ORDER BY seq", [session_id]) do
      {:ok, rows} ->
        stored = Enum.map(rows, fn [data] -> data end)
        prefix = common_prefix_len(stored, encoded)
        tail = Enum.slice(encoded, prefix, length(encoded) - prefix)

        with :ok <- delete_message_range(db, session_id, prefix, length(stored)),
             :ok <- insert_messages(db, session_id, prefix, tail) do
          :ok
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp common_prefix_len(old, new), do: common_prefix_len(old, new, 0)

  defp common_prefix_len([a | old], [a | new], n), do: common_prefix_len(old, new, n + 1)
  defp common_prefix_len(_old, _new, n), do: n

  # [from, to) — an empty range is a no-op
  defp delete_message_range(_db, _session_id, from, to) when to <= from, do: :ok

  defp delete_message_range(db, session_id, from, to) do
    exec(
      db,
      "DELETE FROM messages WHERE session_id = ? AND seq >= ? AND seq < ?",
      [session_id, from, to]
    )
  end

  defp insert_messages(_db, _session_id, _start, []), do: :ok

  defp insert_messages(db, session_id, start, blobs) do
    Enum.reduce_while(Enum.with_index(blobs, start), :ok, fn {blob, seq}, _acc ->
      case exec(
             db,
             "INSERT OR REPLACE INTO messages (session_id, seq, data) VALUES (?, ?, ?)",
             [session_id, seq, {:blob, blob}]
           ) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp now_ms, do: DateTime.to_unix(DateTime.utc_now(), :millisecond)

  # Test seam (like `Session.debug_gate`): insert a raw payload and/or an
  # explicit timestamp, to exercise corrupt/foreign/old-version loads and
  # list ordering without filesystem games. Not part of the store contract.
  @doc false
  @spec debug_put(String.t(), term(), keyword()) :: :ok | {:error, term()}
  def debug_put(id, payload, opts \\ []) do
    blob =
      case Keyword.get(opts, :encode, true) do
        true -> :erlang.term_to_binary(payload)
        false -> payload
      end

    saved_at = Keyword.get(opts, :saved_at, now_ms())

    workspace_root = Keyword.get(opts, :workspace_root) || Keyword.get(opts, :scope_root)
    legacy_scope_root = Keyword.get(opts, :scope_root)

    with_db(fn db ->
      exec(
        db,
        """
        INSERT INTO sessions
          (id, format_version, saved_at, model, status, scope_root,
           workspace_root, workspace_name, project, binding_id, size_bytes, state)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          format_version = excluded.format_version,
          saved_at = excluded.saved_at,
          model = excluded.model,
          status = excluded.status,
          scope_root = excluded.scope_root,
          workspace_root = excluded.workspace_root,
          workspace_name = excluded.workspace_name,
          project = excluded.project,
          binding_id = excluded.binding_id,
          size_bytes = excluded.size_bytes,
          state = excluded.state
        """,
        [
          id,
          Keyword.get(opts, :format_version, @format_version),
          saved_at,
          Keyword.get(opts, :model),
          "idle",
          legacy_scope_root,
          workspace_root,
          Keyword.get(opts, :workspace_name),
          Keyword.get(opts, :project),
          Keyword.get(opts, :binding_id),
          byte_size(blob),
          {:blob, blob}
        ]
      )
    end)
  end

  # Test seam (ADR 020 3b-ii): the stored message-row count, so a test can
  # assert one row per message and that delete/rename keep them consistent.
  @doc false
  @spec debug_message_count(String.t()) :: non_neg_integer()
  def debug_message_count(id) do
    with_db(fn db ->
      case fetch_one(db, "SELECT count(*) FROM messages WHERE session_id = ?", [id]) do
        {:ok, [n]} -> n
        _ -> 0
      end
    end)
  end

  # Test seam (ADR 020 3b-ii): the metadata state exactly as stored, with
  # NO context reattached — proves the split (the BLOB no longer carries
  # the agent view). Not part of the store contract.
  @doc false
  @spec debug_raw_state(String.t()) :: {:ok, State.t()} | {:error, term()}
  def debug_raw_state(id), do: with_db(fn db -> decode_row(db, id) end)

  # Test seam (ADR 020 3b-ii): write a raw message row, to exercise a
  # corrupt agent view without hand-editing a SQLite file.
  @doc false
  @spec debug_put_message(String.t(), non_neg_integer(), term(), keyword()) ::
          :ok | {:error, term()}
  def debug_put_message(session_id, seq, payload, opts \\ []) do
    blob =
      case Keyword.get(opts, :encode, true) do
        true -> :erlang.term_to_binary(payload)
        false -> payload
      end

    with_db(fn db ->
      exec(
        db,
        "INSERT OR REPLACE INTO messages (session_id, seq, data) VALUES (?, ?, ?)",
        [session_id, seq, {:blob, blob}]
      )
    end)
  end

  # Test seam: set a session's `saved_at` (unix ms) for list ordering.
  @doc false
  @spec debug_set_saved_at(String.t(), integer()) :: :ok | {:error, term()}
  def debug_set_saved_at(id, saved_at_ms) do
    with_db(fn db ->
      exec(db, "UPDATE sessions SET saved_at = ? WHERE id = ?", [saved_at_ms, id])
    end)
  end

  # Test seams for the schema version (ADR 020, "Schema versioning"). They
  # let a test plant an old/new store without hand-editing a SQLite file.
  @doc false
  @spec debug_user_version() :: {:ok, non_neg_integer()} | {:error, term()}
  def debug_user_version, do: with_db(fn db -> user_version(db) end)

  @doc false
  @spec debug_set_user_version(non_neg_integer()) :: :ok | {:error, term()}
  def debug_set_user_version(version) when is_integer(version) and version >= 0 do
    result = with_db(fn db -> set_user_version(db, version) end)
    # the migration check runs at OPEN; drop the cached handle so the next
    # operation reopens and reacts to the planted version (the seam's whole
    # point: "an old/new version is seen on the next open")
    invalidate()
    result
  end

  # -- Handoff artifacts (ADR 054) --------------------------------------------

  @handoff_insert_sql """
  INSERT INTO handoffs
    (id, source_session_id, source_workspace, source_workspace_root,
     source_project, target_project, target_workspace_root,
     title, content, status, created_at, updated_at, reviewed_at,
     delivered_session_id)
  VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  """

  @doc """
  Updates an existing non-reserved artifact's editable fields. The WHERE
  clause makes the write a compare-and-set against a concurrent delivery
  reservation/completion: a stale `review/2` or `update/2` snapshot can
  never overwrite a `delivering` reservation or a delivered marker.
  """
  @spec update_handoff(Artifact.t()) :: :ok | {:error, term()}
  def update_handoff(%Artifact{} = artifact) do
    with_db(fn db ->
      sql = """
      UPDATE handoffs
      SET title = ?, content = ?, target_project = ?, status = ?,
          updated_at = ?, reviewed_at = ?
      WHERE id = ? AND status != 'delivering' AND delivered_session_id IS NULL
      """

      params = [
        artifact.title,
        artifact.content,
        artifact.target_project,
        to_string(artifact.status),
        to_ms(artifact.updated_at),
        to_ms(artifact.reviewed_at),
        artifact.id
      ]

      case exec_with_changes(db, sql, params) do
        {:ok, 1} -> :ok
        {:ok, 0} -> handoff_update_conflict(db, artifact.id)
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp handoff_update_conflict(db, id) do
    case fetch_one(db, "SELECT status, delivered_session_id FROM handoffs WHERE id = ?", [id]) do
      {:ok, nil} ->
        {:error, :enoent}

      {:ok, ["delivering", _]} ->
        {:error, :delivery_in_progress}

      {:ok, [_, delivered]} when is_binary(delivered) and delivered != "" ->
        {:error, :already_delivered}

      {:ok, [status, _]} ->
        case decode_handoff_status(status) do
          {:ok, atom} -> {:error, {:not_reviewed, atom}}
          {:error, _} -> {:error, :corrupt_handoff}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Insert-only artifact create used by `Handoff.draft/2`. Refuses an existing
  id, including a draft or delivered artifact, instead of overwriting it.
  """
  @spec insert_handoff(Artifact.t()) :: :ok | {:error, term()}
  def insert_handoff(%Artifact{} = artifact) do
    result =
      with_db(fn db ->
        case fetch_one(db, "SELECT 1 FROM handoffs WHERE id = ?", [artifact.id]) do
          {:ok, nil} -> exec(db, @handoff_insert_sql, handoff_params(artifact))
          {:ok, _row} -> {:error, :exists}
          {:error, reason} -> {:error, reason}
        end
      end)

    case result do
      :ok ->
        :ok

      {:error, :exists} ->
        {:error, :exists}

      {:error, reason} ->
        Logger.warning("handoff store insert failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp handoff_params(%Artifact{} = artifact) do
    [
      artifact.id,
      artifact.source_session_id,
      artifact.source_workspace,
      artifact.source_workspace_root,
      artifact.source_project,
      artifact.target_project,
      artifact.target_workspace_root,
      artifact.title,
      artifact.content,
      to_string(artifact.status),
      to_ms(artifact.created_at),
      to_ms(artifact.updated_at),
      to_ms(artifact.reviewed_at),
      artifact.delivered_session_id
    ]
  end

  @doc """
  Atomically reserves a reviewed artifact for one delivery by moving it to
  the transient `delivering` state and returns the reserved artifact from
  the same store operation, so the delivery uses the current title/content.
  A concurrent delivery gets `{:error, :delivery_in_progress}` (or
  `:already_delivered`). An expired reservation lease is taken over.
  """
  @spec reserve_handoff(String.t(), DateTime.t(), non_neg_integer()) ::
          {:ok, Artifact.t()} | {:error, term()}
  def reserve_handoff(id, now \\ DateTime.utc_now(), lease_ms \\ @handoff_delivery_lease_ms)
      when is_binary(id) and is_struct(now, DateTime) and is_integer(lease_ms) and lease_ms >= 0 do
    with_db(fn db ->
      now_ms = to_ms(now)
      cutoff = now_ms - lease_ms

      case fetch_one(db, "SELECT #{@handoff_columns} FROM handoffs WHERE id = ?", [id]) do
        {:ok, nil} ->
          {:error, :enoent}

        {:ok, row} ->
          with {:ok, %Artifact{} = artifact} <- decode_handoff(row) do
            cond do
              is_binary(artifact.delivered_session_id) and artifact.delivered_session_id != "" ->
                {:error, :already_delivered}

              artifact.status == :reviewed ->
                take_handoff_reservation(db, id, now_ms, cutoff)

              artifact.status == :delivering ->
                if expired_delivery?(artifact.updated_at, cutoff),
                  do: take_handoff_reservation(db, id, now_ms, cutoff),
                  else: {:error, :delivery_in_progress}

              true ->
                {:error, {:not_reviewed, artifact.status}}
            end
          end

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  defp expired_delivery?(nil, _cutoff), do: true

  defp expired_delivery?(%DateTime{} = updated_at, cutoff),
    do: to_ms(updated_at) <= cutoff

  defp take_handoff_reservation(db, id, now_ms, cutoff) do
    sql = """
    UPDATE handoffs
    SET status = 'delivering', updated_at = ?
    WHERE id = ? AND delivered_session_id IS NULL
      AND (
        status = 'reviewed'
        OR (status = 'delivering' AND (updated_at IS NULL OR updated_at <= ?))
      )
    """

    case exec_with_changes(db, sql, [now_ms, id, cutoff]) do
      {:ok, 1} ->
        case fetch_one(db, "SELECT #{@handoff_columns} FROM handoffs WHERE id = ?", [id]) do
          {:ok, row} when row != nil -> decode_handoff(row)
          {:ok, nil} -> {:error, :enoent}
          {:error, reason} -> {:error, reason}
        end

      {:ok, 0} ->
        handoff_update_conflict(db, id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Rolls back expired `delivering` reservations to `reviewed`. Called by the
  reaper and available to hosts/tests for crash recovery; returns the number
  of recovered reservations.
  """
  @spec recover_stale_handoffs(DateTime.t(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def recover_stale_handoffs(
        now \\ DateTime.utc_now(),
        lease_ms \\ @handoff_delivery_lease_ms
      )
      when is_struct(now, DateTime) and is_integer(lease_ms) and lease_ms >= 0 do
    now_ms = to_ms(now)
    cutoff = now_ms - lease_ms

    with_db(fn db ->
      sql = """
      UPDATE handoffs
      SET status = 'reviewed', updated_at = ?
      WHERE status = 'delivering' AND delivered_session_id IS NULL
        AND (updated_at IS NULL OR updated_at <= ?)
      """

      case exec_with_changes(db, sql, [now_ms, cutoff]) do
        {:ok, changes} -> {:ok, changes}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Rolls back an unfinished delivery reservation only if it is still the
  reservation identified by `reservation_at` (the `updated_at` token
  returned by `reserve_handoff/1`).
  """
  @spec release_handoff(String.t(), DateTime.t()) :: :ok | {:error, term()}
  def release_handoff(id, %DateTime{} = reservation_at) when is_binary(id) do
    reservation_ms = to_ms(reservation_at)

    with_db(fn db ->
      sql = """
      UPDATE handoffs
      SET status = 'reviewed', updated_at = ?
      WHERE id = ? AND status = 'delivering' AND delivered_session_id IS NULL
        AND updated_at = ?
      """

      case exec_with_changes(db, sql, [now_ms(), id, reservation_ms]) do
        {:ok, 1} -> :ok
        {:ok, 0} -> handoff_reservation_conflict(db, id, reservation_ms)
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Completes the current reserved delivery: marks it delivered with the target
  workspace root and returns the status to `reviewed`. `reservation_at` is the
  fencing token returned by `reserve_handoff/1`; a late completion from an
  expired/taken-over reservation is rejected with `{:error, :stale_reservation}`
  and cannot overwrite the newer reservation or delivered marker.
  """
  @spec complete_handoff(
          String.t(),
          String.t(),
          String.t() | nil,
          DateTime.t(),
          DateTime.t()
        ) :: :ok | {:error, term()}
  def complete_handoff(
        id,
        session_id,
        target_root,
        %DateTime{} = reservation_at,
        now \\ DateTime.utc_now()
      )
      when is_binary(id) and is_binary(session_id) do
    reservation_ms = to_ms(reservation_at)

    with_db(fn db ->
      sql = """
      UPDATE handoffs
      SET status = 'reviewed', delivered_session_id = ?,
          target_workspace_root = ?, updated_at = ?
      WHERE id = ? AND status = 'delivering' AND delivered_session_id IS NULL
        AND updated_at = ?
      """

      params = [session_id, target_root, to_ms(now), id, reservation_ms]

      case exec_with_changes(db, sql, params) do
        {:ok, 1} -> :ok
        {:ok, 0} -> handoff_reservation_conflict(db, id, reservation_ms)
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp handoff_reservation_conflict(db, id, reservation_ms) do
    case fetch_one(
           db,
           "SELECT status, delivered_session_id, updated_at FROM handoffs WHERE id = ?",
           [id]
         ) do
      {:ok, nil} ->
        {:error, :enoent}

      {:ok, [_status, delivered, _updated]}
      when is_binary(delivered) and delivered != "" ->
        {:error, :already_delivered}

      {:ok, ["delivering", _delivered, ^reservation_ms]} ->
        {:error, :not_reserved}

      {:ok, ["delivering", _delivered, _updated]} ->
        {:error, :stale_reservation}

      {:ok, [status, _delivered, _updated]} ->
        case decode_handoff_status(status) do
          {:ok, _atom} -> {:error, :not_reserved}
          {:error, _} -> {:error, :corrupt_handoff}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Loads one handoff artifact, fail-closed on missing/corrupt rows."
  @spec get_handoff(String.t()) :: {:ok, Artifact.t()} | {:error, term()}
  def get_handoff(id) when is_binary(id) do
    case with_db(fn db ->
           fetch_one(db, "SELECT #{@handoff_columns} FROM handoffs WHERE id = ?", [id])
         end) do
      {:ok, nil} ->
        {:error, :enoent}

      {:ok, row} ->
        decode_handoff(row)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Lists handoff artifacts newest first; optional source/status filters."
  @spec list_handoffs(keyword()) :: [Artifact.t()]
  def list_handoffs(opts \\ []) do
    source = Keyword.get(opts, :source_session_id)
    status = Keyword.get(opts, :status)

    case with_db(fn db ->
           fetch_all(
             db,
             "SELECT #{@handoff_columns} FROM handoffs ORDER BY created_at DESC, id DESC",
             []
           )
         end) do
      {:ok, rows} ->
        rows
        |> Enum.flat_map(fn row ->
          case decode_handoff(row) do
            {:ok, artifact} -> [artifact]
            {:error, _} -> []
          end
        end)
        |> Enum.filter(fn artifact ->
          (is_nil(source) or artifact.source_session_id == source) and
            (is_nil(status) or artifact.status == status)
        end)

      _ ->
        []
    end
  end

  @doc "Deletes a handoff artifact."
  @spec delete_handoff(String.t()) :: :ok | {:error, term()}
  def delete_handoff(id) when is_binary(id) do
    with_db(fn db -> exec(db, "DELETE FROM handoffs WHERE id = ?", [id]) end)
  end

  @doc "Deletes handoff artifacts associated with a workspace root (source or target)."
  @spec delete_handoffs_for_workspace(String.t()) :: :ok | {:error, term()}
  def delete_handoffs_for_workspace(root) when is_binary(root) do
    root = Path.expand(root)

    with_db(fn db ->
      exec(
        db,
        """
        DELETE FROM handoffs
        WHERE source_workspace_root = ?
           OR target_workspace_root = ?
           OR source_session_id IN (SELECT id FROM sessions WHERE workspace_root = ?)
           OR delivered_session_id IN (SELECT id FROM sessions WHERE workspace_root = ?)
        """,
        [root, root, root, root]
      )
    end)
  end

  defp decode_handoff([
         id,
         source_session_id,
         source_workspace,
         source_workspace_root,
         source_project,
         target_project,
         target_workspace_root,
         title,
         content,
         status,
         created_at,
         updated_at,
         reviewed_at,
         delivered_session_id
       ]) do
    with {:ok, status} <- decode_handoff_status(status),
         {:ok, created_at} <- from_ms(created_at),
         {:ok, updated_at} <- from_ms(updated_at),
         {:ok, reviewed_at} <- from_ms(reviewed_at) do
      {:ok,
       %Artifact{
         id: id,
         source_session_id: source_session_id,
         source_workspace: source_workspace,
         source_workspace_root: source_workspace_root,
         source_project: source_project,
         target_project: target_project,
         target_workspace_root: target_workspace_root,
         title: title,
         content: content,
         status: status,
         created_at: created_at,
         updated_at: updated_at,
         reviewed_at: reviewed_at,
         delivered_session_id: delivered_session_id
       }}
    end
  end

  defp decode_handoff(_row), do: {:error, :corrupt_handoff}

  defp decode_handoff_status("draft"), do: {:ok, :draft}
  defp decode_handoff_status("reviewed"), do: {:ok, :reviewed}
  defp decode_handoff_status("delivering"), do: {:ok, :delivering}
  defp decode_handoff_status(other), do: {:error, {:corrupt_handoff_status, other}}

  defp to_ms(nil), do: nil
  defp to_ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)
  defp from_ms(nil), do: {:ok, nil}
  defp from_ms(ms) when is_integer(ms), do: {:ok, DateTime.from_unix!(ms, :millisecond)}
  defp from_ms(other), do: {:error, {:corrupt_handoff_time, other}}

  # -- Missing workspace tracking (grace period, ADR 055) ----------------------

  @doc "Records that `root` is missing now, preserving the first-seen timestamp."
  @spec mark_missing_workspace(String.t(), DateTime.t()) ::
          {:ok, %{root: String.t(), first_seen: DateTime.t(), last_seen: DateTime.t()}}
          | {:error, term()}
  def mark_missing_workspace(root, now \\ DateTime.utc_now()) when is_binary(root) do
    root = Path.expand(root)
    now_ms = DateTime.to_unix(now, :millisecond)

    with_db(fn db ->
      with :ok <-
             exec(
               db,
               """
               INSERT INTO missing_workspaces (root, first_seen, last_seen)
               VALUES (?, ?, ?)
               ON CONFLICT(root) DO UPDATE SET last_seen = excluded.last_seen
               """,
               [root, now_ms, now_ms]
             ),
           {:ok, [first_seen, last_seen]} <-
             fetch_one(
               db,
               "SELECT first_seen, last_seen FROM missing_workspaces WHERE root = ?",
               [root]
             ),
           {:ok, first_seen} <- from_ms(first_seen),
           {:ok, last_seen} <- from_ms(last_seen) do
        {:ok, %{root: root, first_seen: first_seen, last_seen: last_seen}}
      end
    end)
  end

  @doc "All tracked missing workspaces."
  @spec list_missing_workspaces() ::
          {:ok, [%{root: String.t(), first_seen: DateTime.t(), last_seen: DateTime.t()}]}
          | {:error, term()}
  def list_missing_workspaces do
    with_db(fn db ->
      with {:ok, rows} <-
             fetch_all(
               db,
               "SELECT root, first_seen, last_seen FROM missing_workspaces ORDER BY root",
               []
             ) do
        Enum.reduce_while(rows, {:ok, []}, fn [root, first_seen, last_seen], {:ok, acc} ->
          with {:ok, first_seen} <- from_ms(first_seen),
               {:ok, last_seen} <- from_ms(last_seen) do
            {:cont, {:ok, [%{root: root, first_seen: first_seen, last_seen: last_seen} | acc]}}
          else
            error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, list} -> {:ok, Enum.reverse(list)}
          error -> error
        end
      end
    end)
  end

  @doc "Forgets a tracked missing workspace (it reappeared or has no data left)."
  @spec clear_missing_workspace(String.t()) :: :ok | {:error, term()}
  def clear_missing_workspace(root) when is_binary(root) do
    with_db(fn db ->
      exec(db, "DELETE FROM missing_workspaces WHERE root = ?", [Path.expand(root)])
    end)
  end

  @doc "Records a legacy rootless orphan handoff artifact as missing now."
  @spec mark_missing_handoff(String.t(), DateTime.t()) ::
          {:ok, %{id: String.t(), first_seen: DateTime.t(), last_seen: DateTime.t()}}
          | {:error, term()}
  def mark_missing_handoff(id, now \\ DateTime.utc_now()) when is_binary(id) do
    now_ms = DateTime.to_unix(now, :millisecond)

    with_db(fn db ->
      with :ok <-
             exec(
               db,
               """
               INSERT INTO missing_handoffs (id, first_seen, last_seen)
               VALUES (?, ?, ?)
               ON CONFLICT(id) DO UPDATE SET last_seen = excluded.last_seen
               """,
               [id, now_ms, now_ms]
             ),
           {:ok, [first_seen, last_seen]} <-
             fetch_one(
               db,
               "SELECT first_seen, last_seen FROM missing_handoffs WHERE id = ?",
               [id]
             ),
           {:ok, first_seen} <- from_ms(first_seen),
           {:ok, last_seen} <- from_ms(last_seen) do
        {:ok, %{id: id, first_seen: first_seen, last_seen: last_seen}}
      end
    end)
  end

  @doc "All tracked missing legacy orphan handoff artifacts."
  @spec list_missing_handoffs() ::
          {:ok, [%{id: String.t(), first_seen: DateTime.t(), last_seen: DateTime.t()}]}
          | {:error, term()}
  def list_missing_handoffs do
    with_db(fn db ->
      with {:ok, rows} <-
             fetch_all(
               db,
               "SELECT id, first_seen, last_seen FROM missing_handoffs ORDER BY id",
               []
             ) do
        Enum.reduce_while(rows, {:ok, []}, fn [id, first_seen, last_seen], {:ok, acc} ->
          with {:ok, first_seen} <- from_ms(first_seen),
               {:ok, last_seen} <- from_ms(last_seen) do
            {:cont, {:ok, [%{id: id, first_seen: first_seen, last_seen: last_seen} | acc]}}
          else
            error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, list} -> {:ok, Enum.reverse(list)}
          error -> error
        end
      end
    end)
  end

  @doc "Forgets a tracked missing orphan handoff artifact."
  @spec clear_missing_handoff(String.t()) :: :ok | {:error, term()}
  def clear_missing_handoff(id) when is_binary(id) do
    with_db(fn db ->
      exec(db, "DELETE FROM missing_handoffs WHERE id = ?", [id])
    end)
  end

  # -- The display view (ADR 020) ---------------------------------------------

  @typedoc "A display-view kind. `text` is plain text (the rendered form)."
  @type display_kind :: :user | :assistant | :reasoning | :tool | :info | :summary | :handoff

  @doc """
  Appends one display event to a session, append-only (ADR 020). The
  display view is the immutable record of what the user saw; compaction
  never touches it. `meta` is an optional term for kind-specific extras
  (e.g. a tool name).

  Best-effort like `save/1`: a write failure logs and returns
  `{:error, _}`, never crashing the turn (``R7``).
  """
  @spec append_display(String.t(), display_kind(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def append_display(session_id, kind, text, opts \\ []) do
    agent = Keyword.get(opts, :agent)
    meta = Keyword.get(opts, :meta)
    meta_bin = if meta == nil, do: nil, else: :erlang.term_to_binary(meta)

    result =
      with_db(fn db ->
        exec(
          db,
          """
          INSERT INTO display (session_id, seq, kind, text, agent, meta)
          VALUES (?, (SELECT COALESCE(MAX(seq), -1) + 1 FROM display WHERE session_id = ?), ?, ?, ?, ?)
          """,
          [session_id, session_id, to_string(kind), text, agent, meta_bin]
        )
      end)

    case result do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("display append failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Copies the immutable display view from one session to another (used by
  Fork so the copied conversation is visible in the picker/export without
  modifying the source session). Best effort like other display writes.
  """
  @spec copy_display(String.t(), String.t()) :: :ok | {:error, term()}
  def copy_display(source_id, target_id)
      when is_binary(source_id) and is_binary(target_id) do
    with_db(fn db ->
      exec(
        db,
        """
        INSERT OR REPLACE INTO display (session_id, seq, kind, text, agent, meta)
        SELECT ?, seq, kind, text, agent, meta
        FROM display WHERE session_id = ?
        """,
        [target_id, source_id]
      )
    end)
  end

  @doc """
  The display view for a session, oldest first. The `text` is plain
  text; `meta` is decoded back to a term. Reads the immutable record —
  used to render a resumed transcript.
  """
  @spec display(String.t()) :: [map()]
  def display(session_id) do
    case with_db(fn db ->
           fetch_all(
             db,
             "SELECT seq, kind, text, agent, meta FROM display WHERE session_id = ? ORDER BY seq",
             [session_id]
           )
         end) do
      {:ok, rows} -> Enum.map(rows, &to_display_entry/1)
      _ -> []
    end
  end

  @doc """
  Store-wide full-text search over the display view (ADR 020 ``S1``: "in
  which sessions did I touch X"). Case-insensitive substring match
  (SQLite ``LIKE``), newest session first, matches oldest-first within a
  session. Returns one entry per MATCHING session:

      %{id, saved_at, model, status, workspace_root, workspace_name, project,
        binding_id, size, matches: [%{seq, kind, text, agent}]}

  Only the display view is searched — the immutable, plain-text record
  the user actually saw. The agent view is not grepped by design
  (``S4``/*encoding decision*). An empty/blank query returns `[]` rather
  than every row.
  """
  @spec search(String.t()) :: [map()]
  def search(query) when is_binary(query) do
    case String.trim(query) do
      "" ->
        []

      needle ->
        pattern = "%" <> escape_like(needle) <> "%"

        case with_db(fn db ->
               fetch_all(
                 db,
                 """
                 SELECT s.id, s.saved_at, s.model, s.status,
                        s.workspace_root, s.workspace_name, s.project, s.binding_id,
                        s.size_bytes, d.seq, d.kind, d.text, d.agent
                 FROM display d
                 JOIN sessions s ON s.id = d.session_id
                 WHERE d.text LIKE ? ESCAPE '\\'
                 ORDER BY s.saved_at DESC, d.seq ASC
                 """,
                 [pattern]
               )
             end) do
          {:ok, rows} -> group_matches(rows)
          _ -> []
        end
    end
  end

  # LIKE wildcards in the QUERY are literals, not operators: a search for
  # "100%" must not match everything. Escape the wildcard and the escape
  # char itself (paired with the ESCAPE '\' clause).
  defp escape_like(text) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp group_matches(rows) do
    rows
    |> Enum.reduce([], fn [
                            id,
                            saved_at,
                            model,
                            status,
                            workspace_root,
                            workspace_name,
                            project,
                            binding_id,
                            size,
                            seq,
                            kind,
                            text,
                            agent
                          ],
                          acc ->
      match = %{seq: seq, kind: to_display_kind(kind), text: text, agent: agent}

      case acc do
        [%{id: ^id} = head | rest] ->
          [%{head | matches: head.matches ++ [match]} | rest]

        _ ->
          [
            to_search_entry(
              id,
              saved_at,
              model,
              status,
              {workspace_root, workspace_name, project, binding_id},
              size,
              match
            )
            | acc
          ]
      end
    end)
    |> Enum.reverse()
  end

  defp to_search_entry(
         id,
         saved_at,
         model,
         status,
         {workspace_root, workspace_name, project, binding_id},
         size,
         match
       ) do
    %{
      id: id,
      saved_at: DateTime.from_unix!(saved_at, :millisecond),
      model: model,
      status: to_status(status),
      workspace_root: workspace_root,
      workspace_name: workspace_name,
      project: project,
      binding_id: binding_id,
      size: size || 0,
      matches: [match]
    }
  end

  # Test seam: write a display row with an arbitrary kind, to exercise
  # the unknown-kind degrade path.
  @doc false
  @spec debug_put_display(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def debug_put_display(session_id, kind, text) do
    with_db(fn db ->
      exec(
        db,
        "INSERT INTO display (session_id, seq, kind, text) VALUES (?, (SELECT COALESCE(MAX(seq), -1) + 1 FROM display WHERE session_id = ?), ?, ?)",
        [session_id, session_id, kind, text]
      )
    end)
  end

  defp to_display_entry([seq, kind, text, agent, meta_bin]) do
    %{
      seq: seq,
      kind: to_display_kind(kind),
      text: text,
      agent: agent,
      meta: decode_meta(meta_bin)
    }
  end

  # an unknown kind must not mint an atom from stored text; degrade to
  # :info (the harmless display kind) instead
  defp to_display_kind(kind) when kind in ~w(user assistant reasoning tool info summary handoff),
    do: String.to_existing_atom(kind)

  defp to_display_kind(_), do: :info

  defp decode_meta(nil), do: nil

  defp decode_meta(bin) when is_binary(bin) do
    :erlang.binary_to_term(bin)
  rescue
    _ -> nil
  end

  @doc """
  Loads a persisted session. Fail-closed: anything unexpected — missing
  row, corrupt BLOB, wrong version — is an error tuple, never a half
  state.
  """
  @spec load(String.t()) :: {:ok, State.t()} | {:error, term()}
  def load(id), do: with_db(fn db -> decode_row_with_context(db, id) end)

  # The stored BLOB is the term_to_binary of {version, state}, where the
  # state carries NO context (ADR 020 3b-ii): the messages live in their
  # own rows and are reattached by `decode_row/2`. Anything else (corrupt
  # bytes, foreign payload, wrong version — including a pre-3b-ii v1 blob
  # whose context would otherwise be silently empty) fails closed.
  # No [:safe]: a saved session legitimately contains provider atoms a new
  # VM has not interned (see the 4a lesson) — the trust domain is the
  # user's own store file, like .env/.bashrc.
  defp decode(blob) when is_binary(blob) do
    case :erlang.binary_to_term(blob) do
      {@format_version, %State{} = state} ->
        State.restore(state)

      # Lazy migration (ADR 050): v2 snapshots carried `scope_root`;
      # State.restore/1 turns it into a workspace + sandbox + binding.
      {2, %State{} = state} ->
        State.restore(state)

      {version, _} ->
        {:error, {:not_a_session_file, version}}

      other ->
        {:error, {:not_a_session_file, inspect(other)}}
    end
  rescue
    e -> {:error, {:corrupt_session, Exception.message(e)}}
  end

  defp decode(_), do: {:error, :corrupt_session}

  # Rebuild a session: the metadata state from its BLOB, the context from
  # the message rows. A message row that will not decode is a corrupt
  # session (fail closed) — never a silently truncated context.
  defp decode_row_with_context(db, id) do
    with {:ok, state} <- decode_row(db, id),
         {:ok, messages} <- read_messages(db, id) do
      {:ok, %{state | context: Context.new(messages)}}
    end
  end

  defp read_messages(db, id) do
    case fetch_all(db, "SELECT data FROM messages WHERE session_id = ? ORDER BY seq", [id]) do
      {:ok, rows} ->
        Enum.reduce_while(rows, {:ok, []}, fn [blob], {:ok, acc} ->
          case decode_message(blob) do
            {:ok, msg} -> {:cont, {:ok, [msg | acc]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
        |> case do
          {:ok, rev} -> {:ok, Enum.reverse(rev)}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_message(blob) when is_binary(blob) do
    case :erlang.binary_to_term(blob) do
      %ReqLLM.Message{} = msg -> {:ok, msg}
      other -> {:error, {:corrupt_message, inspect(other, printable_limit: 60)}}
    end
  rescue
    e -> {:error, {:corrupt_message, Exception.message(e)}}
  end

  defp decode_message(_), do: {:error, :corrupt_message}

  @doc """
  Every persisted session id. Used by the checkpoint reconciliation pass
  (review N54): a ref whose session id is not among these (and is not
  live) is an orphan.

  Returns an error when the store cannot be read — never an empty list:
  the sweep must skip, not conclude that no session exists (review N124).
  """
  @spec ids() :: {:ok, [String.t()]} | {:error, term()}
  def ids do
    with {:ok, rows} <- with_db(fn db -> fetch_all(db, "SELECT id FROM sessions", []) end) do
      {:ok, Enum.map(rows, fn [id] -> id end)}
    end
  end

  @doc """
  Resolves a session id that may be a PREFIX (unique): "1730" matches
  "tui-1730..." when exactly one session does. Ambiguous and missing
  ids are errors — never guesses (fail-closed, like load/1).
  """
  @spec resolve_id(String.t()) :: {:ok, String.t()} | {:error, term()}
  def resolve_id(id) do
    with_db(fn db ->
      case fetch_all(db, "SELECT id FROM sessions", []) do
        {:ok, rows} ->
          ids = Enum.map(rows, fn [id] -> id end)

          matching =
            Enum.filter(ids, fn s ->
              s == id or String.starts_with?(s, id) or String.ends_with?(s, id)
            end)

          case matching do
            [found] -> {:ok, found}
            [] -> {:error, :enoent}
            many -> {:error, {:ambiguous_id, many}}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  @doc """
  Deletes a persisted session (best effort): its row, its message rows
  and display rows (no orphans), its scratch directory (ADR 022), and its
  git checkpoint refs (ADR 036).
  """
  @spec delete(String.t()) :: :ok
  def delete(id) do
    # Read the state BEFORE the row goes, so the checkpoint refs (which
    # live in the sandbox repo, not the store) can be dropped with the
    # right sandbox root. Best effort: an unreadable/missing session has no
    # refs to clean.
    checkpoints = checkpoints_for_cleanup(id)

    with_db(fn db ->
      _ = exec(db, "DELETE FROM messages WHERE session_id = ?", [id])
      _ = exec(db, "DELETE FROM display WHERE session_id = ?", [id])
      _ = exec(db, "DELETE FROM session_checkpoints WHERE session_id = ?", [id])
      _ = exec(db, "DELETE FROM session_sandboxes WHERE session_id = ?", [id])
      _ = exec(db, "DELETE FROM session_bindings WHERE session_id = ?", [id])

      _ =
        exec(db, "DELETE FROM handoffs WHERE source_session_id = ? OR delivered_session_id = ?", [
          id,
          id
        ])

      _ = exec(db, "DELETE FROM sessions WHERE id = ?", [id])
      :ok
    end)

    Scratch.remove_session(id)
    drop_checkpoints(checkpoints)
    :ok
  end

  # The (sandbox root, checkpoint) pairs a session's refs need to be dropped:
  # every sandbox of every binding, with the legacy top-level mirror as a
  # fallback for states predating bindings.
  defp checkpoints_for_cleanup(id) do
    case load(id) do
      {:ok, %State{} = state} ->
        from_sandboxes =
          state.bindings
          |> Enum.flat_map(fn binding -> binding.sandboxes end)
          |> Enum.filter(fn sandbox ->
            is_binary(sandbox.root) and sandbox.checkpoints != []
          end)
          |> Enum.map(fn sandbox ->
            %{root: sandbox.root, checkpoints: sandbox.checkpoints}
          end)

        cond do
          from_sandboxes != [] ->
            from_sandboxes

          is_binary(State.root(state)) and state.checkpoints != [] ->
            [%{root: State.root(state), checkpoints: state.checkpoints}]

          true ->
            nil
        end

      # Never persisted (a `persist?: false` session, e.g. a subagent):
      # there is no state, and therefore no refs. Benign, silent.
      {:error, :enoent} ->
        nil

      # The state exists but would not decode. This must not look like
      # "no refs" (review N55): a corrupt/foreign state may hold refs this
      # call can no longer name, so they would leak silently. Loud at
      # warning — the same level as this module's sibling failures (review
      # N62) — and the reconciliation pass (Checkpoint.reconcile/2, run off
      # the next session start) is the backstop this names.
      other ->
        Logger.warning(
          "checkpoint refs not cleaned for #{id}: state unreadable " <>
            "(#{inspect(other)}); reconciliation will collect them"
        )

        nil
    end
  end

  # Best effort: a repo that is gone (or a host without git) must not make
  # deleting a session fail.
  defp drop_checkpoints(nil), do: :ok

  defp drop_checkpoints(%{root: root, checkpoints: cps}),
    do: drop_checkpoints([%{root: root, checkpoints: cps}])

  defp drop_checkpoints(list) when is_list(list) do
    Enum.each(list, fn %{root: root, checkpoints: cps} ->
      scope = %{root: root}
      Enum.each(cps, &CodingAgent.Core.Checkpoint.drop(scope, &1))
    end)

    :ok
  end

  @doc """
  Renames a persisted session (one transaction: re-id the row, move the
  scratch). Intended for idle sessions — a live one keeps running under
  its old id and re-saves it on the next turn. Returns
  `{:ok, new_id}` or `{:error, reason}`.
  """
  def rename(id, new_id) when is_binary(new_id) do
    new_id = String.trim(new_id)

    cond do
      new_id == "" or new_id == id ->
        {:error, :invalid_name}

      # an id must stay a plain name (no path traversal, no hidden-file
      # collision); it is a primary key, but the scratch path derives from
      # it, so the guard stays explicit.
      not safe_id?(new_id) ->
        {:error, :invalid_name}

      true ->
        do_rename(id, new_id)
    end
  end

  # Re-id the row in one connection: refuse a collision, load the old
  # state, upsert under the new id, delete the old row and move the
  # scratch.
  #
  # Telling a live process under the old id (`Session.notify_renamed/2`)
  # happens AFTER the call returns, i.e. OUTSIDE the store process.
  # `with_db` runs its fun INSIDE the Store GenServer, and that
  # notification is a synchronous call into the session — which calls
  # `Store.save/1` from inside its own `handle_call` while a turn runs.
  # Notifying from in there is a lock inversion (Store -> Session while
  # the Session -> Store) with `:infinity` waits on both sides: a rename
  # of a live session deadlocks the store behind it.
  defp do_rename(id, new_id) do
    result =
      with_db(fn db ->
        case fetch_one(db, "SELECT 1 FROM sessions WHERE id = ?", [new_id]) do
          {:ok, row} when row != nil ->
            {:error, :exists}

          {:ok, nil} ->
            rename_row(db, id, new_id)

          {:error, reason} ->
            {:error, reason}
        end
      end)

    case result do
      {:ok, renamed} ->
        CodingAgent.Core.Session.notify_renamed(id, renamed)
        {:ok, renamed}

      other ->
        other
    end
  end

  defp rename_row(db, id, new_id) do
    case decode_row_with_context(db, id) do
      {:ok, state} ->
        new_state = rename_state_scratch(struct!(state, id: new_id), new_id)

        encoded =
          new_state.context |> Context.to_list() |> Enum.map(&:erlang.term_to_binary/1)

        base = %{new_state | context: Context.new()}

        with :ok <-
               write(db, new_state, :erlang.term_to_binary({@format_version, base}), encoded),
             :ok <- sync_session_index(db, new_state),
             # the messages and display views are keyed by session_id too:
             # re-key them so a rename never orphans either view
             :ok <-
               exec(db, "UPDATE messages SET session_id = ? WHERE session_id = ?", [new_id, id]),
             :ok <-
               exec(db, "UPDATE display SET session_id = ? WHERE session_id = ?", [new_id, id]),
             :ok <-
               exec(
                 db,
                 "UPDATE handoffs SET source_session_id = ? WHERE source_session_id = ?",
                 [new_id, id]
               ),
             :ok <-
               exec(
                 db,
                 "UPDATE handoffs SET delivered_session_id = ? WHERE delivered_session_id = ?",
                 [new_id, id]
               ),
             # the index rows for the old id are replaced by the write above
             # under new_id; remove the old-id mirror rows.
             :ok <- exec(db, "DELETE FROM session_checkpoints WHERE session_id = ?", [id]),
             :ok <- exec(db, "DELETE FROM session_sandboxes WHERE session_id = ?", [id]),
             :ok <- exec(db, "DELETE FROM session_bindings WHERE session_id = ?", [id]),
             :ok <- exec(db, "DELETE FROM sessions WHERE id = ?", [id]) do
          Scratch.move_session(id, new_id)
          {:ok, new_id}
        end

      {:error, :enoent} ->
        {:error, :enoent}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp rename_state_scratch(%State{} = state, new_id) do
    bindings =
      state.bindings
      |> Enum.with_index()
      |> Enum.map(fn {binding, index} ->
        single_sandbox? = length(binding.sandboxes) == 1

        sandboxes =
          Enum.map(binding.sandboxes, fn sandbox ->
            %{
              sandbox
              | scratch:
                  Scratch.for_binding(new_id, binding.id, sandbox.id,
                    first_binding: index == 0,
                    single_sandbox: single_sandbox?
                  )
            }
          end)

        %{binding | sandboxes: sandboxes}
      end)

    %{state | bindings: bindings}
  end

  defp decode_row(db, id) do
    case fetch_one(db, "SELECT state FROM sessions WHERE id = ?", [id]) do
      {:ok, nil} -> {:error, :enoent}
      {:ok, [blob]} -> decode(blob)
      {:error, reason} -> {:error, reason}
    end
  end

  # A session id is a plain name: no path separators, no "..", no leading
  # dot (the scratch path is derived from it).
  @spec safe_id?(String.t()) :: boolean()
  defp safe_id?(id) do
    Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9._-]*$/, id)
  end

  # -- Listing ----------------------------------------------------------------

  @doc """
  Lists persisted sessions, newest first. Each entry is an
  `Core.Session.Index.Summary` carrying the storage footprint (`:size`,
  bytes — R13), the current workspace/binding metadata, lineage/title/agent
  and index counts. Reads columns only — never decodes a state (``R9``).
  """
  @spec list() :: [Index.Summary.t()]
  def list, do: query([])

  @doc """
  Sessions for one workspace root, newest first (the picker's this-dir
  view). Accepts a workspace context or legacy path string.
  """
  @spec list_in(Workspace.context()) :: [Index.Summary.t()]
  def list_in(workspace) do
    case Workspace.root(workspace) do
      nil -> []
      root -> query(workspace_root: root)
    end
  end

  @filter_columns %{
    project: "project",
    workspace_name: "workspace_name",
    model: "model",
    agent: "agent",
    status: "status",
    lineage_kind: "lineage_kind",
    parent_session_id: "parent_session_id",
    binding_id: "binding_id"
  }

  @doc """
  Filters indexed sessions by metadata columns and returns
  `Core.Session.Index.Summary` rows newest first.

  Supported filters (all optional; nil values are ignored):
  `:workspace`/`:workspace_root`, `:workspace_name`, `:project`, `:status`,
  `:model`, `:agent`, `:lineage_kind`, `:parent_session_id`, `:binding_id`,
  and pagination `:limit`/`:offset` (non-negative integers). Unknown filter
  keys raise `ArgumentError` — typos must not silently widen a listing.
  """
  @spec query(keyword() | map()) :: [Index.Summary.t()]
  def query(filters \\ []) do
    filters = if is_map(filters), do: Map.to_list(filters), else: filters

    {conditions, params, opts} =
      Enum.reduce(filters, {[], [], %{}}, fn {key, value}, {conds, params, opts} ->
        case {key, value} do
          {_, nil} ->
            {conds, params, opts}

          {:workspace, workspace} ->
            case Workspace.root(workspace) do
              nil -> {conds ++ ["0"], params, opts}
              root -> {conds ++ ["workspace_root = ?"], params ++ [root], opts}
            end

          {:workspace_root, root} when is_binary(root) ->
            {conds ++ ["workspace_root = ?"], params ++ [Path.expand(root)], opts}

          {:limit, limit} when is_integer(limit) and limit >= 0 ->
            {conds, params, Map.put(opts, :limit, limit)}

          {:offset, offset} when is_integer(offset) and offset >= 0 ->
            {conds, params, Map.put(opts, :offset, offset)}

          {key, value} ->
            case Map.fetch(@filter_columns, key) do
              {:ok, column} when is_atom(value) or is_binary(value) ->
                {conds ++ ["#{column} = ?"], params ++ [to_string(value)], opts}

              {:ok, _column} ->
                raise ArgumentError, "invalid value for session filter #{inspect(key)}"

              :error ->
                raise ArgumentError, "unknown session filter #{inspect(key)}"
            end
        end
      end)

    where = if conditions == [], do: "", else: " WHERE " <> Enum.join(conditions, " AND ")

    {limit_sql, params} =
      case Map.get(opts, :limit) do
        nil -> {"", params}
        limit -> {" LIMIT ?", params ++ [limit]}
      end

    {offset_sql, params} =
      case Map.get(opts, :offset) do
        nil ->
          {"", params}

        offset ->
          if Map.has_key?(opts, :limit) do
            {" OFFSET ?", params ++ [offset]}
          else
            {" LIMIT -1 OFFSET ?", params ++ [offset]}
          end
      end

    sql =
      "SELECT #{@summary_columns} FROM sessions#{where} ORDER BY saved_at DESC#{limit_sql}#{offset_sql}"

    case with_db(fn db -> fetch_all(db, sql, params) end) do
      {:ok, rows} -> Enum.map(rows, &to_summary/1)
      _ -> []
    end
  end

  @doc """
  Distinct workspaces observed in the binding index, sorted by project,
  workspace name and root. Used by the Control API workspace list.
  """
  @spec list_workspaces() :: [Index.WorkspaceRef.t()]
  def list_workspaces do
    with_db(fn db ->
      case fetch_all(
             db,
             "SELECT DISTINCT project, workspace_name, root FROM session_bindings WHERE root IS NOT NULL ORDER BY project, workspace_name, root",
             []
           ) do
        {:ok, rows} ->
          Enum.map(rows, fn [project, workspace_name, root] ->
            %Index.WorkspaceRef{project: project, workspace_name: workspace_name, root: root}
          end)

        _ ->
          []
      end
    end)
  end

  @doc """
  Returns the indexed detail for one session: its summary plus binding,
  sandbox and checkpoint metadata, all read from the v8 index tables without
  decoding the state BLOB. Returns `{:error, :enoent}` when there is no row.
  """
  @spec get_index(String.t()) :: {:ok, Index.Detail.t()} | {:error, term()}
  def get_index(id) when is_binary(id) do
    with_db(fn db ->
      with {:ok, row} <-
             fetch_one(db, "SELECT #{@summary_columns} FROM sessions WHERE id = ?", [id]) do
        case row do
          nil ->
            {:error, :enoent}

          _ ->
            with {:ok, binding_rows} <-
                   fetch_all(
                     db,
                     "SELECT binding_id, workspace_name, project, root, manifest_hash, current_flag, open_flag, created_at, closed_at, reason, sandbox_count FROM session_bindings WHERE session_id = ? ORDER BY position",
                     [id]
                   ),
                 {:ok, sandbox_rows} <-
                   fetch_all(
                     db,
                     "SELECT binding_id, sandbox_id, repo, member, name, root, ownership, role, branch, ref, head_sha, checkpoints_count FROM session_sandboxes WHERE session_id = ? ORDER BY binding_id, position",
                     [id]
                   ),
                 {:ok, checkpoint_rows} <-
                   fetch_all(
                     db,
                     "SELECT binding_id, sandbox_id, seq, ref, commit_sha, tree_sha, staged_tree, checkpoint_at FROM session_checkpoints WHERE session_id = ? ORDER BY binding_id, sandbox_id, seq",
                     [id]
                   ) do
              {:ok,
               build_index_detail(
                 to_summary(row),
                 binding_rows,
                 sandbox_rows,
                 checkpoint_rows
               )}
            end
        end
      end
    end)
  end

  defp build_index_detail(summary, binding_rows, sandbox_rows, checkpoint_rows) do
    sandboxes_by_binding = Enum.group_by(sandbox_rows, fn [binding_id | _] -> binding_id end)

    checkpoints_by_sandbox =
      Enum.group_by(checkpoint_rows, fn [binding_id, sandbox_id | _] ->
        {binding_id, sandbox_id}
      end)

    bindings =
      Enum.map(binding_rows, fn [
                                  binding_id,
                                  workspace_name,
                                  project,
                                  root,
                                  manifest_hash,
                                  current_flag,
                                  open_flag,
                                  created_at,
                                  closed_at,
                                  reason,
                                  sandbox_count
                                ] ->
        sandboxes =
          sandboxes_by_binding
          |> Map.get(binding_id, [])
          |> Enum.map(fn [
                           ^binding_id,
                           sandbox_id,
                           repo,
                           member,
                           name,
                           sandbox_root,
                           ownership,
                           role,
                           branch,
                           ref,
                           head_sha,
                           checkpoints_count
                         ] ->
            checkpoints =
              checkpoints_by_sandbox
              |> Map.get({binding_id, sandbox_id}, [])
              |> Enum.map(&decode_checkpoint_row/1)

            %Index.Sandbox{
              sandbox_id: sandbox_id,
              repo: repo,
              member: member,
              name: name,
              root: sandbox_root,
              ownership: ownership,
              role: role,
              branch: branch,
              ref: ref,
              head_sha: head_sha,
              checkpoint_count: checkpoints_count || length(checkpoints),
              checkpoints: checkpoints
            }
          end)

        %Index.Binding{
          binding_id: binding_id,
          workspace_name: workspace_name,
          project: project,
          root: root,
          manifest_hash: manifest_hash,
          current?: current_flag != 0,
          open?: open_flag != 0,
          created_at: datetime_or_nil(created_at),
          closed_at: datetime_or_nil(closed_at),
          reason: reason,
          sandbox_count: sandbox_count || length(sandboxes),
          sandboxes: sandboxes
        }
      end)

    %Index.Detail{summary: summary, bindings: bindings}
  end

  defp decode_checkpoint_row([_binding_id, _sandbox_id, seq, ref, commit, tree, staged_tree, at]) do
    %Index.Checkpoint{
      seq: seq,
      ref: ref,
      commit: commit,
      tree: tree,
      staged_tree: staged_tree,
      at: at
    }
  end

  defp to_summary([
         id,
         saved_at_ms,
         model,
         status,
         workspace_root,
         workspace_name,
         project,
         binding_id,
         size,
         title,
         agent,
         parent_session_id,
         lineage_kind,
         forked_workspace,
         handoff_id,
         handoff_source_workspace,
         handoff_source_project,
         binding_count,
         sandbox_count,
         checkpoint_count
       ]) do
    %Index.Summary{
      id: id,
      saved_at: DateTime.from_unix!(saved_at_ms, :millisecond),
      model: model,
      status: to_status(status),
      workspace_root: workspace_root,
      workspace_name: workspace_name,
      project: project,
      binding_id: binding_id,
      size: size || 0,
      title: title,
      agent: agent,
      parent_session_id: parent_session_id,
      lineage_kind: to_lineage_kind(lineage_kind),
      forked_workspace: forked_workspace,
      handoff_id: handoff_id,
      handoff_source_workspace: handoff_source_workspace,
      handoff_source_project: handoff_source_project,
      binding_count: binding_count || 0,
      sandbox_count: sandbox_count || 0,
      checkpoint_count: checkpoint_count || 0
    }
  end

  defp to_lineage_kind("root"), do: :root
  defp to_lineage_kind("fork"), do: :fork
  defp to_lineage_kind("handoff"), do: :handoff
  defp to_lineage_kind(_), do: nil

  defp datetime_or_nil(nil), do: nil
  defp datetime_or_nil(ms) when is_integer(ms), do: DateTime.from_unix!(ms, :millisecond)
  defp datetime_or_nil(_), do: nil

  # status is persisted as text; an unknown value degrades to :idle rather
  # than minting an atom from file content.
  defp to_status(nil), do: :idle

  defp to_status(status) when status in ~w(idle running interrupted error),
    do: String.to_existing_atom(status)

  defp to_status(_), do: :idle

  # -- The store process: connection ownership --------------------------------

  # This module is a GenServer that OWNS one SQLite connection per store
  # path, and all DB work runs inside it (`with_db/1`). That is the fix for
  # the flaky `"database is locked"` failures.
  #
  # Why: the store began as a stateless module (a port of the earlier FILE
  # store, where one action was one `File.read`/`write`). The port kept the
  # shape — `open()` per call, statements, close — so every call opened its
  # OWN connection and the test suite's many processes raced one file.
  # SQLite's busy handler is unfair, so waiters starved even after a 5s
  # `busy_timeout` (measured: 29 of 32 concurrent writers failed). Owning
  # one connection removes the race by construction: this VM never presents
  # SQLite a second connection.
  #
  # It also removes real overhead: `open`+pragmas+`close` measured ~335us
  # against ~14us for a statement on a warm handle.
  #
  # The connection is opened LAZILY and cached, keyed by `(path, inode)`:
  # a changed path (a test switches `:store_path`) or a REPLACED file (a
  # test `rm -rf`s a path that stays constant across tests) is detected and
  # the handle reopened, so a stale handle never serves a deleted inode.
  #
  # The store is low-frequency, so one serialisation point is not a
  # throughput concern.

  use GenServer

  @doc false
  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @impl true
  def init(nil), do: {:ok, %{path: nil, db: nil, inode: nil}}

  @impl true
  def handle_call({:with_db, fun}, _from, state) do
    case ensure_open(state) do
      {:ok, db, state} -> {:reply, run_fun(fun, db), state}
      {:error, reason, state} -> {:reply, {:error, {:store_open_failed, reason}}, state}
    end
  end

  # Drop the cached handle so the next operation reopens (and re-runs
  # `migrate/1`). Used by the debug seams that tamper with the store file
  # underneath the cache — the schema-version seams plant a version and
  # expect the NEXT open to react to it.
  @impl true
  def handle_call(:invalidate, _from, state) do
    close_current(state)
    {:reply, :ok, %{state | path: nil, db: nil, inode: nil}}
  end

  # Run a store operation with the cached connection, INSIDE the store
  # process (so access is serialised). Returns the fun's value, or an error
  # tuple when the store cannot be opened or the fun raises.
  defp with_db(fun), do: GenServer.call(__MODULE__, {:with_db, fun}, :infinity)

  @doc false
  def invalidate, do: GenServer.call(__MODULE__, :invalidate, :infinity)

  defp run_fun(fun, db) do
    fun.(db)
  rescue
    e ->
      Logger.error("store operation raised: #{Exception.message(e)}")
      {:error, {:store_exception, Exception.message(e)}}
  end

  defp ensure_open(%{path: p, db: db, inode: cached} = state) do
    current = path()

    if db != nil and p == current and cached == inode_of(current) do
      {:ok, db, state}
    else
      close_current(state)

      case open(current) do
        {:ok, db} ->
          {:ok, db, %{state | path: current, db: db, inode: inode_of(current)}}

        {:error, reason} ->
          {:error, reason, %{state | path: nil, db: nil, inode: nil}}
      end
    end
  end

  defp close_current(%{db: nil}), do: :ok
  defp close_current(%{db: db}), do: Sqlite3.close(db)

  # Identity of the file at `path`: its inode, or `:missing`. A replaced
  # file gets a new inode, so a cached handle is not reused for the deleted
  # one. `nil` on a platform that reports no inode — then only the path
  # identity applies.
  defp inode_of(path) do
    case File.stat(path) do
      {:ok, stat} -> stat.inode
      {:error, _} -> :missing
    end
  end

  defp open(db_path) do
    # A state directory that cannot be created (read-only $HOME, ENOSPC, a
    # file in the way) is a store ERROR, not a crash: `ensure_open/1` sits
    # outside `run_fun/2`, so a raise here exits `handle_call/3`, and four
    # such crashes in five seconds take the whole application tree down
    # (review N124).
    case File.mkdir_p(Path.dirname(db_path)) do
      :ok -> open_db(db_path)
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_db(db_path) do
    # busy_timeout FIRST: it is per-connection and must be in force before
    # any statement that can block.
    case Sqlite3.open(db_path) do
      {:ok, db} ->
        case setup(db) do
          :ok ->
            {:ok, db}

          {:error, reason} ->
            # don't leak a half-opened handle (it can hold a lock)
            Sqlite3.close(db)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp setup(db) do
    with :ok <- Sqlite3.execute(db, "PRAGMA busy_timeout=5000"),
         :ok <- Sqlite3.execute(db, "PRAGMA journal_mode=WAL") do
      migrate(db)
    end
  end

  # Bring the store up to @schema_version, or fail closed if it was
  # written by a newer build (we cannot know how to read it). Additive
  # migrations are idempotent, so a store predating the version marker
  # (user_version = 0) and a fresh store both converge on v1.
  defp migrate(db) do
    with {:ok, version} <- user_version(db) do
      cond do
        version == @schema_version ->
          :ok

        version > @schema_version ->
          {:error, {:store_schema_too_new, version, @schema_version}}

        true ->
          run_migrations(db, version)
      end
    end
  end

  defp run_migrations(db, from) do
    pending = Enum.filter(migrations(), fn {v, _} -> v > from end)

    # The list must cover every step from 1..@schema_version contiguously;
    # otherwise we could stamp a version having skipped a migration (e.g.
    # bumping @schema_version without appending, or leaving a gap).
    if Enum.map(migrations(), fn {v, _} -> v end) != Enum.to_list(1..@schema_version) do
      {:error, {:migration_list_incomplete, @schema_version}}
    else
      do_run_migrations(db, pending)
    end
  end

  defp do_run_migrations(db, pending) do
    with :ok <- Sqlite3.execute(db, "BEGIN"),
         {:ok, _} <- run_each(db, pending),
         :ok <- set_user_version(db, @schema_version),
         :ok <- Sqlite3.execute(db, "COMMIT") do
      :ok
    else
      {:error, reason} ->
        Sqlite3.execute(db, "ROLLBACK")
        {:error, {:store_migration_failed, reason}}
    end
  end

  defp run_each(db, pending) do
    Enum.reduce_while(pending, {:ok, nil}, fn {v, fun}, _acc ->
      case run_one(db, v, fun) do
        :ok -> {:cont, {:ok, nil}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp run_one(db, version, fun) do
    case fun.(db) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, {:migration_at, version, reason}}
    end
  end

  defp migrate_v1(db), do: Sqlite3.execute(db, @schema)

  # v2 adds the per-message agent-view table. Purely additive DDL; no
  # data move (there is no v1 reader — see @format_version).
  defp migrate_v2(db), do: Sqlite3.execute(db, @messages_schema)

  # v4 adds reviewed handoff artifacts (ADR 054). Purely additive DDL.
  defp migrate_v4(db), do: Sqlite3.execute(db, @handoffs_schema)

  # v6 tracks workspaces seen missing across scans for the grace period.
  defp migrate_v6(db), do: Sqlite3.execute(db, @missing_workspaces_schema)

  # v7 tracks legacy rootless orphan handoff artifacts for the same grace.
  defp migrate_v7(db), do: Sqlite3.execute(db, @missing_handoffs_schema)

  # v8 adds the phase-02 read-side session index (ADR 057): session metadata
  # columns plus binding/sandbox/checkpoint tables. Existing rows are
  # backfilled by decoding their base state (context stays in messages);
  # corrupt rows are left unindexed so listing still works (R9).
  defp migrate_v8(db) do
    with {:ok, rows} <- fetch_all(db, "PRAGMA table_info(sessions)", []),
         existing = rows |> Enum.map(&Enum.at(&1, 1)) |> MapSet.new(),
         :ok <- add_session_index_columns(db, existing),
         :ok <- Sqlite3.execute(db, @session_bindings_schema),
         :ok <- Sqlite3.execute(db, @session_sandboxes_schema),
         :ok <- Sqlite3.execute(db, @session_checkpoints_schema) do
      backfill_session_index_v8(db)
    end
  end

  defp add_session_index_columns(db, existing) do
    columns = [
      {"title", "TEXT"},
      {"agent", "TEXT"},
      {"parent_session_id", "TEXT"},
      {"lineage_kind", "TEXT"},
      {"forked_workspace", "TEXT"},
      {"handoff_id", "TEXT"},
      {"handoff_source_workspace", "TEXT"},
      {"handoff_source_project", "TEXT"},
      {"binding_count", "INTEGER NOT NULL DEFAULT 0"},
      {"sandbox_count", "INTEGER NOT NULL DEFAULT 0"},
      {"checkpoint_count", "INTEGER NOT NULL DEFAULT 0"}
    ]

    Enum.reduce_while(columns, :ok, fn {name, type}, _acc ->
      if MapSet.member?(existing, name) do
        {:cont, :ok}
      else
        case Sqlite3.execute(db, "ALTER TABLE sessions ADD COLUMN #{name} #{type}") do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end
    end)
  end

  defp backfill_session_index_v8(db) do
    case fetch_all(db, "SELECT id, state FROM sessions", []) do
      {:ok, rows} ->
        Enum.reduce_while(rows, :ok, fn [id, blob], _acc ->
          case decode(blob) do
            {:ok, %State{} = state} ->
              state = %{state | id: id}
              meta = index_metadata(state)
              {workspace_root, workspace_name, project, binding_id} = context_columns(state)

              sql = """
              UPDATE sessions
              SET workspace_root = ?, workspace_name = ?, project = ?, binding_id = ?,
                  title = ?, agent = ?, parent_session_id = ?, lineage_kind = ?,
                  forked_workspace = ?, handoff_id = ?,
                  handoff_source_workspace = ?, handoff_source_project = ?,
                  binding_count = ?, sandbox_count = ?, checkpoint_count = ?
              WHERE id = ?
              """

              params = [
                workspace_root,
                workspace_name,
                project,
                binding_id,
                meta.title,
                meta.agent,
                meta.parent_session_id,
                meta.lineage_kind,
                meta.forked_workspace,
                meta.handoff_id,
                meta.handoff_source_workspace,
                meta.handoff_source_project,
                meta.binding_count,
                meta.sandbox_count,
                meta.checkpoint_count,
                id
              ]

              with :ok <- exec(db, sql, params),
                   :ok <- sync_session_index(db, state) do
                {:cont, :ok}
              else
                {:error, reason} -> {:halt, {:error, reason}}
              end

            {:error, _reason} ->
              {:cont, :ok}
          end
        end)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # v5 records the source/target workspace roots on handoffs so workspace
  # deletion can cascade to the stored artifacts.
  defp migrate_v5(db) do
    with {:ok, rows} <- fetch_all(db, "PRAGMA table_info(handoffs)", []),
         existing = rows |> Enum.map(&Enum.at(&1, 1)) |> MapSet.new(),
         :ok <-
           Enum.reduce_while(
             [{"source_workspace_root", "TEXT"}, {"target_workspace_root", "TEXT"}],
             :ok,
             fn {name, type}, _acc ->
               if MapSet.member?(existing, name) do
                 {:cont, :ok}
               else
                 case Sqlite3.execute(db, "ALTER TABLE handoffs ADD COLUMN #{name} #{type}") do
                   :ok -> {:cont, :ok}
                   {:error, reason} -> {:halt, {:error, reason}}
                 end
               end
             end
           ) do
      Sqlite3.execute(db, """
      CREATE INDEX IF NOT EXISTS handoffs_source_workspace
        ON handoffs(source_workspace_root);
      CREATE INDEX IF NOT EXISTS handoffs_target_workspace
        ON handoffs(target_workspace_root);
      """)
    end
  end

  # v3 adds the workspace/binding listing columns (ADR 049/050). Existing
  # rows get their legacy scope_root copied into workspace_root so the picker
  # keeps finding them; the state BLOB is NOT rewritten here — State.restore/1
  # migrates it lazily on load.
  defp migrate_v3(db) do
    with {:ok, rows} <- fetch_all(db, "PRAGMA table_info(sessions)", []),
         existing = rows |> Enum.map(&Enum.at(&1, 1)) |> MapSet.new(),
         :ok <-
           Enum.reduce_while(
             [
               {"workspace_root", "TEXT"},
               {"workspace_name", "TEXT"},
               {"project", "TEXT"},
               {"binding_id", "TEXT"}
             ],
             :ok,
             fn {name, type}, _acc ->
               if MapSet.member?(existing, name) do
                 {:cont, :ok}
               else
                 case Sqlite3.execute(db, "ALTER TABLE sessions ADD COLUMN #{name} #{type}") do
                   :ok -> {:cont, :ok}
                   {:error, reason} -> {:halt, {:error, reason}}
                 end
               end
             end
           ) do
      Sqlite3.execute(db, """
      UPDATE sessions SET workspace_root = scope_root WHERE workspace_root IS NULL;
      CREATE INDEX IF NOT EXISTS sessions_workspace ON sessions(workspace_root);
      """)
    end
  end

  defp user_version(db) do
    case fetch_one(db, "PRAGMA user_version", []) do
      {:ok, [version]} when is_integer(version) -> {:ok, version}
      {:ok, _} -> {:error, :unreadable_user_version}
      {:error, reason} -> {:error, reason}
    end
  end

  defp set_user_version(db, version) do
    # PRAGMA does not accept bound params; @schema_version is a compile-time
    # integer, so interpolation is safe here.
    Sqlite3.execute(db, "PRAGMA user_version = #{version}")
  end

  # Run `fun` inside a write transaction. `fun` returns `:ok` or
  # `{:error, _}`; on any other result (or failure) we ROLLBACK, so the
  # connection never keeps an open write transaction — that leak is what
  # once made every later write fail.
  defp transaction(db, fun) do
    case Sqlite3.execute(db, "BEGIN IMMEDIATE") do
      :ok ->
        case fun.() do
          :ok ->
            case Sqlite3.execute(db, "COMMIT") do
              :ok ->
                :ok

              {:error, reason} ->
                _ = Sqlite3.execute(db, "ROLLBACK")
                {:error, reason}
            end

          {:error, reason} ->
            _ = Sqlite3.execute(db, "ROLLBACK")
            {:error, reason}

          other ->
            _ = Sqlite3.execute(db, "ROLLBACK")
            {:error, {:unexpected_tx_result, other}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Write (insert/update/delete) with params; returns :ok or {:error, _}.
  #
  # A constraint violation makes `step/2` return `{:error, reason}`, NOT
  # `:done` — so it must be matched, not asserted. Asserting (`:done =`)
  # raised a MatchError that a caller's `with` could not catch, leaving a
  # transaction open (found by forcing a NOT NULL violation: the leaked
  # write lock then failed every later save after busy_timeout).
  defp exec(db, sql, params) do
    case Sqlite3.prepare(db, sql) do
      {:ok, stmt} ->
        try do
          with :ok <- Sqlite3.bind(stmt, params) do
            case Sqlite3.step(db, stmt) do
              :done -> :ok
              {:row, _} -> :ok
              {:error, reason} -> {:error, reason}
              other -> {:error, {:unexpected_step_result, other}}
            end
          end
        after
          Sqlite3.release(db, stmt)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp exec_with_changes(db, sql, params) do
    with :ok <- exec(db, sql, params),
         {:ok, [changes]} <- fetch_one(db, "SELECT changes()", []) do
      {:ok, changes}
    end
  end

  defp fetch_all(db, sql, params) do
    with {:ok, stmt} <- Sqlite3.prepare(db, sql) do
      try do
        case Sqlite3.bind(stmt, params) do
          :ok -> Sqlite3.fetch_all(db, stmt)
          {:error, reason} -> {:error, reason}
        end
      after
        Sqlite3.release(db, stmt)
      end
    end
  end

  defp fetch_one(db, sql, params) do
    case fetch_all(db, sql, params) do
      {:ok, []} -> {:ok, nil}
      {:ok, [row | _]} -> {:ok, row}
      {:error, reason} -> {:error, reason}
    end
  end
end
