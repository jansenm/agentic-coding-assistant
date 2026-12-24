.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

OTP lifecycle and responsiveness hardening
==========================================

.. adr::
   :id: 059
   :status: Accepted
   :date: 2026-12-24
   :tags: otp, sessions, lifecycle, concurrency, ui

Context
-------

A process/supervisor review of the agent found that several background
operations were contained against crashes (`async_nolink`) but not tied to
their owner's lifetime, and that some blocking git/store work still ran in the
session GenServer or the Breeze view process. Stopping, deleting or killing a
session could leave a turn worker, subagent child, compaction task or stdin
helper running, while the UI froze on `/undo` or session management.

Decision
--------

**1. Owner-bound background tasks.** `CodingAgent.Core.TaskGuard.guard/2`
watches both a supervised task and its owner. When the owner ends (normal,
crash or `:kill`) the task is killed, even mid provider I/O; this binds turn
workers, boundary tasks and background compaction tasks to their session.
`Session.terminate/2` also stops tracked task pids and clears the interrupt
state; a small session guardian clears non-normal ends (which skip
`terminate/2`). Subagent children carry their own watcher, and the subagent
task supervisor is local to the parent turn so killing the parent worker
cancels the stream tasks; `Subagent.run/3` reports started child ids so
`Session.interrupt/1` can retire running child sessions without the UI.

**2. Blocking boundary work off the GenServer.** The single-sandbox eager
checkpoint moved into the turn worker. `/undo`, Move and Fork run as
supervised boundary tasks replying through `GenServer.reply/2`; Move/Fork
pass the session pid as the writer-lock owner so a task exit cannot release
the session's lock. `Session.state/1` keeps answering while confined git work
runs (tested with a slow git shim).

**3. Background compaction has no stale side effects.** A background
compaction task collects events via `Compactor.with_deferred_events/1` and
returns `{result, events}`; the session replays them with
`Compactor.deliver_events/2` only after the context fingerprint matches.
Starting a new turn cancels the task instead of merely ignoring it, and the
inner summarize task is guarded by its caller (TaskGuard).

**4. UI task supervision.** Each Breeze view owns a `Task.Supervisor` stopped
when the view ends. Session calls, file listing and admin actions
(`/undo`, rename/delete/export, new/switch session) run as monitored
`async_nolink` tasks; unexpected exits are reported through `:DOWN`, and
stopping the view terminates its remaining tasks. Blocking admin actions no
longer run in the view process.

**5. Exec stdin helper follows its caller.** The unlinked stdin port owner
monitors its caller through a watcher; when the caller dies the helper kills
its port/child and exits, so a killed turn cannot keep writing.

**6. Interrupt state is restart-safe.** The ETS flag/cancel table is owned by
`CodingAgent.Core.Interrupt.Table`, a stable supervised process; the
coordinator holds no durable state. Client calls catch exits and degrade;
hard-cancel work runs under a monitor with a timeout.

**7. Event subscriptions stop accumulating monitors.** The session no longer
monitors subscribers (delivery already uses `EventRegistry`, which cleans dead
registrants); repeated subscribe/unsubscribe leaves no duplicate monitors.
Lazy task supervisors in bare tests are started unlinked from the first
session.

Consequences
------------

- Sessions, turns, subagents, compactions, Exec ports and UI tasks cannot
  outlive their owners or mutate state after stop/delete/kill.
- `state/1` and the Breeze event loop stay responsive while git/Store work
  runs, with no user-facing force-cleanup command added.
- Regression tests cover worker/child termination on stop/kill, core subagent
  interrupt, stale compaction cancellation and deferred events, stdin caller
  death, interrupt coordinator restart, subscribe monitor neutrality, UI task
  crash/view-stop cleanup, and slow-checkpoint/undo/move responsiveness.
