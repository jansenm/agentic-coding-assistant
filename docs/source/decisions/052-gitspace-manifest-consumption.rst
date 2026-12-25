.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Gitspace manifest consumption and workspace detection
=====================================================

.. adr::
   :id: 052
   :status: Accepted
   :date: 2026-12-23
   :tags: workspace, gitspace, manifest, cli, architecture

Context
-------

ADR 049/050 introduced the workspace/sandbox/binding model with a
single-directory fallback, and phase 03 added
``gitspace workspace manifest [TARGET] --json``. Phase 04 step 3 consumes
that contract: the coding agent is bound to a real Gitspace workspace with
one sandbox per member checkout, while sessions started outside Gitspace (or
without a usable manifest) keep the plain single-repo fallback.

The coding agent stays independent of the Gitspace codebase: it consumes
JSON and host-resolved environment values, never the Gitspace index or
database and never the marker as a second parser. The host/orchestrator
resolves the manifest outside the worker sandbox and passes the structured
workspace and sandbox list into the session.

Decision
--------

**1. `Core.Workspace.Manifest` is the one manifest consumer.**

``Manifest.from_json/1`` accepts the standard envelope
(``schema_version: 1, ok: true, data: {...}``) or a bare ``data`` map,
validates the version, required workspace/member fields and ownership, and
returns ``{:ok, %{workspace: %Workspace{}, sandboxes: [%Sandbox{}]}}``.
A Gitspace error envelope becomes
``{:error, %{code:, message:, hint:, details:}}`` so hints such as
``gitspace doctor reindex`` survive. Members map through
``Sandbox.from_manifest_member/1``; their ``git_dir``/``git_common_dir``
come from the manifest and are kept without re-reading the checkout.

The workspace records the manifest ``shape`` and a deterministic
``manifest_hash`` (SHA-256 over canonical, key-sorted JSON). The shape is
part of the contract: ``Manifest.compare_shape/2`` accepts identical member
forms and returns ``{:error, {:workspace_shape_mismatch, diffs}}`` with one
diff per changed/missing/extra member for move/fork validation.

**2. Resolution order is explicit and fail-closed at the host edge.**

``Core.Workspace.Resolver.resolve/1`` resolves the session context in this
order:

1. an explicit ``:manifest`` map/JSON string (CLI
   ``--workspace-manifest <path>`` goes through ``:manifest_path``);
2. ``CODING_AGENT_WORKSPACE_MANIFEST`` / ``AGENT_WORKSPACE_MANIFEST``
   (path or inline JSON);
3. auto-detection: invoke the host's ``gitspace workspace manifest --json``
   for the current directory (``:gitspace_runner`` is injectable for tests);
4. ``GITSPACE_*`` environment context as fallback when the CLI is
   unavailable/too old;
5. the single-directory fallback (``Workspace.from_root/1`` + one sandbox).

An explicit manifest is never silently replaced: malformed JSON, a missing
file, an unsupported schema or a Gitspace error envelope is returned to the
caller. Auto-detection outside a known Gitspace context treats a probe error
as "not a workspace" and falls back to the plain directory; inside a
``GITSPACE_*`` context a real Gitspace error (for example a stale/missing
index) is surfaced with its hint rather than hidden.

The environment fallback derives workspace root/name/project/topic/labels
from ``GITSPACE_WORKSPACE*``/``GITSPACE_PROJECT``/``GITSPACE_TOPIC`` and one
sandbox from ``GITSPACE_PATH``/``GITSPACE_MEMBER``/``GITSPACE_REPO``/
``GITSPACE_BRANCH``/``GITSPACE_BASE``; role comes from ``GITSPACE_ROLE`` or
the first sorted ``role:*`` label. ``GITSPACE_LABELS`` is parsed as a JSON
array and stored sorted.

**3. Session, TUI and CLI carry the structured context.**

The CLI resolves the workspace context before starting the TUI and passes
both ``:workspace`` and ``:sandboxes``. The TUI forwards them to a fresh
session, lists sessions by workspace root, and keeps the legacy
``:scope_root``/single-directory options as the compatibility bridge. The
session already consumes workspace + sandboxes (phase 04 steps 1/2), so the
manifest becomes the prompt's workspace/sandbox list, the gate/tool targets
and the per-sandbox config/profile/scratch/checkpoints.

**4. Creation and inventory results fill gaps when ``workspace
manifest`` is unavailable.** Amendment 2026-12-25: a successful
``gitspace workspace new --json`` result already carries the workspace
identity and every member checkout, so the TUI builds the multi-sandbox
context directly from it instead of immediately re-querying a manifest
(which older installed Gitspace CLIs may not implement). For navigator
entries, ``gitspace workspace ls --json`` ``member_details`` are also
kept on the inventory entry and used as the resolver fallback when the
manifest probe fails and no indexed session context exists. The manifest
remains the preferred source and the canonical shape/hash source.

Consequences
------------

- Starting in a Gitspace workspace gives one sandbox per manifest member,
  each with its manifest roles/branches/git directories and its own
  policy/profile.
- The worker sandbox never needs Gitspace data/index access; the host
  resolves the manifest/CLI and the worker consumes structured data.
- Sessions outside Gitspace, and single-repo compatibility sessions, keep
  working unchanged through the fallback and legacy options.
- Shape comparison is available for step 4 move/fork without duplicating
  Gitspace's shape rules in the coding agent.
