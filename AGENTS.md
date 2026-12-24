<!--
SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>

SPDX-License-Identifier: MPL-2.0
-->

# Coding Agent

This repository contains the ongoing implementation of an agentic coding assistant
harness. 

> [!IMPORTANT]
> The implementation is still in alpha-phase.

## Rules

During the implementation consider the following rules as the most important:

* Adherence to the design principles
* Minimizing code duplication
* Separation of concerns on a module level

The following principles do not matter at this point:

* Backwards compatibility. (*The software is unreleased*)

## Merging: squash, always

A pull request is merged as **one commit** — `gh pr merge --squash`, never a
merge commit and never a rebase merge. The commits on the branch are the review
record; `devel`'s history is one commit per change. The squash commit is the
record that survives, so its subject follows the house style and its body
carries the why, what was verified, and `Fixes #n` for each issue the PR closes.
The merged branch is left in place (`delete_branch_on_merge` is off).

## Maps become structs when the shape is known

A record whose keys are known at compile time is a **struct**, not a bare map.
Owner decision (2026-11-01): wherever it makes sense, convert — the default is
the struct, and a map has to justify itself.

What a struct buys that a map does not:

* a mistyped key is a compile error, not a `nil` at runtime;
* `%{m | k: v}` fails loudly on a field that is not there, while a map update
  quietly works on a key nobody declared (`Map.put(state, :last_pane_rect, …)`
  in `ui/tui.ex` is such a field: written and read, never declared);
* `Map.get(m, :k, default)` — the "the field may not exist" idiom — stops being
  needed, and with it the ambiguity between *absent* and *empty*;
* the record gets a name in specs (`@type t :: %__MODULE__{}`), in pattern
  matches (`%Tabs.Child{}`), and in every `IO.inspect`, instead of an anonymous
  `%{agent: …, stream: […], …}` that a reader has to reconstruct.

**The exception is a dictionary**: keys not known ahead of time — a keymap
(`action => patterns`), permission entries (`tool => pattern => decision`), a
path→value store. Those stay maps and their `@type` says so (`%{K => V}`).

**A record that crosses a persistence or wire boundary** (a session snapshot,
a `term_to_binary` payload) is upgraded with `new/0` + `from_map/1`: heal the
old shape at the EDGE where it is loaded, never in the middle of the code.
`Core.Session.Usage.from_map/1` is the precedent — it turned `Usage` from a
map into a struct without a snapshot migration.

`TODO.md` ("Maps → Structs") carries the list of what is still a map, with the
measurements. Keep it current when you convert one.

## One repo, two worktrees — work in the one your context names

This repository is checked out as **linked worktrees sharing one history**
(`agentic-coding-assistant` and `agentic-coding-assistant-mjansen`). Both are on
this filesystem at the same time, and they do **not** see each other's work: an
edit, a new file and the git index live in the worktree, not in the repository.

**Work in the worktree your context names** — the `Working directory` and
`Git: linked worktree, <branch>` rows of your env block — and nowhere else. Do
not `cd` into the sibling checkout, not even to look: a tool that writes there
writes into another writer's tree, and the harness you are running beside works
in it *at the same time*. Two harnesses have already lost each other's edits
exactly this way.

If your context does not name a worktree, ask before writing.

## Tests and their log output

A test that triggers a warning must capture and assert it — `capture_log(fn ->
… end)` plus `assert log =~ "…"` — so the expectation is in the test and a
moved warning fails it. A test that only trips a warning by accident (an
uncataloged test model, a fixture that needs a real session) declares what it
needs instead (`CodingAgent.TestScope.declare_window!/1`).

No run-wide mute (`ExUnit.start(capture_log: true)` was considered and
rejected): the suite's log output is the signal for a warning nobody
expected, and a test that warns without saying so is the noise that made a
green run take two `mix test` invocations to read.

## Release builds

`make build` (or `MIX_ENV=prod mix release`) builds
`_build/prod/rel/coding_agent` with ERTS included (`include_erts: true`,
ADR 056). `make install` installs the release and the systemd user unit under
`$HOME` (release under `~/.local/opt/coding-agent/current`, wrapper
`~/.local/bin/coding_agent`); `make clean` removes build results and
`make uninstall` removes the installed release/unit/wrapper while leaving
config/store/secrets untouched. The same targets are exposed as Gitspace tasks
in `.gitspace/tasks.toml` (`gitspace run build|install|clean|uninstall`).
`rel/env.sh.eex` makes the release use the OS user's `~/.erlang.cookie` (an
explicit `RELEASE_COOKIE` still wins), so the systemd service and checkout
clients share the same cookie across clean builds. Breeze/Termite/BackBreeze are pure BEAM and the only NIF is the host-built `exqlite` SQLite driver; there is no
Burrito wrapper and no Rust/`ex_ratatui` toolchain. Run the release through
`bin/coding_agent start`; it starts the Breeze TUI from the application
callback. Arguments arrive through `:init.get_plain_arguments/0`
(`config/runtime.exs` sets `:run_cli` for `:prod` only); the generated start
script is patched at assemble time to forward `start <args>` and `CLI.run/2`
strips its `--no-halt`/`--` markers, so `--resume`, `--store`, `--agent`,
`--workspace-manifest` and an initial prompt work the same as in `mix tui`.
`bin/coding_agent start service` (or `CODING_AGENT_MODE=service`) starts the
headless service that publishes its node runtime file and rehydrates parked
sessions; the systemd user unit template lives in
`packaging/systemd/coding-agent.service` and the setup is documented in
`docs/source/howtos/service.rst`. For diagnostics use the release's own
`bin/coding_agent eval …` rather than a wrapper.

## Feedback from the agent (wanted)

This repository is both the harness and the product: the program an agent
is running in is the code it is reading. An agent working here is therefore
also the first user of the interface, and its observations are wanted.

Say so — plainly, as part of the answer — when something gets in the way:

* a tool that returns something you cannot use, or that you had to call a
  second time to work around;
* a piece of context you were missing (which directory, branch, version,
  mode or status you are in);
* a prompt or agent line that over-generalizes and pushes you toward the
  wrong behaviour;
* a permission, sandbox or confirmation step that surprised you;
* a process or tool that deleted, overwrote or lost work.

Name what you expected, what you got, and what you would change. Keep it to
the interface you are working *through*; judging the code itself is a review
task, not a side note.

Review findings and harness feedback both live as **issues on the GitHub
project** — one issue per finding, the `N…`/`P…`/`I…` number in the title is
the ID (`review-process.md` has the convention). Say it in your answer, and
open the issue (or the owner will, if it came up in conversation). Do not
start a new `review.md`: the issue is the record, and closing it is the
closure.
