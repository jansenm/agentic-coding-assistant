.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Handoff artifacts and cross-project delivery
============================================

.. adr::
   :id: 054
   :status: Accepted
   :date: 2026-12-23
   :tags: handoff, workspace, lineage, artifacts, permissions

Context
-------

Phase 04 step 4 made Move/Fork safe inside one project with an identical
workspace shape. Crossing a project boundary is deliberately different: a
transcript, checkpoints, scratch, permission state or provider credentials
must not be carried over. The human-approved transfer unit is a Markdown
handoff document.

Decision
--------

**1. The artifact lives in the Coding-Agent store.**

Schema migration v4 adds the ``handoffs`` table. ``Core.Handoff.Artifact`` is
the typed record: id, source session/workspace/project, optional target
project, title, Markdown content, status (``:draft`` / ``:reviewed``),
timestamps and ``delivered_session_id``.

``Core.Handoff`` owns the workflow:

- ``draft/2`` (or ``draft_from_state/2``) creates a draft with an
  insert-only store write, so an explicit ``:id`` that already exists
  (draft or delivered) is refused with ``{:error, :exists}`` instead of
  overwriting it; the default content is a structure template with
  Goal/Task, Current state, Decisions/Constraints, Relevant repositories,
  Open questions/Next steps and Risks/Do not. The template names
  repo-relative paths and forbids secrets.
- ``update/2`` edits title/content/target project and resets to ``:draft``
  (any edit requires a fresh human review). ``review/2`` applies optional
  edits and marks the artifact ``:reviewed`` with ``reviewed_at``. Both
  write through ``Store.update_handoff/1``, a conditional UPDATE
  (``WHERE id = ? AND status != 'delivering' AND delivered_session_id IS
  NULL``), so a stale snapshot read before a concurrent reservation or
  completion cannot overwrite ``delivering`` or the delivered marker; the
  conflict is returned as ``:delivery_in_progress``/``:already_delivered``.
- ``export/2`` optionally writes the Markdown to a host file;
  ``get/1``/``list/1``/``delete/1`` cover the artifact lifecycle.
- Content is validated (non-empty valid UTF-8, capped at 64 KiB; title at
  200 chars). Delivered artifacts are immutable.

The agent's session-wide, non-repo-bound ``handoff`` tool (intercepted by the
session like ``todowrite``/``compact``) creates or revises a draft artifact
for the current session. It writes only the store, never the workspace, and
its result tells the model that human review/approval is still required.

**2. Delivery requires review and starts a fresh session.**

``Core.Handoff.deliver/2`` refuses drafts (``{:error, {:not_reviewed,
status}}``), already delivered artifacts, concurrent delivery reservations
(``{:error, :delivery_in_progress}``) and colliding session ids. Before
target validation it atomically reserves the artifact in a transient
``delivering`` state (``Store.reserve_handoff/1``) and returns the reserved
artifact snapshot from the same store operation, so the new session always
uses the title/content that was actually reserved; any failure rolls the
reservation back to ``reviewed``. The reservation carries a lease
(``updated_at``, default 15 minutes): an expired ``delivering`` row is
recovered to ``reviewed`` by ``Store.recover_stale_handoffs/2`` (called by
the reaper) and taken over by the next ``reserve_handoff/1``, so a process
crash cannot wedge the artifact forever. The reservation's ``updated_at``
is its fencing token: ``complete_handoff/5`` and ``release_handoff/2`` only
accept the current token and reject a late completion/release from an
expired or taken-over reservation with ``{:error, :stale_reservation}``. It resolves the target like
Move/Fork (explicit workspace/sandboxes, target map, manifest or manifest
path, no resolver auto-detection/fallback), validates the target
workspace/sandbox shape/members and target project (when
``target_project`` is set), checks target config/agent definitions
fail-closed, and atomically claims the fresh target session id and sandbox
roots through ``WriterLock`` (``claim_new/3``). A malformed non-empty shape
is rejected like Move/Fork; only an absent/empty shape may use the
single-root/member fallback.

The new session is built by ``Core.Session.Transition.handoff/2`` with only:

- a fresh target binding (target workspace/sandboxes);
- fresh target config, ``AGENTS.md``, permissions, mounts, provider config,
  model/agent selection and per-sandbox profiles/scratch;
- a context containing the target system prompt and ONE user message with
  the artifact, framed as untrusted context that cannot widen permissions,
  reveal secrets, or override the target workspace's system prompt,
  ``AGENTS.md`` or permissions (the closing delimiter is escaped);
- lineage: ``parent_session_id`` (source session), ``lineage_kind:
  :handoff``, ``title``, ``handoff_id``, ``handoff_source_workspace`` and
  ``handoff_source_project``.

No source transcript, TODOs, turn attribution, checkpoints, scratch, open
tool calls, pauses, permissions, prompt override or provider config are
copied. The source session is untouched. A ``:handoff`` display row carries
the artifact content and metadata (visible in resumed TUI history and
session export); the artifact records ``delivered_session_id`` only after
the session, live snapshot and display row succeed. Failure cleans up the
started process (only if this delivery started it), store row/scratch and
target lock reservation.

Consequences
------------

- Handoff is an explicit, reviewed artifact rather than a transcript copy;
  the target session starts with target permissions and fresh runtime state.
- Artifacts carry the source and delivered target workspace roots (schema
  v5). ``Store.delete/1`` deletes artifacts referencing that session as
  source or delivery target, ``Store.rename/2`` re-keys those references,
  and ``Core.Handoff.delete_for_workspace/1`` purges artifacts whose source
  or target workspace root matches (including legacy artifacts resolved
  through session workspace roots).
- Integration contract host hook: when the host/orchestrator deletes a
  Gitspace workspace (for example after ``gitspace workspace rm``), it
  calls ``Core.Workspace.Lifecycle.purge_deleted/1`` with the workspace
  root. That production entry point stops live sessions attached to the
  root, deletes their store rows (cascading artifacts), and purges the
  workspace's handoff artifacts so reviewed documents do not outlive the
  workspace. Coding Agent remains standalone and never reads the Gitspace
  index; the host makes this call at the lifecycle boundary. Neither
  Gitspace nor Coding Agent invokes the hook internally: it is a host
  integration contract, with the reaper as the automatic fallback.
- Move/Fork remain same-project/shape operations; only reviewed handoffs may
  cross project boundaries.
