.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Session index in the store
==========================

.. adr::
   :id: 057
   :status: Accepted
   :date: 2026-12-24
   :tags: server, sessions, store, index, workspace

Context
-------

Phase 02 makes the Coding Agent service the source of truth for session
listing/state across clients. The session state BLOB remains the durable
conversation/runtime record and the bindings/sandbox split from ADR 049/050
already lives inside it, but listings, filtering and the future Control API
must not decode every state BLOB (ADR 020 R9). The old summary columns
(id, model, status, current workspace/binding, size) omitted title, agent,
lineage, binding history and per-sandbox checkpoint metadata.

Decision
--------

Extend the SQLite store schema to **v8** with a read-side index derived from
the state:

- ``sessions`` gains metadata columns: ``title``, ``agent``,
  ``parent_session_id``, ``lineage_kind``, ``forked_workspace``,
  ``handoff_id``, ``handoff_source_workspace``, ``handoff_source_project``,
  ``binding_count``, ``sandbox_count`` and ``checkpoint_count``.
- New mirror tables preserve binding history and sandbox/checkpoint detail:
  ``session_bindings`` (position, workspace/project/root/manifest hash,
  current/open flags, created/closed timestamps, reason, sandbox count),
  ``session_sandboxes`` (position, repo/member/name/root, ownership, role,
  branch/ref/head, checkpoint count) and ``session_checkpoints``
  (per-sandbox seq/ref/commit/tree/staged tree/timestamp).
- ``Store.save/1`` rebuilds the session's index rows and metadata columns in
  the same transaction as the state and message rows. ``Store.rename/2``
  re-keys the index to the new session id (removing old rows), and
  ``Store.delete/1`` removes them in the existing cleanup transaction.
- Migration v8 adds the columns/tables and backfills existing rows from
  their base state BLOB (State.restore/1 heals v2 bindings lazily). Corrupt
  row BLOBs are skipped so listing still degrades safely.
- Store exposes typed read APIs in ``Core.Session.Index``:
  ``Summary`` (list/filter row), ``Detail`` (summary + nested
  bindings/sandboxes/checkpoints), ``Binding``, ``Sandbox`` and
  ``Checkpoint``. ``Store.list/0`` and ``Store.list_in/1`` delegate to
  ``Store.query/1``; ``Store.query/1`` supports metadata filters plus
  ``:limit``/``:offset`` and raises on unknown filter keys (a typo must not
  silently widen a listing). ``Store.get_index/1`` returns the nested detail
  from the mirror tables without touching the state BLOB.

Consequences
------------

- Session listing, picker filters and the upcoming Control API can answer
  from indexed columns/tables; state BLOBs remain the source of truth and are
  still read for resume/config/UI transcript work.
- The index is purely derived and rebuilt on every save, so migrations or
  direct state changes do not need a second write path; a failed index write
  rolls the save back with the state/message transaction.
- Rename/delete keep index rows consistent with sessions, messages, display,
  handoffs and scratch.
- Binding/checkpoint detail is available without decoding state, while the
  existing state-based APIs remain unchanged.
