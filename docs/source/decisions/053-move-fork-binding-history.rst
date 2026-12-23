.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Move/Fork, binding history and writer locks
============================================

.. adr::
   :id: 053
   :status: Accepted
   :date: 2026-12-23
   :tags: workspace, binding, sessions, concurrency, move, fork

Context
-------

ADR 049/050 introduced immutable bindings and ADR 052 made a Gitspace
manifest the workspace/sandbox source. Phase 04 step 4 allows a session to
change its workspace (Move) or be copied into another bound session (Fork)
inside the same project, without rewriting old history.

Both operations move context, not files. A target workspace must already
exist, have the same project and identical workspace shape, its sandboxes
must not be owned by another live writer, and the source worktree must be
clean unless the caller explicitly confirms leaving changes behind.

Decision
--------

**1. Validation is explicit and fail-closed.**

``Core.Session.Transition`` resolves the target from ``workspace:`` +
``sandboxes:``, a ``target:`` map or ``manifest:``/``manifest_path:`` and
requires a turn boundary (``:idle``, no worker, compaction task, pause or
pending round). Validation returns:

- ``{:error, :busy}`` while a turn or background compaction is active;
- ``{:error, {:conflict, :different_project, %{source:, target:}}}``;
- ``{:error, {:conflict, :workspace_shape_mismatch, diffs}}`` using
  ``Core.Workspace.Manifest.compare_shape/2``;
- ``{:error, {:target_not_found, path}}`` when the workspace or a member
  checkout directory is missing;
- ``{:error, {:conflict, :sandbox_locked, [%{root:, writers:}]}}`` when a
  target sandbox has another registered writer;
- ``{:error, {:conflict, :dirty, [%{sandbox:, repo:, root:, status:}]}}``
  when a source sandbox has uncommitted changes and ``on_dirty`` is not
  ``:allow``.

Dirty state is checked per source sandbox with ``git status --porcelain``
under the read-only git profile; non-git fallback roots count as clean.

**2. Writer locks live in one supervised registry.**

``Core.Workspace.WriterLock`` tracks the sandbox roots owned by each primary
session. ``Session.init`` registers the active binding's roots (and monitors
the session process); Move replaces the session's roots, Fork's new session
registers its own, and ``terminate/2`` / ``:DOWN`` releases them. The
registry allows embedded sessions to share a root for the single-directory
compatibility path, while ``conflicts/2`` makes Move/Fork refuse a target
with any writer other than the moving session (for Fork, the source session
is another writer).

**3. Move keeps the session id and archives the old binding.**

Move appends a new binding, archives the previous one with
``closed_at`` and ``reason: "moved"``, and updates ``current_binding_id``.
The transcript, model/agent choice, TODOs and usage/timing stay with the
session; target workspace config, ``AGENTS.md``, permissions, provider
settings, subagent list, prompt and per-sandbox policies/profiles are
reloaded. Each target sandbox starts with no checkpoints; the old binding
keeps its checkpoints and scratch directory. A later binding gets its own
scratch segment (``<base>/<session-id>/<binding-id>/<sandbox-id>``), so
Move does not inherit old scratch files. No files are copied or moved.

A ``{:binding_changed, meta}`` event is published and an info line is
written to the display view; the TUI mirrors the new workspace/sandbox
heading.

**4. Fork creates a new session with lineage and a clean runtime.**

Fork uses a fresh ``tui-…`` id and a single fresh binding for the target.
The new session copies the context (messages + compaction summary), TODOs,
model/agent selection, prompt override and turn attribution, records
``parent_session_id``, ``lineage_kind: :fork`` and
``forked_workspace: source workspace name``, and resets usage/timing for the
copy. It carries no checkpoints, scratch, open tools/pauses, worker refs or
test seams. The display view is copied to the new session with
``Store.copy_display/2``; the persisted fork is started as a live session
via the normal resume path, preserving lineage fields through
``resume_opts/2``. The source session state and display rows are untouched.

Consequences
------------

- Session history has multiple immutable bindings; old checkpoints remain
  addressable by the old binding and can be cleaned by Store.delete.
- Move/Fork cannot silently remap a different project/shape, overwrite a
  busy target or leave dirty work behind without confirmation.
- Forks are independent sessions with provenance, while Moves preserve the
  conversation and identity.
- The writer registry is ready for the service/Node layer in phase 02.
