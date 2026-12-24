.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

CLI reference
=============

The entry point is the ``mix tui`` task (and the OTP release). Flags are
parsed with ``OptionParser`` in ``CodingAgent.CLI``; this page is the human
view of the same options.

Usage
-----

.. code-block:: text

   mix tui [OPTIONS] [PROMPT]
   mix tui service [OPTIONS]

``PROMPT`` (optional) is sent as the first user message of a fresh
session. Without it the composer starts empty.

The release uses the same arguments after ``start``::

   bin/coding_agent start [OPTIONS] [PROMPT]
   bin/coding_agent start service [OPTIONS]

Service mode
------------

``service`` as the first argument (or ``CODING_AGENT_MODE=service``) starts
the headless service instead of the TUI (see :doc:`../howtos/service`). It
selects the store, starts the registered Elixir node through
``Control.Transport``, writes the node runtime file, rehydrates parked
sessions and keeps running until the VM stops. No terminal is reset and no
TUI log handler is installed; logs stay on the VM's normal/journald stream.

Options
-------

.. list-table::
   :header-rows: 1
   :widths: 24 76

   * - Flag
     - Meaning
   * - ``--help``, ``-h`` (also ``help``)
     - Print the usage text and exit without starting the TUI or service.
   * - ``--resume <id>``, ``-r <id>``
     - Continue a persisted session instead of starting a fresh one.
       ``<id>`` may be a unique prefix, as in the session picker.
   * - ``--agent <name>``
     - Start the session on this primary agent definition instead of the
       configured default.
   * - ``--store <name|path>``
     - Use a specific session store: a name from ``config.toml``
       ``[stores]`` or a filesystem path. Equivalent to setting
       ``AGENT_STORE`` (see below). The store is pinned before the UI
       mounts, so the picker, the log path and every session read agree.
   * - ``--workspace-manifest <path>``
     - Use this ``gitspace workspace manifest --json`` file as the session's
       workspace and sandbox list instead of resolving one automatically.
   * - ``--inline``
     - Use the inline-scrollback Breeze layout instead of the default fixed
       panel (fixed sidebar on the left, transcript column on the right).
   * - ``--breeze``
     - Accepted as a no-op for compatibility; the Breeze-native TUI is the
       only UI.
   * - ``--runtime-file <path>``
     - Service mode: override the node runtime file path (default
       ``<state_dir>/control.node``).

The workspace context is resolved before the TUI mounts (ADR 052): an
explicit ``--workspace-manifest`` or ``CODING_AGENT_WORKSPACE_MANIFEST`` /
``AGENT_WORKSPACE_MANIFEST`` wins; otherwise the host asks
``gitspace workspace manifest --json`` for the current directory, falls back
to ``GITSPACE_*`` context variables when the CLI is unavailable, and finally
uses a single-directory workspace when no Gitspace context exists. In a
manifest workspace the workspace root is the workspace directory while each
member checkout is its own sandbox; file tools and the sandbox are bounded to
the target sandbox. A sandbox inside a git checkout resolves repository-level
config and ``.git`` up to the repo root; the sandbox root itself stays the
member checkout.

TUI keys
--------

Ctrl+Enter or Shift+Enter sends the composer; plain Enter inserts a newline.
``PageUp``/``PageDown`` scroll the panel-mode transcript (``PgDn`` returns to
the live tail; the status line shows when you are scrolled back). In inline
mode the terminal's own scrollback/copy mode is used. F10 quits; a double
Esc quits when idle.

Environment variables
---------------------

Layer order (weakest to strongest): built-in defaults, global
``~/.config/coding-agent``, project ``.coding-agent``, then these:

.. list-table::
   :header-rows: 1
   :widths: 26 74

   * - Variable
     - Effect
   * - ``AGENT_MODEL``
     - Override the model for this run. Same value as ``config.toml``
       ``model =``; takes precedence over it.
   * - ``AGENT_STORE``
     - Select the session store: a name from ``[stores]`` or a path. Same
       effect as ``--store`` (the flag wins when both are given).
   * - ``XDG_CONFIG_HOME``
     - Base for the global config directory (default ``~/.config``).
   * - ``XDG_DATA_HOME``
     - Base for the credentials directory (default ``~/.local/share``);
       ``auth.toml`` lives here.
   * - ``XDG_STATE_HOME``
     - Base for the state directory (default ``~/.local/state``); the
       session store DB, ``tui.log`` and the service runtime file
       ``control.node`` live here.
   * - ``CODING_AGENT_MODE``
     - ``service`` starts the headless service (same as the ``service``
       subcommand); any other value starts the TUI.
   * - ``ERL_EPMD_ADDRESS`` / ``ELIXIR_ERL_OPTIONS``
     - Service distribution/EPMD binding; the shipped systemd unit pins both
       to loopback (``127.0.0.1``).

Files
-----

.. list-table::
   :header-rows: 1
   :widths: 40 60

   * - Path
     - Purpose
   * - ``~/.config/coding-agent/config.toml``
     - Global configuration (see :doc:`configuration`).
   * - ``~/.config/coding-agent/ui.toml``
     - Global key bindings.
   * - ``~/.config/coding-agent/permissions.toml``
     - Global permission policy.
   * - ``~/.local/share/coding-agent/auth.toml``
     - Provider credentials (never read from a project).
   * - ``<workspace_root>/.coding-agent/*.toml``
     - Project overrides, resolved at the active workspace root (the directory the
       session was started in; not searched for upward).
   * - ``<workspace_root>/.coding-agent/agents/*.md``
     - Project agent definitions.
   * - ``<workspace_root>/AGENTS.md``
     - Project memory (workspace root only; subdirectory files are read on
       demand).
   * - ``~/.local/state/coding_agent/``
     - Session store DB, ``tui.log`` and the service node runtime file
       ``control.node`` (mode ``0600``).
