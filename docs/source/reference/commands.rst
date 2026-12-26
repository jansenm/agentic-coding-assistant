.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

Commands reference
==================

The commands the human can type in the composer, introduced by ``/`` at
a word boundary (ADR 034). ``/help`` in the program prints the same list
grouped by category (alphabetical within each group); ``/`` opens a
live-filtered palette. Every command is defined once, in
``CodingAgent.UI.Commands`` — this page is checked against that registry
by ``test/coding_agent/ui/commands_test.exs`` and
``test/coding_agent/docs/`` so the two cannot drift.

.. list-table::
   :header-rows: 1
   :widths: 26 52 22

   * - Usage
     - Meaning
     - Also
   * - ``/help``
     - Show this list.
     - ``ctrl-x h``
   * - ``/new``
     - Start a fresh session for this directory.
     - ``ctrl-x n``
   * - ``/sessions``
     - Switch to another Coding-Agent session. Sessions whose workspace
       root is missing are shown greyed out and cannot be resumed (they
       can still be deleted).
     - ``ctrl-x s``
   * - ``/projects``
     - Browse Gitspace projects and their workspaces.
     -
   * - ``/workspaces``
     - Browse Gitspace workspaces and their sessions. Session-only roots
       are not listed here; use ``/sessions`` for sessions across all
       workspaces.
     - ``ctrl-x w``
   * - ``/where``
     - Show the current workspace (or plain directory/cwd), bindings and
       sandbox/checkpoint context.
     -
   * - ``/sandbox [revoke]``
     - Show each repository's network state and why it is what it is: the
       configured policy (shipped/global ``[sandbox] network``), whether the
       repository itself asked for the network in its own
       ``.coding-agent/config.toml``, and the machine-local grant recorded
       for its identity (with the date). ``/sandbox revoke [repo]`` deletes a
       grant — the view that grants a permission takes it back.
     -
   * - ``/about``
     - Show application and environment information: version/build,
       runtime, session store and state paths, config paths, current
       workspace, Gitspace, sandbox, model catalog and search tools. No
       secrets or environment values are printed.
     -
   * - ``/workspace-new``
     - Create a Gitspace workspace: pick a project, topic and optional branch
       name, choose a source topic to fork from (project default or another
       workspace topic, passed to Gitspace as ``--from <topic>``), choose member
       repositories, review the dry-run plan and the exact
       ``gitspace workspace new`` command, then confirm.
     -
   * - ``/model [name]``
     - Switch the model for the next turn. Without a name, opens the
       configured-provider list (current provider preselected), then the
       models for that provider. Type to filter the list live; Esc clears
       the filter, then closes.
     - ``ctrl-x m``
   * - ``/agent [name]``
     - Switch the primary agent for the next turn. Without a name, opens the
       agent picker; Shift+Tab cycles the primary agent.
     -
   * - ``/export [md|json]``
     - Write this session as a transcript (default ``md``).
     -
   * - ``/review``
     - Read-only per-sandbox review: working tree status, unified diff
       against HEAD, change counts and checkpoint stack for each sandbox.
       Supports scrolling, jumping between sandboxes, refresh and
       per-sandbox undo (``u``).
     -
   * - ``/undo [repo]``
     - Restore the working tree to the checkpoint taken before the last
       turn (files only; the conversation is kept). With ``repo`` only
       that sandbox is restored; without it every sandbox with a
       checkpoint. Repeated ``/undo [repo]`` goes further back, up to
       ``checkpoint_depth``.
     -
   * - ``/fork``
     - Fork this session into another workspace of the same project with
       the same shape; the source session stays unchanged.
     -
   * - ``/move``
     - Move this session to another workspace of the same project with the
       same shape, keeping the session id and transcript.
     -
   * - ``/handoff``
     - Create, preview, review and deliver a Markdown handoff to another
       workspace/project as a fresh session.
     -
   * - ``/compact``
     - Summarize the older context now, on demand, instead of waiting for
       an automatic limit. The summary runs in the background; a turn
       must not be in flight. "Nothing to compact" when the conversation
       is still too short.
     - ``ctrl-x c``
   * - ``/stats``
     - Where this session's time and money went: rounds, the model's share
       and the tools' share (averaged per round), this turn's totals, the
       token counts, the provider's cached share, and what it billed. A
       snapshot, not a live view — reopen to refresh.
     -
   * - ``/catalog``
     - Fetch llm_db's newest published model-catalog snapshot and re-cut it
       for the installed version (ADR 039). The download runs in the
       background; the sidebar's ``catalog`` date moves when it lands. The
       catalog also checks once a day on its own.
     -
   * - ``/subagents``
     - Open a subagent tab.
     - ``ctrl-x a``
   * - ``/tools``
     - Toggle the last tool call's output.
     - ``ctrl-x t``
   * - ``/sidebar``
     - Toggle the sidebar.
     - ``ctrl-x p``
   * - ``/debug``
     - Toggle the debug line.
     -
   * - ``/keymaps``
     - Show the key bindings grouped by category, alphabetical inside each
       category.
     - ``ctrl-x k``
   * - ``/quit``
     - Leave the program (F10 also quits).
     -

Notes
-----

- ``/`` is an ordinary character mid-word (``and/or`` stays text); it only
  opens the palette at a word boundary, the same rule as ``@`` (ADR 032).
- ``escape`` closes the palette without running anything.
- A command left in the field is executed on send, so a paste or an
  unopened palette still works.
- ``ctrl-x`` enters the command menu: a following letter runs a keyed
  command directly; waiting about a second opens a navigable popup
  (``↑/↓``, ``enter``, ``escape``) listing every command alphabetically,
  including commands without a single-letter shortcut. Keyed letters also
  work inside the popup. Shortcuts are configurable in ``ui.toml`` under
  ``[commands]``: set a single letter to add/change one, or ``""`` to remove
  it. Commands that change state at turn/workspace level (notably undo) have
  no default fast-path key.
