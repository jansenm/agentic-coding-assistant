.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Workspace, sandbox and binding as the session context model
===========================================================

.. adr::
   :id: 049
   :status: Accepted
   :date: 2026-12-23
   :tags: workspace, sandbox, sessions, persistence, architecture

Context
-------

A session has had one flat ``scope_root``: the directory it was started
in. That conflated three different things:

- the **workspace** — the visible unit of work (a Gitspace workspace or the
  single-directory fallback), with its own root, labels, description and
  manifest;
- a **sandbox** — one member checkout inside that workspace, the repo-level
  unit that owns git metadata, branch/base, policy/profile, scratch and
  checkpoints;
- a **binding** — a session's historical attachment to a workspace and its
  sandbox list.

Phase 04 moves sessions from one directory to a workspace with several repo
sandboxes, explicit tool targets, per-sandbox checkpoints and later
move/fork/handoff. Starting that change with a flat path would force every
later step to reinterpret the same field.

Decision
--------

**1. The domain has three plain-data structs.**

``Core.Workspace``
  ``name, project, topic, root, marker_path, labels, description, members,
  shape, manifest_hash``. It is not a git checkout. The single-directory fallback is
  ``Workspace.from_root/1``: basename as name, the directory as root, and a
  marker path only when ``.gitspace.json`` exists there. Manifest parsing
  remains host-side (phase 03); the struct is ready to receive it in step 3.

``Core.Workspace.Sandbox``
  ``id, repo, member, name, root, ownership, role, branch, ref, base,
  head_sha, git_dir, git_common_dir, profile, policy, base_policy, scratch,
  checkpoints``. It is the member-checkout record that a confinement profile
  is built for. The existing process-confinement module stays
  ``Core.Sandbox`` (ADR 015/030/046); the member record lives under
  ``Core.Workspace`` to keep the two responsibilities apart.
  ``Sandbox.from_root/1`` is the single-sandbox fallback and resolves
  ``.git``/``commondir`` from the filesystem without invoking git.

``Core.Binding``
  ``id, workspace_name, project, root, manifest_hash, workspace, sandboxes,
  created_at, closed_at, reason``. A binding is immutable history: move/fork
  creates a new binding and archives the previous one with ``closed_at`` and
  ``reason``. Step 1 stores the current binding and the session's binding
  list; the move/fork verbs and validation arrive in step 4.

**2. The session state carries bindings, not a path.**

``Core.Session.State`` replaces the persisted ``:scope_root`` field with
``:bindings`` and ``:current_binding_id``. Helpers on ``State`` resolve the
active binding (``active_binding/1``), workspace (``workspace/1``), sandbox
list (``sandboxes/1``), active sandbox (``sandbox/2``) and active root
(``root/1``). The active root is the single-sandbox compatibility bridge for
the existing path-shaped operations; it is derived, never persisted as a
second truth.

**3. The path-shaped seams accept the structured context.**

Config/UserConfig, ProjectMemory, Prompt, Request, Gate, ToolRunner,
Checkpoint, Sandbox/Bwrap, TUI and Subagents consume the workspace context
through ``Core.Workspace.root/1``. That function accepts a
``Core.Workspace``, a member sandbox, a binding, a map with ``:root``, or a
legacy path string; the string form is the compatibility bridge, not a
second model. Session start accepts ``:workspace``/``:sandboxes``/``:bindings``
or the legacy ``:scope_root`` and creates a binding for a fresh session. An
empty ``:bindings`` list falls through to that fresh-session path. A resumed
session keeps its persisted binding list. Subagents get their parent's
workspace and sandboxes; TUI and export expose workspace/binding metadata
instead of a scope path.

The root boundary is explicit: workspace-level config, ``AGENTS.md``, the
base prompt, session listing and export destinations use the **workspace
root**; tools, gate path checks, checkpoints and Bwrap use the active
**sandbox root**. ``State.root/1`` is the active sandbox root (the
single-sandbox compatibility bridge), ``State.workspace_root/1`` is the
workspace directory, and the sidebar combines the workspace heading with
the active sandbox label. ``Workspace.from_map/1`` / ``Sandbox.from_map/1``
are pure data heals: they never re-read git metadata. Healing happens at
the persistence boundary (``State.restore/1`` / ``State.new/1``), so hot
path lookups reuse the stored structs.

**4. Multi-sandbox behaviour is deliberately later.**

Step 1 keeps the single-sandbox semantics: the active sandbox is the first
sandbox of the active binding, and the existing ``State.policy``,
``State.mounts`` and ``State.checkpoints`` fields remain authoritative until
the per-sandbox tool/policy/checkpoint steps. Sandbox fields exist and are
filled at session start (policy, profile/mounts, scratch) and mirrored for
checkpoints. Explicit tool ``repo`` arguments, workspace/sandbox config
layering, per-sandbox Bwrap profiles and checkpoint isolation are added by
step 2 (ADR 051); keeping one derived root here makes that change additive
rather than a second rewrite of every caller.

Consequences
------------

- Persisted sessions and resume no longer depend on a flat path field; the
  workspace and member checkout are first-class and inspectable.
- Every config/prompt/gate/tool call has one context resolver, so a future
  workspace root differing from a member root has one place to decide which
  path an operation uses.
- Existing single-repo sessions and hand-built test states keep working
  through ``Workspace.from_root/1`` / ``Binding.for_root/2`` and the legacy
  start option. The compatibility path is documented at the edge, not spread
  through the domain model.
- The active sandbox is still implicitly the first one until tools accept an
  explicit ``repo``. This is a step-1 limitation, not the target contract.
