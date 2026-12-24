.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Deleted-workspace reconciliation
================================

.. adr::
   :id: 055
   :status: Accepted
   :date: 2026-12-23
   :tags: workspace, cleanup, handoff, store, reaper

Context
-------

A workspace can vanish without a lifecycle callback: ``rm -rf`` or a manual
filesystem cleanup removes the directory while the Coding-Agent SQLite store
still holds sessions, display/message rows and handoff artifacts bound to
it. Phase 04 step 5 added cascade cleanup for explicit session/workspace
deletion, but an unreported deletion would leave rows behind.

Decision
--------

``Core.Workspace.Reaper`` performs one reconciliation pass with a grace
period:

- Missing workspace roots are recorded in the store's
  ``missing_workspaces`` table (schema v6) with ``first_seen``/``last_seen``;
  legacy rootless orphan handoff artifacts get their own
  ``missing_handoffs`` tracking table (schema v7) with the same clocks.
  Nothing is deleted until the root has been continuously missing for
  ``grace_ms`` (default 7 days). If the directory reappears — a temporary
  mount or a workspace recreated from Gitspace mirrors — the tracking row
  is cleared and nothing is lost. The clock is checked on both startup and
  periodic scans, so a closed app simply resumes the same timestamps.
- After the grace expires, sessions whose persisted active
  ``workspace_root`` is that missing root (and whose process is not live)
  are deleted via ``Store.delete/1``, which cascades messages, display,
  handoff references, scratch and checkpoint refs.
- Handoff artifacts whose recorded source or delivered target workspace root
  has been missing for the grace period are deleted. Artifacts related to a
  live session are skipped until a later pass. Legacy rows without roots
  fall back to the referenced session's workspace root; if all referenced
  sessions are gone, the orphan artifact is tracked in ``missing_handoffs``
  and is deleted only after the grace period, never on the first scan.
- Result counts reflect rows actually removed: an artifact already deleted
  by the session cascade is not counted a second time as a direct handoff
  deletion. Session-liveness lookup failures (registry unavailable) abort
  the destructive part of the pass instead of treating every session as
  dead; missing-root/orphan tracking is still updated.
- Tracking rows with no remaining store data are pruned. A store that
  cannot be listed fails safe (nothing is deleted).
- Each pass also recovers expired handoff delivery reservations
  (``delivering`` with an elapsed lease, ADR 054) back to ``reviewed`` so a
  crashed delivery never leaves the artifact permanently blocked.

A supervised ``Reaper.Server`` runs the pass shortly after application start
(``initial_delay_ms``, default 2 s so mounts/store settle) and then every
``interval_ms`` (default 30 min). ``grace_ms`` defaults to 7 days. All three
are configurable through ``config :coding_agent, workspace_reaper: [...]``;
the two delays accept ``:never``. Production runs the timer; the test
environment disables it so test fixtures with temporary roots are not
reaped in the background.

Gitspace's own inbox also warns before cleanup: a workspace whose marker
directory no longer exists shows a ``workspace directory missing`` risk
reason, so the human sees the deletion decision without depending on the
Coding-Agent timer or a Gitspace callback.

Consequences
------------

- Explicit ``rm -rf`` deletion of a workspace is cleaned up automatically on
  the next startup/periodic pass without a Gitspace callback.
- Existing explicit deletion APIs (``Store.delete/1``,
  ``Store.rename/2``, ``Handoff.delete_for_workspace/1``) remain the
  immediate path when the host knows about the deletion. The host-facing
  lifecycle hook is ``Core.Workspace.Lifecycle.purge_deleted/1`` (documented
  in ADR 054): after a Gitspace workspace is deleted the host calls it to
  stop live sessions, delete their rows and purge workspace handoffs
  immediately.
