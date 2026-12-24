.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Headless service mode, systemd and session rehydration
=======================================================

.. adr::
   :id: 060
   :status: Accepted
   :date: 2026-12-24
   :tags: server, service, systemd, sessions, rehydration, multi-client

Context
-------

Phases 02.1/02.2 added the Store session index (ADR 057), the
transport-independent Control API, event fan-out and the Elixir node
transport (ADR 058). The remaining step of phase 02 is a headless service
mode: sessions must keep running with no client attached, survive client
disconnections, rehydrate from the store after a service restart, and work
with multiple clients while running from the existing Breeze/OTP release
without Burrito.

Decision
--------

**1. Service entry point.** ``CodingAgent.CLI`` selects ``service`` mode when
the first argument is ``service`` or ``CODING_AGENT_MODE=service``. Service
mode parses the same ``--store``/``--runtime-file`` options, never resets the
terminal and never installs the TUI file log handler (logs stay on the VM's
normal/journald stream). It delegates to ``CodingAgent.Service.run/2``, which
blocks in the foreground for ``bin/coding_agent start service`` under
systemd ``Type=simple``; embedded TUI mode is unchanged.

**2. Service startup.** ``CodingAgent.Service.start/1`` pins the store,
configures loopback distribution (``ERL_EPMD_ADDRESS=127.0.0.1`` default and
``:inet_dist_use_interface`` pinned to ``{127,0,0,1}`` before the node starts),
starts the registered node through ``Control.Transport.start/1`` and writes
the mode-0600 runtime file. The default node host is ``localhost`` so clients
reach the loopback-only EPMD/node even when the machine hostname resolves to
a non-loopback address. The cookie remains the OS user's ``~/.erlang.cookie``
in ``HOME`` (the release ``env.sh`` defaults ``RELEASE_COOKIE`` from it); no
cookie enters config, unit or runtime file.

**3. Rehydration.** ``CodingAgent.Core.Control.rehydrate_sessions/1`` resumes
persisted sessions into live processes. By default only ``:interrupted``
sessions (parked approval, budget, doom-loop or question gates) are loaded so
pending dialogs remain processes across a service restart; idle sessions load
lazily through ``Control.attach/2``. ``only: :all`` warms every indexed
session and ``filter:`` scopes the selection (project/workspace/status).
Live sessions are reported as skipped, failures per session instead of
aborting startup. ``Control.Remote.rehydrate_sessions/2`` exposes the same
operation over a node.

**4. Multi-client serialization.** Subscriptions are per client PID and
fan-out is idempotent through ``Control.Server``. A boundary operation
(``/undo``, Move, Fork) arriving while another boundary task is in flight is
queued on the session and executed after it, replying through
``GenServer.reply/2``; the updated state and ``{:binding_changed, meta}``
event then reach every subscriber. Move/Fork tasks keep the writer lock on
the session pid (ADR 059), so serialized clients cannot release each other's
locks.

**5. systemd packaging.** ``packaging/systemd/coding-agent.service`` is a
user-unit template runnable with ``systemctl --user`` and
``loginctl enable-linger``. It sets ``HOME`` (cookie), ``PATH`` (bwrap/rg/fd/
git), ``SSH_AUTH_SOCK``, ``RELEASE_DISTRIBUTION=none``, loopback EPMD and
distribution options, and reads optional secrets/host overrides from
``~/.config/coding-agent/service.env`` (not in the repository). The release
keeps its ERTS (including ``epmd``) from ADR 056.

Consequences
------------

- ``bin/coding_agent start service`` runs headless from the same release;
  ``bin/coding_agent start`` still runs the embedded Breeze TUI.
- Parked gates survive a service restart through rehydration; idle sessions
  resume lazily on attach, keeping process/lock pressure bounded.
- Client disconnects stop only subscriptions; running turns finish and stay
  available to the next client. Two clients see the same session and binding
  events; concurrent Move/Fork serialize instead of racing.
- ``docs/source/howtos/service.rst`` documents release installation, unit
  setup, environment/secrets and runtime files.
