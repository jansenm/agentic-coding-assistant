.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Control API facade and Elixir node transport
============================================

.. adr::
   :id: 058
   :status: Accepted
   :date: 2026-12-24
   :tags: server, sessions, control-api, node, events, service

Context
-------

Phase 02 moves the Coding Agent toward a service holding sessions while
clients attach/detach. The session/binding split (ADR 049/050), store index
(ADR 057) and Breeze/OTP-release cutover (ADR 056) are in place. Clients need
one transport-independent API, an event subscription path that cleans up dead
clients, and a thin Elixir-node transport for a future service/systemd mode
without changing the embedded TUI mode.

Decision
--------

**1. Transport-independent facade.** ``CodingAgent.Core.Control`` exposes the
Control API as plain module calls that run wherever the Core lives:

- queries: ``list_projects/0``, ``list_workspaces/0``, ``list_sessions/1``
  (Store.index filters), ``session_detail/1``;
- lifecycle: ``create_session/2`` (workspace context + options, persists and
  indexes before returning), ``attach/2`` (live state or resume from the
  store), ``detach/2`` (drops subscriptions, never stops the session),
  ``stop_session/1``;
- session verbs: run/interrupt/decide/budget/doom/answer_question,
  set_agent/set_model, undo/compact, move_session/fork_session;
- handoff: create/list/get/update/review/deliver/delete.

Embedded mode calls this module directly in-process; it requires no
distribution.

**2. Event fan-out with client-PID monitoring.**
``CodingAgent.Control.Server`` is a supervised process that watches the
session event registry for sessions with subscribers and forwards events as
``{:coding_agent_event, session_id, event}``. Its subscription sets are
idempotent, so duplicate subscribe calls never duplicate events. It monitors
every client PID and calls ``:net_kernel.monitor_nodes(true)`` when
distribution is alive; ``:DOWN`` and ``:nodedown`` remove the client, clean
up empty session watches and unregister them from the event registry.
``Core.Control.event_type/1`` maps the existing event vocabulary to the
Control event names (``:session_status_changed``, ``:binding_changed``,
``:session_updated``).

Subscription state is process-local to the Control server. After a server
restart a client must re-subscribe (clients can monitor the server process);
subscriptions are idempotent, so a retry never duplicates events. Node
monitoring is armed once when distribution is alive, not on every subscribe
call. ``Core.Control.detach/2`` only unregisters the local EventRegistry entry
when detaching the calling process itself, and ``create_session/2`` reserves
an explicit id through the atomic ``Session.Supervisor.start_new_session/1``
so concurrent creates cannot both win.

**3. Node transport.** ``CodingAgent.Control.Transport`` starts/stops the
service-side short-name distribution (default
``coding_agent_<user>@<short-host>``), writes the actual ``Node.self()`` to a
mode-0600 runtime file under the state dir (override ``:runtime_path``), and
offers ``connect/1`` (starts a short-lived client node if needed),
``reconnect/1`` (retries reading the runtime file and connecting until a
timeout, so a restarted service is picked up) and ``disconnect/0``.
``CodingAgent.Control.Remote`` wraps Control calls and subscriptions with
``:rpc.call/4``; remote clients pass their PID explicitly so the service
server monitors it and sends events back over the node connection.

The runtime file carries only the node name, never a cookie. Cookie/HOME,
loopback distribution, and EPMD binding are environment/systemd concerns for
the service phase (``RELEASE_DISTRIBUTION=none`` when the node is started
dynamically).

Consequences
------------

- Embedded TUI mode is unchanged and requires no distribution or service.
- A service mode (phase 02 step 3) can start the same Core, call
  ``Transport.start/1`` and serve remote clients via ``Core.Control`` without
  reimplementing session/binding logic.
- Client disconnects and node losses cannot leak subscriptions; repeated
  subscriptions do not produce duplicate events.
- Tests cover embedded create/list/attach/detach, subscription idempotence,
  unsubscribe/client-death/nodedown cleanup, node start/status/connect/
  reconnect/stop, runtime-file permissions/validation, client-node fallback
  and remote Control/event calls.
