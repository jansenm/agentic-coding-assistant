.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Retiring scope_root with lazy v2 session migration
===================================================

.. adr::
   :id: 050
   :status: Accepted
   :date: 2026-12-23
   :tags: persistence, sessions, sqlite, migration, workspace

Context
-------

ADR 020 versions the persisted session payload and says a field that is
removed or reinterpreted costs a ``format_version`` bump: older snapshots then
fail closed. Phase 04 replaces the persisted ``scope_root`` with
workspace/sandbox bindings, but the existing sessions must keep resuming:
the acceptance criterion is that old sessions behave like single-repo
sessions after the model change.

Rewriting every stored BLOB when the database opens would be an eager
migration of an unreleased feature's whole history. A load-time migration
keeps the old shape only at the boundary where it is read, and lets the next
normal save persist the new shape.

Decision
--------

**1. The persisted format is v3; v2 is read-only legacy at the boundary.**

``Store.@format_version`` becomes 3, and ``Store`` encodes the new state shape
(``bindings`` + ``current_binding_id``, no ``scope_root``). ``decode/1``
accepts both ``{3, %State{}}`` and ``{2, %State{}}``. A v2 payload goes
through the same ``State.restore/1`` path:

- if it has no bindings and a binary legacy ``scope_root``, restore builds
  ``Workspace.from_root(root)`` and one ``Sandbox.from_root(root)`` inside a
  binding;
- the binding id is deterministic from the session id
  (``binding-<session-id>``), so loading the same old row twice before a
  save does not invent different identities;
- existing ``checkpoints`` are mirrored into the sandbox, scratch is derived
  from the session id when the sandbox is built, and the v2 ``policy``,
  ``base_policy`` and ``mounts`` are carried into the sandbox and its
  profile (mounts + shell mode);
- no v2 field is written back by the migration itself. The next save writes
  v3.

Other versions still fail closed with ``{:not_a_session_file, version}``.

**2. Schema version 3 adds listing columns, not a rewrite.**

The SQLite schema was v2 (sessions, messages, display). Migration v3 adds
``workspace_root``, ``workspace_name``, ``project`` and ``binding_id`` to the
``sessions`` table and creates an index on ``workspace_root``. It copies the
legacy ``scope_root`` column into ``workspace_root`` for existing rows, so
the picker's this-directory view keeps finding old sessions without decoding
their state. The migration is idempotent when an unversioned database is
re-migrated: each column is added only when ``PRAGMA table_info`` does not
already list it.

New saves write the new columns from the active binding/workspace; the legacy
``scope_root`` column remains only for the v1/v2 schema history and is not
the source of truth anymore. Test seams may still pass ``scope_root:`` to
``Store.debug_put/3`` to plant a legacy row; it is treated as the legacy
column and, when no ``workspace_root`` is given, as the workspace root for the
listing view.

**3. The compatibility bridge is narrow and explicit.**

- ``State.restore/1`` / ``State.ensure_bindings/1`` heal v2 snapshots and
  missing binding fields; nested workspace/sandbox/binding maps are healed
  into their structs.
- New state construction still accepts ``scope_root:`` so tests and callers
  that have not moved to ``:workspace``/``:sandboxes`` keep their
  single-directory behaviour; it is converted to a binding immediately.
- Session start accepts the legacy option, TUI accepts the legacy option, and
  Store's ``list_in/1`` accepts a path as well as a workspace context. All
  other code uses the structured model.
- The old flat field is never reintroduced into ``%State{}``; there is no
  shadow copy that can disagree with the binding.

Consequences
------------

- A store written by the previous build opens without an explicit reindex:
  its sessions list against their old directory and resume through the new
  binding model. Loading is lazy; a session that is never saved retains its
  old BLOB until the next save.
- A store stamped with a newer schema version still fails closed; a store
  stamped 0 is migrated idempotently to 3.
- The v2 reader is a deliberate, documented exception to the usual
  fail-closed version rule, justified by the single-sandbox equivalence:
  the old field and the new binding say exactly the same thing.
- Anything beyond that equivalence (multiple sandboxes, multiple bindings,
  move/fork) is new state and is not inferred from a v2 snapshot.
