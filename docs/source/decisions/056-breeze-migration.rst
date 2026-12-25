.. SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
..
.. SPDX-License-Identifier: MPL-2.0

:orphan:

Adopt Breeze and migrate the TUI before the server phase
========================================================

.. adr::
   :id: 056
   :status: Accepted
   :date: 2026-12-24
   :tags: ui, tui, breeze, releases, burrito, keymap

Context
-------

The phase-01 spike (`spike/breeze`, commit `3a8229a`) evaluated
`breeze 0.6.0`, `termite 0.4.5` and `back_breeze 0.4.5` in an isolated Mix
project. It measured the inline-scrollback/command-deck shape and built an
OTP release with ERTS and no NIFs. The existing TUI still uses ExRatatui
(Rust NIF built through rustler) and the release still wraps Burrito.

The owner decided to switch the product TUI to Breeze **before** phase 02
(server/sessions), because removing the ratatui NIF/rustler toolchain and
Burrito before the service phase materially simplifies the server/release
platform.

Decision
--------

**1. Breeze is the TUI direction.** Migrate as a Breeze-native UI:
inline-first transcript in terminal scrollback, compact command deck and
overlays/palettes, no permanent sidebar. Keep `CodingAgent.UI` as the
containment boundary; session/store/binding logic stays renderer-independent.

**2. Composer key semantics (owner decision).** Plain Enter is **always**
a newline and never sends. Sending is bound to **Ctrl+Enter AND
Shift+Enter**, because terminal/shell reliability varies and either one can
be dropped. Alt+Enter stays as the legacy ESC-CR alias (legacy terminals
encode Shift+Enter that way). The keymap remains data, configurable through
`ui.toml` `[keys]`; the ExRatatui default keymap was updated immediately
(ADR 011).

**3. Order and packaging.** The Breeze migration, removal of
`ex_ratatui`/`rustler`/Burrito, and the switch to `mix release` with
`include_erts: true` happen before phase 02. ExRatatui remains in the tree
only until Breeze reaches feature parity and the cutover gates pass.

Consequences
------------

- Phase 02 builds on a NIF-free (except SQLite) Breeze client and OTP
  release; no Burrito payload/extraction cache remains.
- The migration is staged (deps/config → view shell → feature-parity wiring
  → real-terminal gates → dependency/release removal) and covered by
  `Breeze.Test` interaction/snapshot tests.
- Enter-send muscle memory from other tools is deliberately not adopted;
  multi-line composition is the default.
- First migration slice landed: Breeze/Termite/BackBreeze are pinned in the
  main app, the custom composer implicit implements Enter-newline /
  Ctrl+Shift+Enter-send from the `ui.toml` keymap spec, and the opt-in
  `mix tui --breeze` view provides the inline-scrollback command deck,
  streaming status, transcript events, tool output and approval/budget/doom/
  question prompts. Slash commands `/help`, `/stats`, `/agent`, `/model`,
  `/sessions`, `/new`, `/export`, `/undo`, `/compact`, `/catalog`,
  `/keymaps` and `/quit` (plus in-flow palettes/overlays) are wired in the
  Breeze view, and the `@` file picker uses the confined `ListFiles` fetch
  with async loading/filtering. Subagent tabs reuse `UI.Tabs` for child
  subscriptions/transcript folding and `/subagents` switches the active view
  (panel transcript or inline scrollback). The question wizard supports
  single/multi-select, default selection, custom answers and Esc-skip-all,
  and async session/decision failures resync status instead of leaving the
  view stuck on `running`. `/tools` toggles compact/expanded tool output
  (compact is the default; long output shows a head preview and an
  elision hint, and panel mode re-renders existing tool entries while
  inline scrollback applies it to output written after the toggle),
  `/sidebar` opens the session card overlay (identity, todos and active
  subagents; Breeze has no permanent sidebar), and `/debug` toggles a
  diagnostics line in the deck. Amendment 2026-12-24: the owner restored the
  permanent sidebar panel, so the product now defaults to Breeze's fixed
  panel layout (`screen: :fullscreen`, sidebar left, bounded transcript
  column right) and hides the terminal cursor to leave only Breeze's composer
  cursor. `--inline` keeps the inline-scrollback layout available. The
  composer threads the whole `ui.toml`
  keymap through `ComposerImplicit`: send, editing actions
  (`insert_newline`, `backspace`, `delete`, `cursor_*`, `kill_*`) and view
  actions (`toggle_tool_output`, `switch_agent`,
  `history_prev`/`history_next`, `interrupt`, `abort`) are executed from
  the keymap; editing overrides replace Breeze's hardcoded textarea keys
  (unbound non-printable keys are consumed so Breeze's implicit is not a
  second authority), and a coverage test pins every default action to an
  owner. `scroll_up`/`scroll_down` are documented as terminal-owned
  scrollback actions in the inline view. Amendment 2026-12-25: panel
  transcript scrolling was ported back to the line-based tail-offset
  viewport from ADR 028 (`UI.Breeze.Transcript`: lazy tail measurement of
  actual wrapped lines, exact partial-entry clipping, per-view
  `Tabs.scroll_offset`), replacing the estimated entry-window scroller;
  `PgUp`/`PgDn` page with one-line overlap, `Alt+Up`/`Alt+Down` scroll a
  line, `Alt+Home`/`Alt+End` jump to top/tail, and the status line shows
  lines scrolled up. Stream output and appended entries keep a scrolled
  view anchored; a new prompt re-attaches the primary view to the tail.
  Esc keeps the double-press semantics for stop/quit, and sent prompts
  feed a recall history. The
  single-question rendering crash (`progress` nil with one question) is
  fixed. The `/sessions` picker is a session manager now: live
  metadata filtering (`/`), workspace/all-store scope (`a`), switch on
  Enter, new session (`n`), Markdown/JSON export (`e`/`E`), rename (`r`)
  and confirmed delete (`d` then `y`; the active session is protected and
  a live non-active session is stopped before deletion). A bare `/` in the
  empty composer opens the command palette (`Commands.filter` live,
  Enter runs, Esc restores the typed `/query` as text so spilled paths are
  messages).
- Cutover landed: `ex_ratatui`, `rustler`, `rustler_precompiled` and the
  ExRatatui UI modules/tests are removed, Burrito is removed from `mix.exs`
  and config, and `mix release` with `include_erts: true` is the release.
  `mix tui` (and the OTP release) now start the Breeze-native TUI directly;
  `--breeze`/`CODING_AGENT_UI=breeze` remain accepted as no-ops from the
  opt-in period. The generated release start script is patched at assemble
  time to forward `bin/coding_agent start <args>` after `--` as plain args;
  `CLI.run/2` strips the release markers (`--no-halt`, `--`) so
  `--resume`/`--store`/`--agent`/`--workspace-manifest` and the initial
  prompt reach the release CLI as documented. ADR 012, 035 and 048 are
  superseded by this record.
