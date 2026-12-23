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

``Core.Workspace.Reaper`` performs one reconciliation pass:

- Sessions whose persisted active ``workspace_root`` no longer exists as a
  directory (and whose process is not live) are deleted via
  ``Store.delete/1``, which cascades messages, display, handoff references,
  scratch and checkpoint refs.
- Handoff artifacts whose recorded source or delivered target workspace root
  no longer exists are deleted. Artifacts related to a live session are
  skipped until a later pass. Legacy rows without roots fall back to the
  referenced session's workspace root; if all referenced sessions are gone,
  the orphan artifact is deleted.
- A store that cannot be listed fails safe (nothing is deleted).

A supervised ``Reaper.Server`` runs the pass shortly after application start
(``initial_delay_ms``, default 2 s so mounts/store settle) and then every
``interval_ms`` (default 30 min). Both are configurable through
``config :coding_agent, workspace_reaper: [...]`` and accept ``:never``.
Production runs both; the test environment disables the timer so test
fixtures with temporary roots are not reaped in the background.

Consequences
------------

- Explicit ``rm -rf`` deletion of a workspace is cleaned up automatically on
  the next startup/periodic pass without a Gitspace callback.
- Existing explicit deletion APIs (``Store.delete/1``,
  ``Store.rename/2``, ``Handoff.delete_for_workspace/1``) remain the
  immediate path when the host knows about the deletion.
