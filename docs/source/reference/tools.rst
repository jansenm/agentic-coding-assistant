.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

Tools reference
===============

The tools a session carries are defined once, in
``CodingAgent.Core.Tools`` — this page is the human view of the same
registry. Tools fall into three buckets: **read-only** (always available,
including to a read-only agent), **gated** (state-changing; run behind the
permission gate, ADR 010), and **delegation** (the ``task`` tool, primary
agents only, ADR 017/018).

The scope
---------

Every sandbox-bound tool (``read_file``, ``write_file``, ``edit``,
``delete_file``, ``move_file``, ``move_region``, ``list_dir``, ``grep``,
``glob``, ``shell`` and ``git``) takes an explicit ``repo`` argument naming
one of the session's sandboxes. In a multi-repo workspace a missing or
unknown ``repo`` is an error listing the available sandboxes — there is no
fallback to another checkout. The single-sandbox compatibility bridge
resolves an omitted ``repo`` to the only sandbox. Paths are bounded to that
sandbox's root (ADR 030/051): the workspace root is visible read-only, the
sandbox mounts the rest of the filesystem read-only, and only the target
sandbox's checkout/git dirs can be writable according to policy. Relative
paths resolve against the sandbox root; absolute paths are accepted by the
path-taking tools where the sandbox profile exposes them. ``glob`` patterns
are different: they are always relative to the sandbox root, and an absolute
pattern or a ``..`` segment is refused rather than answered as "no matches".
``grep``/``glob`` are front ends to a **required** engine — ``rg`` for
content, ``fd`` for filenames — so a missing binary is a named error naming
the binary to install, not a silent fallback (ADR 030).

Read-only tools
---------------

.. list-table::
   :header-rows: 1
   :widths: 18 82

   * - Tool
     - What it does
   * - ``list_dir``
     - List a directory's entries (names, one per line; directories marked
       with a trailing slash). A file path is refused with "is a file, not a
       directory".
   * - ``read_file``
     - Read a text file. Files over 256 KiB and binary files are rejected
       (the error names the type and size); to read a large file (or a
       spilled tool output named in a truncation note), pass ``offset`` and
       ``limit``. A line window that covers the whole file carries no paging
       note, and an ``offset`` past the end is an error.
   * - ``grep``
     - Search file contents by regular expression; returns
       ``path:line: text``, skips binaries, bounded result count. An empty
       result is printed as ``(no matches)`` so it cannot be confused with a
       silent failure. Large output spills to a readable file (ADR 038).
   * - ``glob``
     - Find files by glob pattern relative to the sandbox root
       (``lib/**/*.ex``); absolute patterns and ``..`` segments are refused.
       Hidden and build/vendor directories are skipped; an empty result is
       printed as ``(no matches)``.
   * - ``question``
     - Ask the human a question and wait for the answer (ADR 027). The
       session intercepts the call; available to every agent.
   * - ``todowrite``
     - Maintain the task list (ADR 031). Pure session state, intercepted,
       never parks. Each item may carry agent-private ``notes`` that
       survive compaction. The list is the one block the model sizes, so
       it is refused when it would push the per-request state trailer over
       its share (ADR 024, amendment 2026-11-01) — the previous list then
       stays unchanged.
   * - ``compact``
     - Summarize older messages now to free context (ADR 040). The model's
       own compaction lever; intercepted by the session.

Gated tools
-----------

These run behind the permission gate. Since ADR 030 every session is
confined, so ``shell``/``git`` are allowed by default; a stated escalation
(for example ``network`` on ``shell``) asks first.

.. list-table::
   :header-rows: 1
   :widths: 18 82

   * - Tool
     - What it does
   * - ``write_file``
     - Create or overwrite a file. The parent directory must exist; pass
       ``parents: true`` to create it (a confined ``mkdir --parents``).
       Auto-approved unless a permissions file tightens it.
   * - ``edit``
     - Replace an exact string in a file; the match must be unique.
   * - ``delete_file``
     - Delete a path (a confined ``rm``). A file or a symlink needs no
       flag (a symlink goes as the LINK, not its target); ``dir`` removes
       an empty directory and is refused for anything that is not one;
       ``recursive`` removes a directory with its contents.
   * - ``move_file``
     - Move or rename a path (a confined ``mv``). ``to`` is the exact new
       path (``-T``); an existing destination is refused unless
       ``force`` is set; a symlink moves as a link.
   * - ``move_region``
     - Move a line-aligned REGION of a file into another one (or reorder it
       inside one). ``from`` is an exact anchor string that must occur
       exactly once; ``to`` is looked for at or after it; ``position`` is
       ``:begin``, ``:end``, ``before: <anchor>`` or ``after: <anchor>``.
       A position inside the region is refused, both resulting files must
       parse (``.ex``/``.exs``), and ``dry_run: true`` reports the line
       numbers without writing. It does not format and does not move
       aliases with the region.
   * - ``shell``
     - Run a command through ``/bin/sh`` in the sandbox root; captures
       stdout+stderr and the exit code. Default timeout 300 s, hard cap
       1800 s. Git commands that change the repository fail with
       ``index.lock: Read-only file system`` unless the call requests
       ``change_vcs``.
   * - ``git``
     - Run a git subcommand (arguments as a list) in the target sandbox;
       read operations are allowed, while a write operation asks for
       approval in an owned sandbox and is denied in a read-only sandbox.
   * - ``webfetch``
     - Fetch a public http(s) page, HTML stripped to text, body capped;
       local/private addresses are refused.

Delegation
----------

.. list-table::
   :header-rows: 1
   :widths: 18 82

   * - Tool
     - What it does
   * - ``task``
     - Delegate a self-contained, read-heavy job to a subagent and get
       back only its final summary (ADR 017/018). Available to primary
       agents only; a subagent is depth 1 and cannot delegate further. The
       subagents offered are the ``mode: subagent``/``all`` agent
       definitions (ADR 042's ``explore`` ships).
