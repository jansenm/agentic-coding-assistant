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

The repository Makefile wraps the local lifecycle (the same targets are exposed
as Gitspace tasks in ``.gitspace/tasks.toml``):

.. code-block:: sh

   make build      # MIX_ENV=prod mix release --overwrite (ERTS included; no implicit clean)
   make install    # release, systemd user unit and ~/.local/bin/coding_agent
   make clean      # remove build results; installed release is untouched
   make uninstall  # stop/disable service and remove installed release/unit/wrapper

``make install``:

* installs the release under ``~/.local/opt/coding-agent/current``;
* renders ``packaging/systemd/coding-agent.service`` with the configured
  release and bin paths and installs it to
  ``~/.config/systemd/user/coding-agent.service``;
* installs a thin client/TUI wrapper at ``~/.local/bin/coding_agent`` (executes
  the release's ``start`` command with the given arguments);
* stops an already running ``coding-agent.service`` before replacing the
  release, then runs ``systemctl --user daemon-reload``, ``enable`` and
  ``start`` when the user systemd session is reachable (files are still
  installed otherwise);
* never overwrites ``~/.config/coding-agent/``, ``service.env``, ``auth.toml``
  or the session store.

The release bundles ERTS (including ``epmd``), so the host needs neither
Erlang nor Elixir installed at runtime.

From the Gitspace workspace root, trust the repository tasks once and use them
instead of calling ``make`` manually:

.. code-block:: sh

   gitspace tasks allow agent-workspace@workspace-integration --yes
   gitspace run build
   gitspace run install

``gitspace run clean`` and ``gitspace run uninstall`` map to the same Makefile
targets in both member repositories; pass a member target such as
``agent-workspace@workspace-integration:agentic-coding-assistant`` to operate
on one repository only.

Install the systemd user unit
-----------------------------

``make install`` copies and enables the unit. To keep the service running
without an interactive login, enable lingering separately (operator decision,
not done by ``make install``):

.. code-block:: sh

   loginctl enable-linger "$USER"

The server is the unit executing
``~/.local/opt/coding-agent/current/bin/coding_agent start service`` in the
foreground (``Type=simple``), restarting on failure and logging to the user
journal. The ``~/.local/bin/coding_agent`` wrapper is the release's
client/TUI entry point, not the server process:

.. code-block:: sh

   coding_agent                 # Breeze TUI client
   coding_agent --resume <id>   # TUI client resuming a session
   coding_agent service         # foreground service (normally systemd does this)

.. code-block:: sh

   journalctl --user -u coding-agent -f

Environment and secrets
-----------------------

The unit sets the environment the service needs:

* ``HOME=%h`` so the normal per-user ``~/.erlang.cookie`` is found; no cookie
  is stored in the unit, config or runtime file. The release's
  ``releases/<vsn>/env.sh`` (from ``rel/env.sh.eex``) defaults
  ``RELEASE_COOKIE`` from that file, so release commands and checkout clients
  use the same cookie; an explicit ``RELEASE_COOKIE`` (for example in
  ``service.env``) still takes precedence.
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

Test the setup locally
-----------------------

Without systemd (containers, WSL, or before enabling the unit), run the
installed release in the foreground against a throw-away store and runtime
file:

.. code-block:: sh

   tmp="$(mktemp -d)"
   RELEASE_DISTRIBUTION=none \
   ERL_EPMD_ADDRESS=127.0.0.1 \
   ELIXIR_ERL_OPTIONS='-kernel inet_dist_use_interface {127,0,0,1}' \
     ~/.local/opt/coding-agent/current/bin/coding_agent start service \
       --store "$tmp/store.db" --runtime-file "$tmp/control.node"

The process should log ``coding agent service listening on
coding_agent_<user>@localhost ...``. In another terminal check the runtime file
(mode must be ``600``) and stop it with ``Ctrl-C``:

.. code-block:: sh

   cat "$tmp/control.node"        # coding_agent_<user>@localhost
   stat -c '%a' "$tmp/control.node"   # 600

With the systemd unit installed and started, verify:

.. code-block:: sh

   systemctl --user status coding-agent.service --no-pager
   journalctl --user -u coding-agent.service -n 50 --no-pager
   cat ~/.local/state/coding_agent/control.node
   stat -c '%a' ~/.local/state/coding_agent/control.node   # 600
   ss -ltn | grep 4369   # EPMD is on 127.0.0.1 only

To check the running service from a checkout (same OS user/HOME/cookie), use
the node transport from the runtime file:

.. code-block:: sh

   mix run -e '
   {:ok, node} = CodingAgent.Control.Transport.connect()
   IO.inspect(CodingAgent.Control.Remote.list_sessions(node))
   CodingAgent.Control.Transport.disconnect()
   '

The list should print without an RPC error. A session created/attached
through that node keeps running after the client exits; stop the service
with ``systemctl --user stop coding-agent.service``.

What the service does
----------------------

On start the service:

1. selects the configured session store;
2. starts the ``coding_agent_<user>@localhost`` short-name node and writes the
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
