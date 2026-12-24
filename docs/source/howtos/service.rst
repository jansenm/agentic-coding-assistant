.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

Run the Coding Agent as a user service
======================================

The same OTP release can run without a terminal as a headless service. The
service keeps sessions alive when no client is connected, publishes its
Elixir node in a private runtime file, and rehydrates parked sessions from
the session store. Clients attach through the Control API over that node; the
embedded TUI (``bin/coding_agent start``) still works without a service.

Build and install the release
-----------------------------

.. code-block:: sh

   MIX_ENV=prod mix release
   mkdir -p ~/.local/opt/coding-agent
   rm -rf ~/.local/opt/coding-agent/current
   cp -a _build/prod/rel/coding_agent ~/.local/opt/coding-agent/current

The release bundles ERTS (including ``epmd``), so the host needs neither
Erlang nor Elixir installed at runtime.

Install the systemd user unit
-----------------------------

Copy the shipped unit and adjust the release path if needed:

.. code-block:: sh

   mkdir -p ~/.config/systemd/user
   cp packaging/systemd/coding-agent.service ~/.config/systemd/user/
   systemctl --user daemon-reload
   systemctl --user enable --now coding-agent.service

To keep the service running without an interactive login, enable lingering:

.. code-block:: sh

   loginctl enable-linger "$USER"

The unit runs ``bin/coding_agent start service`` in the foreground
(``Type=simple``), restarts on failure and logs to the user journal:

.. code-block:: sh

   journalctl --user -u coding-agent -f

Environment and secrets
-----------------------

The unit sets the environment the service needs:

* ``HOME=%h`` so the normal per-user ``~/.erlang.cookie`` is found; no cookie
  is stored in the unit, config or runtime file.
* ``PATH`` for ``bwrap``, ``rg``, ``fd`` and ``git``.
* ``SSH_AUTH_SOCK`` for Git over SSH (override in ``service.env`` if the
  agent socket is elsewhere).
* ``RELEASE_DISTRIBUTION=none`` because ``Control.Transport`` starts the
  node dynamically.
* ``ERL_EPMD_ADDRESS=127.0.0.1`` and
  ``ELIXIR_ERL_OPTIONS="-kernel inet_dist_use_interface {127,0,0,1}"`` so
  EPMD and the Erlang distribution bind to loopback only.
* ``EnvironmentFile=-%h/.config/coding-agent/service.env`` for provider keys
  or host-specific paths. Keep that file mode ``0600`` and out of the
  repository.

Service mode can also be selected with ``CODING_AGENT_MODE=service``. A
``--store`` option (or ``AGENT_STORE``) selects the same session store as the
TUI.

What the service does
----------------------

On start the service:

1. selects the configured session store;
2. starts the ``coding_agent_<user>@<host>`` short-name node and writes the
   actual node name to ``<state_dir>/control.node`` with mode ``0600``;
3. resumes persisted sessions that were parked at a human gate
   (``:interrupted``), so approval/question/budget dialogs are live again.
   Idle sessions are loaded lazily when a client attaches to them
   (``Control.attach/2``); pass ``rehydrate: [only: :all]`` programmatically
   to warm every indexed session.

Clients connect using ``CodingAgent.Control.Transport.connect/1`` or
``reconnect/1`` and call ``CodingAgent.Core.Control`` through
``CodingAgent.Control.Remote``. The service's ``Control.Server`` fans events
out to all subscribed client PIDs and drops subscriptions when a client or
its node disconnects; sessions and running turns keep going. Move/Fork and
other boundary operations from multiple clients are serialized by the
session process and broadcast as ``{:binding_changed, meta}`` events.

Shutdown
--------

``systemctl --user stop coding-agent`` stops the VM; the runtime file is
removed on a clean stop and is overwritten on the next start. Sessions have
already persisted their boundary state in the SQLite store, so a restarted
service can rehydrate parked sessions or lazily resume them on attach.
