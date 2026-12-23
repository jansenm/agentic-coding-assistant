.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Multi-sandbox tools, policies, confinement and checkpoints
==========================================================

.. adr::
   :id: 051
   :status: Accepted
   :date: 2026-12-23
   :tags: workspace, sandbox, tools, permissions, checkpoints, sandboxing

Context
-------

ADR 049/050 introduced the workspace/sandbox/binding data model and kept a
single-sandbox compatibility bridge: the active root was the first sandbox
and every path-shaped operation still used one profile and one policy.
Phase 04 step 2 makes the multiple sandboxes usable:

- a session may have several repo checkouts, each with its own ownership,
  role, mounts, permissions and git metadata;
- a tool call must name the repo it addresses and must never fall back to
  another sandbox;
- prompts and approvals must show the target sandbox and its policy;
- a sandbox process must see the workspace root read-only, its own checkout
  writable according to policy, and never the Gitspace data/index;
- scratch and checkpoints belong to ``(session, sandbox)`` and only sandboxes
  a turn mutates are snapshotted.

Decision
--------

**1. Sandbox-bound tools take an explicit ``repo``.**

The sandbox-bound tools are ``read_file``, ``write_file``, ``edit``,
``delete_file``, ``move_file``, ``move_region``, ``list_dir``, ``grep``,
``glob``, ``shell`` and ``git``. Their schemas carry a ``repo`` argument;
``Tools.resolve_repo/2`` matches it against the sandbox id/repo/member/name
and builds a target scope with that sandbox's root, mounts, shell mode and
read-only flag. Workspace/session-wide tools (``webfetch``, ``question``,
``todowrite``, ``compact``, ``task``) are not repo-bound.

In a multi-sandbox workspace the tool schema marks ``repo`` as required and
a missing or unknown value is a tool error naming the available sandboxes;
it is never executed. The single-sandbox compatibility bridge keeps ``repo``
optional in the schema, resolves an omitted value to the only sandbox and
states that exception in the prompt, so existing sessions and migrated
snapshots work unchanged while an explicit unknown ``repo`` is still
refused. The gate also validates the target before classifying a call: an
invalid target is a refused result with the same sandbox list, not a policy
decision against the wrong repo.

**2. Configuration, permissions and AGENTS.md layer User < Workspace < Sandbox.**

``UserConfig.load(workspace, sandbox)`` merges shipped + global, then the
workspace project layer, then the sandbox project layer (deduplicated when
they share a root). Permissions are merged with most-restrictive-wins across
user, workspace and sandbox files; mounts may add ``ro``/``hide`` in either
project layer but ``rw`` stays shipped/global only; agent definitions and
``AGENTS.md`` follow the same workspace-then-sandbox order. The base prompt
lists the workspace and every sandbox (repo, path, branch, base, ownership,
role, policy) and tells the model that sandbox tools require ``repo``.

Each active sandbox stores its own base/final policy, mount schema, shell
mode and read-only flag in ``Sandbox.base_policy``/``Sandbox.policy``/
``Sandbox.profile``. Ownership and role are enforced there: borrowed
checkouts, research/detached sessions and role/config checkouts are
read-only (``shell_mode: :ro``); an owned implementation checkout is
writable, and a git write operation asks for approval in the gate. Explicit
permission entries still win over the fallback.

**3. Bwrap profiles are built for one target sandbox.**

The profile binds the workspace root read-only, then the target sandbox root
writable (or read-only per policy), then only that sandbox's git/common dirs
read-only unless ``change_vcs`` is granted for the operation. Sibling
sandboxes stay under the workspace or filesystem read-only bind; they are
never rebound writable. Gitspace data/config paths (``GITSPACE_DATA``,
``GITSPACE_CONFIG`` and the XDG defaults) are added to the hide list so the
worker sandbox has no access to the Gitspace SQLite index or repository
store. Read-only profiles keep ``change_vcs`` from widening the git binds.

**4. Scratch and checkpoints are per session+sandbox.**

``Scratch.path(session_id)` keeps the historical
``<base>/<session-id>`` path for a true single-sandbox session; every
multi-sandbox session uses ``<base>/<session-id>/<sandbox-id>`` for all of
its sandboxes, including one named ``"local"``, so a member directory is
never the parent of its siblings. Session and sandbox id segments are
validated (empty/relative/separator-bearing values raise instead of being
joined). The sandbox carries its scratch path; tools, spill files and the
checkpoint temp index derive the bind from the same profile.

``Sandbox.checkpoints`` is the authoritative stack per sandbox;
``State.checkpoints`` remains the active-sandbox mirror for single-sandbox
compatibility. In a multi-sandbox workspace the session snapshots a sandbox
lazily before the first mutating tool call in a turn targeting it; untouched
sandboxes are not snapshotted. A ``git`` call counts as mutating only when
``Git.write_operation?/1`` says so (read-only subcommands such as ``status``
or ``diff`` do not snapshot); ``shell`` stays conservatively mutating
because command lines are not parsed. The single-sandbox path keeps the
eager pre-turn snapshot so existing sessions behave as before.
``Session.undo/2`` takes ``repo:`` to undo one sandbox or, by default, all
sandboxes with checkpoints; an explicit unknown ``repo`` returns
``{:error, {:unknown_sandbox, repo}}``. Each result is reported per sandbox
and a partial success returns ``{:error, {:undo_partial, report}}`` while
persisting the successful restores. Refs stay in each repo, as before.

**5. The UI mirrors the active sandbox and approval target.**

The sidebar heading shows the active sandbox next to the workspace, the TUI
mirrors sandbox summaries (repo, path, ownership, policy) at mount, and the
approval dialog names the target sandbox and its compact policy before the
call arguments. The human-facing UI still uses the active/first sandbox as
its default for file picking; the model always uses explicit targets.

Consequences
------------

- A multi-repo turn can edit one checkout without granting access to its
  siblings, and every call result can be attributed to a sandbox.
- Config layering and policy differences are per sandbox while sharing one
  session/model/agent selection.
- Checkpoint/undo is lazy and per sandbox; multi-sandbox undo reports partial
  results instead of claiming cross-repo atomicity.
- Single-sandbox sessions and migrated v2 snapshots keep working through the
  compatibility bridge; no repo fallback exists once more than one sandbox is
  bound.
- A sandbox's tools see the workspace root and Gitspace paths only as
  read-only/hidden surfaces; Gitspace manifest/env delivery remains host-side
  (phase 03/04 step 3).
