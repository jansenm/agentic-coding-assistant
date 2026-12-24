<!--
SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>

SPDX-License-Identifier: MPL-2.0
-->

# Turn latency and round count — the investigation plan

**Status (2026-11-01):** Phase 0 is instrumented and in use; **F1 landed**
(and the tail was capped on 2026-11-01); F2–F6 are open. The §2 rows that
had gone stale are corrected in place, §6 has a third reading and a
counted peer reading, and §9 is answered. The counters no longer show a
multiple between the harnesses — see §6 "The peer, counted" and §8's first
risk; the original "feels slower" is now a UI/task-mix question. The
history is kept: a *Result* / *Status* note marks where the plan met the
tree, rather than rewriting what was only hypothesised then.

**Observation.** Working in opencode (same machine, same repo, same model
class) turns feel faster than in this harness, without an obvious gain in
quality. The complaint has two halves that must be measured separately:

- **more rounds** — the harness invites more model calls per turn;
- **slower rounds** — each call takes longer once it is made.

They compose: `time = rounds × seconds_per_round`. A 2× round count and a
2× per-round cost look identical from the outside, and a fix for one looks
like a failure if the other dominates. Everything below is sorted by
which side of that product it belongs to.

> **What is verified vs. hypothesised.** Facts marked *(verified)* were
> read out of this tree today, with `file:line`. Everything else is a
> hypothesis with a falsifier. Do not promote a hypothesis to a fact
> before Phase 1.

---

## 1. The two quantities, as a shape

The request this harness sends has a single volatile block **behind**
everything:

```
[ system: base + agent + env(constants) ]        ← byte-stable per session
[ user ] [ assistant tool_calls ] [ tool ] [ assistant ] [ tool ] ...
[ user: <system-reminder> model · git · date · todos · budget · capabilities ]
```

Every cache a provider offers is a *prefix* cache. A counter in the
**first** message means no prefix ever repeats — see H1. Since F1 the
volatile state rides ONE trailing user message
(`Prompt.append_state_block/2`, `session.ex:2835-2838`), and since
`ea6e2d0` the constants — harness, platform, working directory, store —
are part of the base prompt. The trailer is re-sent uncached on every
round, so it is capped at 4,096 B (`Prompt.trailer_max/0`); the todo share
is 2,560 B and is fitted where the list enters the session
(`Prompt.fit_todos/1`, review N141). The number a stable prefix saves is
the whole context; the number the trailer costs is `size × rounds`.

---

## 2. What is already known about this tree *(verified)*

| Fact                                                                                                                                                                                       | Where                                                                                                     |
|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------|
| The per-call blocks (model, git, date, todos, budget, capabilities) ride **one trailing `<system-reminder>` user message**; the system message is session-constant and carries only the constants | `prompt.ex:754` (`append_state_block/2`), `session.ex:2835-2838`; constants in `Prompt.base/4` |
| The budget block speaks in **bands**, not numbers; the round band flips only at 80 % and 100 % of the budget | `prompt.ex:644-697` (`budget_block/1`, `rounds_band/1`)                                                   |
| `%Usage{}` carries `cached_tokens` (and `cost`, `cost_basis`, `balance`, `marker`); `Usage.cache_hit_ratio/1` is the only ratio, and it refuses a bucket that exceeds input | `session/usage.ex:42-51`, `144-152`                                                                      |
| Tool calls in a round run **sequentially** (`Enum.reduce`), though the prompt invites parallel calls                                                                                       | `session/tool_runner.ex:45-75`; `priv/coding-agent/prompts/default.txt`                                   |
| `read_file` with neither `offset` nor `limit` returns the **whole file**; the prompt says "Read the full file before editing it"                                                           | `tools/read_file.ex:17,61`; `default.txt`                                                                 |
| `edit` is exact-match only: `String.replace/4` after an exact `occurrences/1` count; 0 matches is a hard error, 2+ is ambiguous. No normalization fallback                                 | `tools/edit.ex:101-156`                                                                                   |
| A primary session sees **16** tools: 7 read-only, 8 gated, 1 delegation                                                                                                                    | `tools.ex:109` (`all/1`); `move_region` added in `08e20b7`                                               |
| `ollama_cloud` rides the **OpenAI-compatible** path: shipped layer 0 sets `provider = "openai"`, `base_url = https://ollama.com/v1`, `backend = "ollama"`; an empty user table does not erase it (deep merge) | `priv/coding-agent/config.toml`; `user_config.ex:144-153` |
| One round is atomic: if any call in it needs approval, **every** result is held until the human answers                                                                                    | `session.ex:2247-2271`                                                                                    |
| Default round budget is 100; the stored TUI session carried 200                                                                                                                            | `config.ex:33`; store                                                                                     |
| The `compact` tool exists and was called **once in 838** tool calls (2026-11-01); auto-compaction (and the manual call) still does most of the work | store display of `tui-00MVRX…`                                                                             |
| Tool output already spills to the scratch instead of re-running a command                                                                                                                  | `core/spill.ex` (ADR 038)                                                                                 |
| `Usage` accumulates one provider call's **whole prompt** per round and is durable across resumes; the stored message/display rows are the (post-compaction) context, **not a call log**. 838 tool calls in the 2026-11-01 session, 46 stored assistant rows | store (`tui-00MVRX…`) |
| A long-lived session can carry **644 M** cumulative input — see §8: ~2 100 calls at a ~300 k compaction line, not a doubled count                                                                                                                          | store (`Usage.input_tokens`)                                                                             |

The 644 M row is the old session, which has since been deleted (the store
now holds `tui-00MVRX…` and seven smaller ones), so the number is history —
the mechanism was re-measured on 2026-11-01: 838 tool calls, 46 stored
assistant rows and 119.9 M cumulative input in ONE session, with 84 rounds
in the current process. See §8 and review N142. The "anomaly" was the same
denominator confusion, not a double count.

---

## 3. Hypotheses

Ranked by expected effect × cost to test. Each has a falsifier, because
the plan is to kill hypotheses, not to collect them.

### H1 — the system message changes every round, so the prefix cache mostly misses *(latency)*

**Claim.** `Tool rounds this turn: N / 100` is in the system message.
Round 2 differs from round 1 inside the *first* message — before every
other message in the request — so the provider's prefix cache misses and
the whole transcript is re-prefilled on every call. Cost grows
quadratically within a turn, latency linearly, and the input bill is paid
at the uncached rate.

**Signature.** Round N of a turn is slower than round 1; cache-hit ratio
far below the ~80 % a stable prefix gives. In opencode, later rounds of a
turn are flat or faster.

**Falsifier.** Cache-hit ratio is already high (provider ignores the
tail of the system message, or no caching on that route), or per-round
latency is flat as the transcript grows.

**Confidence.** Confirmed by controlled experiment (below) — this is no
longer a hypothesis.

**Confirmed (2026-10-24): 99 % → 0 % from one line.** Direct probe of the
harness's own call path (`Session.Request.build/3` → `ReqLLM.stream_text/3`
→ `StreamResponse.usage/1`), 9 049-token prompt, `max_tokens: 4`, same
prefix every time:

| request | input | cached | hit |
|---|---|---|---|
| stable system message (warm) | 9 049 | 8 960 | 99 % |
| **+ one line in the system message: `Tool rounds this turn: 2 / 100`** | 9 059 | **0** | **0 %** |
| stable system message again | 9 049 | 8 960 | 99 % |

One line in the *first* message costs the entire prefix, and removing it
restores the cache immediately — so nothing else in the request is
responsible. The provider is not ignoring the block's position, it is
keying on the exact bytes.

**Size threshold, or the test measures nothing.** At 2 549 tokens the same
probe reported `cached: 0` on every call; at 9 049 it hits. Any A/B has to
clear a few thousand tokens before a 0 means anything.

**What it does not prove.** The block also carries the live token counts
(`~110k / 1000k`, soft/hard distances), which move every round on their
own — deleting only the round counter would leave the prefix just as
volatile. The whole block is the problem, which is what F1's band shape
addresses.

**Measured (2026-10-24).** Ollama Cloud's OpenAI-compatible response
carries `usage.prompt_tokens_details.cached_tokens` — verified with one
request — and ReqLLM already normalizes exactly that field. The harness
discards it in `%Usage{}`; nothing new has to be fetched. The account
endpoint (`https://ollama.com/api/usage?range=24h`, hourly buckets with
`cached_input_tokens` and `usage_usd`) reported over a 24 h window:
86.7 M input tokens, **22.8 M cached (26 %)**, 743 requests. A
stable-prefix agent loop re-sends the whole transcript every round, so a
healthy ratio is 80 %-plus. The finding is therefore not "the cache never
hits" but "it hits for a quarter of the tokens when it should hit for
most of them" — and the experiment above says why: every round is a fresh
cache entry, so only the turns that repeat a byte-identical block can hit
at all.

**Caveat on that number — and what it implies.** The account endpoint is
per *key*, not per client, and the harness and opencode share one key
today. The 26 % is therefore a **blend**: opencode's share is presumably
the better-cached part, so the harness's own ratio is **at most 26 %**,
and the gap to 80 % is wider than the blend suggests. The harness's
credential lookup is `<PROVIDER>_API_KEY` then `auth.toml [<provider>]`
(`user_config.ex:206-219`), so one key per client is a config act, not a
code change — and once split, a `totals` delta across a single turn with
one client running gives the true ratio before any instrumentation lands.
The current hour's bucket is live, so this works at turn granularity.

**If the route reports nothing.** Still worth knowing as a fallback for
other providers: send the same long prefix twice, once with the last line
changed and once without. If the unchanged pair is much faster on the
second call and the changed pair is not, the provider caches on prefix
regardless of what the response says.

**Design tension.** The block exists for a reason (ADR 040: the model
should act at a step boundary before the hard line forces it). The fix is
not "delete it" — see F1.

### H2 — tool calls are serialized *(latency)*

**Claim.** The prompt tells the model it may batch independent calls; the
runner executes them one after another, each a confined child (`bwrap`,
`head -c | dd`). Four independent reads cost four spawns instead of one.

**Signature.** A round with k tool calls takes ≈ k × per-call time;
`tool_ms` dominates `llm_ms` on exploration rounds.

**Falsifier.** Tool time is a small fraction of round time, or the model
rarely emits more than one call per round (then H4 is the interesting
one).

**Confidence.** High as a mechanism; unknown as a share of the total.
**Cost to test.** Per-tool timing in `ToolRunner.execute/3`.
**Status 2026-11-01.** Still serial (`ToolRunner.execute/3` is one
`Enum.reduce`); `tool_ms` is 1.5 s of an 8.0 s round, 18.5 %.

### H3 — the tool mix is shell-heavy and every shell is a confined child *(latency)*

**Claim.** ~80 % of the stored session's calls were `shell`. Each pays
sandbox setup, and large stdin is the N107 path (EPIPE) — a failed call is
also a retried call.

**Signature.** Per-call wall time for `shell` ≫ `read_file`; occasional
EPIPE failures on big payloads.

**Falsifier.** `shell` and `read_file` have similar per-call cost.

**Confidence.** Medium. **Cost to test.** Same instrumentation as H2, plus
a grep of the store for `Broken pipe`.
**Status 2026-11-01.** Confirmed: `shell` is 507 of 838 calls (60 %). No
tool result carries an EPIPE failure (the two `Broken pipe` matches in the
display are source text a `grep` printed).

### H4 — one tool call per round, because a batched round is all-or-nothing *(rounds)*

**Claim.** The stored session shows 134 assistant messages / 133 calls.
The atomic round (any approval-needed call holds *all* results) teaches
the model that batching buys nothing until the human answers. The result
is one observation per LLM call, which is the most expensive way to
explore a repo.

**Signature.** Calls-per-round ≈ 1.0 over many sessions; every
exploration step is its own round.

**Falsifier.** Calls-per-round is > 1.5 in current sessions (the old
session is not representative), or rounds per task are the same in
opencode at the same model.

**Confidence.** Medium-high for the old session; unknown for today.
**Cost to test.** Query the store (already scripted) over the current
sessions.
**Status 2026-11-01.** Confirmed: the one turn measured end-to-end carried
53 tool calls in 53 rounds (22 reads, 18 shells, 10 edits, 3 `todowrite`),
and the session is ≈60 calls per turn. Not a preference — see §9 Q4.

**Note.** Partial delivery is not an option on the wire — an assistant
message with 3 calls needs 3 results in the same exchange. The available
levers are prompt-shaped (don't mix reads with approval-needing calls) or
transport-shaped (defer the gate, not the results).

### H5 — exact-match `edit` burns two rounds per failure *(rounds)*

**Claim.** Whitespace or indentation drift after a re-read produces
`old_string not found`; the model re-reads and retries. opencode's edit
matches through trimmed / whitespace-normalized / indentation-flexible /
block-anchor strategies, so the same drift is a non-event there.

**Signature.** Non-zero `old_string not found` / `ambiguous` counts in
the store; a visible read→edit→read→edit pattern.

**Falsifier.** Counts are zero across current sessions (the old session
shows 0, so this may not be *this* user's factor — but it is a per-model
constant worth removing before it becomes one).

**Confidence.** Medium. **Cost to test.** Grep the store.
**Status 2026-11-01.** 2 of 77 `edit` calls failed on `old_string not
found`; every other tool error was a `todowrite`. Real, but a small tax
here.

### H6 — the prompt teaches context management, and the policy is self-reinforcing *(rounds + latency)*

**Claim.** Three coupled instructions: "read the full file", "keep durable
facts in a todo's `notes`", "the soft line is near — compact or end the
turn". Full-file reads inflate the context; the soft line fires earlier;
the summary is lossy; the model re-reads what the summary dropped. The
`compact` lever itself is unused (0/5 135), so what remains is the churn.

**Signature.** Compaction inside short turns; the same file read twice
with nothing changed in between; a todo list carried as context on every
request.

**Falsifier.** Fewer than one compaction per several turns, and no
repeated reads.

**Confidence.** Medium. **Cost to test.** Compaction count per turn from
the store; duplicate-read detection.
**Status 2026-11-01.** Two compactions in 14 user turns (one idle pass at
240k/300k, one manual `compact`). The churn is real; duplicate-read
detection is still not measured.

### H7 — the prompt family is wrong for the model *(rounds, quality)*

**Claim.** `Prompt.family/1` matches only `claude`; every other model,
including the DeepSeek in the stored session, gets `default.txt`, which
the module describes as the strict calibration "tuned for local models".
Round count is a known symptom of a prompt written for a weaker model
being fed to a stronger one.

**Signature.** Rounds per task class differ between the two model
families on the same task.

**Falsifier.** Both families show the same rounds per task.

**Confidence.** Medium-low as a *round* cause, real as a *quality*
variable. **Cost to test.** One A/B, after Phase 0.

### H8 — the read-tool surface is ambiguous *(rounds)*

**Claim.** `list_dir`, `glob`, `grep`, `shell` and `read_file` overlap at
the edges; the prompt needs four lines to say which to prefer. Wrong-tool
calls are errors, and an error is a round.

**Signature.** `error:` results naming a wrong-tool condition; repeated
`glob` + `grep` pairs for the same target.

**Falsifier.** No wrong-tool errors in the store.

**Confidence.** Low-medium. **Cost to test.** Grep the store.
**Status 2026-11-01.** Falsified for the measured session: 838 tool calls,
no unknown-tool error. The overlap may still teach wrong-tool calls at the
edges; this store does not show them.

---

## 4. Signature → hypothesis

| You see | Look first at |
|---|---|
| Round 6 slower than round 2, in one turn | H1 |
| One tool call per assistant message | H4, then H8 |
| `tool_ms` ≫ `llm_ms` inside a round | H2, then H3 |
| `old_string not found` in the transcript | H5 |
| Compaction inside a turn shorter than 20 rounds | H6 |
| Same rounds, different quality | H7 |
| Cache hits in opencode but not here | H1 |

---

## 5. Phase 0 — instrument, change nothing else

One commit, no behavior change. Without this, every later fix is an
anecdote.

**Precondition: one API key per client.** While opencode and this harness
share a key, every account number is a blend of both, and the A/B in
Phase 1 is unmeasurable from outside. The harness resolves
`OLLAMA_CLOUD_API_KEY` first, then `auth.toml [ollama_cloud]`
(`user_config.ex:206-219`); opencode's key lives in its own config. Two
keys on ollama.com, one per client, and the usage endpoint becomes a
per-client instrument.

1. **`%Usage{}` gains `cached_tokens`** (and, if ReqLLM exposes it,
   `cache_write_tokens`). Aggregate in `Usage.add/2`, render in the
   sidebar footer next to the token totals. This is the datum that
   decides H1 — and it is already on the wire:
   `usage.prompt_tokens_details.cached_tokens`, mapped by
   `ReqLLM.Usage.normalize/1` (`deps/req_llm/lib/req_llm/usage/normalize.ex:87`).
   *Note:* the native Ollama endpoint reports the same number as
   `prompt_eval_cached_count`, which ReqLLM does **not** map — one more
   reason to keep the OpenAI-compatible route.
   **Landed 2026-10-24:** `%Usage{cached_tokens}` + `Usage.cache_hit_ratio/1`
   + a `cached in` sidebar row (hidden while the count is 0: "not
   reported" and "always missed" are indistinguishable, so the panel
   never claims a measured 0 %). The streaming path carries it too —
   `default_decode_stream_event/2` maps
   `prompt_tokens_details.cached_tokens` into the meta chunk
   (`defaults.ex:1657`), so it is the same number the turn already
   fetched.
2. **Per-round timing.** Record `llm_ms` and `tool_ms` for each round and
   keep them in session state (or broadcast an `{:round_metrics, ...}`
   event). No network, no disk, no new dependency.
   **Landed 2026-10-25:** `Core.Session.Timing` on the state (cumulative
   and per-turn), one `{:round_timing, %{round, llm_ms, tool_ms}}` event
   per finished round, and a `round` row in the sidebar (`llm + tools`).
   `llm_ms` is the provider call; `tool_ms` is everything it caused
   (gate, tools, subagents, todo/compact). A parked round's human wait is
   excluded — the tool clock starts where the round actually runs.
3. **Round metrics in the transcript or a `/stats` command**: rounds this
   turn, per-round input/cached/output, tool calls, tool wall time, cache
   hit ratio. A `/stats` slash command fits the TUI convention better
   than a debug log and stays out of the model's context.
   **Landed 2026-10-25:** `/stats` shows the session's rounds, `llm` and
   `tools` totals with their per-round averages, the current turn's
   calls and time, the token counts with the cached share, and what the
   provider billed. A snapshot per open (the TUI does not re-read per
   frame).
4. **Cost — landed 2026-10-24, and not the way this item first proposed.**
   A local `[pricing."<provider>:<model>"]` table was rejected: it is
   wrong for the next model, wrong for the cached rate, and wrong for the
   hours the provider bills at peak rates — ollama.com publishes exactly
   that two-tier schedule (`deepseek-v4.1-flash` at $0.30/$0.006/$1.20 per
   Mtok in peak hours, half off-peak). The catalog's per-model `cost` is
   no help either: it has no `ollama` provider at all, input/output only,
   and one rate.

   What the harness shows now is the provider's own accounting
   (`CodingAgent.Core.Costs`): `GET /api/usage?range=24h` sampled once per
   turn, and the **delta** of `usage_usd` is money actually spent —
   peak pricing, discounts and per-model rates already inside it. The
   first sample is only a baseline, so a fresh session shows no cost. A
   second read, `GET /api/balance`, gives the remaining credits for the
   period ($7.17 of $60 at the time of writing, which is why this was not
   an "eventually" item).

   Both are derived from the **host** of the provider's `base_url` — no
   config field, no new credential; a local daemon is silent. Portability
   is a capability, not an endpoint: a provider whose billing API stops
   following its wire (OpenRouter) earns a `usage = "<dialect>"` field
   shaped like `discover`, when that second implementation exists.
   Granularity is per turn, not per round; the account is per key, so the
   number is the session's only with a dedicated key.

**Exit criterion:** one real turn yields a table of rounds with a hit
ratio and a time split. Do not proceed on vibes.

**Status 2026-10-25:** the instruments exist (items 1-4); the exit
criterion is met *in form*, not yet *in use*: no real turn has been read
through `/stats` since. The next live turn should produce the first
before/after table (Phase 1) — the numbers to compare against are the
33-minute, 200-round turn of `tui-15426` (29.0 M input / 27.6 M cached =
95 %, 351k output, $0.88 for 365 calls).

**Status 2026-10-28:** read in use. One live session produced the first
before/after row (the table in §6): 150 rounds, 7.4 s/round, 98 % cached.
The credits row was readable, the cost row was not — it never appeared,
because `add_usage/2` discarded the sampled state (review P38, fixed the
same day). The cost half wants a fresh run — and got one: the third
reading (§6, 2026-11-01) carries the provider's own `$1.35`.

**Status 2026-11-01: one instrument lied.** `/stats` reported the
*process's* rounds against the *session's* tokens after a resume, because
`timing` was missing from `resume_opts/2` while `usage` was carried
(review N142, fixed in `362a307`). Any per-round row read after a restart
divides two lifetimes; the third reading marks the rounds column. The
exit criterion is met in form AND in use now — but a before/after table is
only as trustworthy as its denominator.

---

## 6. Phase 1 — the A/B, before any fix

Same task, same repo state, same model, same starting context. Three
task classes, because they stress different mechanisms:

| Class | Task | Stresses |
|---|---|---|
| A | a question answerable from 2-3 files | rounds per observation (H4, H8) |
| B | one-file edit + run the tests | edit exactness (H5), shell cost (H3) |
| C | multi-file exploration, then a change | cache (H1), compaction (H6) |

Measure per class: rounds, total wall time, per-round wall time, cache hit
ratio, tool calls per round, tool time share, edit failures, compactions.
Quality proxy: tests pass, diff size, whether the answer needed a
follow-up.

Record both harnesses. If opencode's per-round numbers are not
recoverable from its own session store, use wall-clock timing on the CLI
as the fallback — a coarse number still discriminates a 2× effect.

**Exit criterion:** a ranked cause list with numbers, or a finding that
the effect does not reproduce (which is also a result).

**Caveats to state in the comparison:** opencode is being run *in its own
repo* here, with a prompt tuned for it; a task in a third repo is the
fairer setting.

**First live reading (2026-10-28).** One session, read through `/stats`
by hand (the popup could not be copied — review P37, fixed in `a8487f4`).
The `rounds` line says 150 and the per-round averages agree (`llm` 628 s
/ 4.2 s, `tools` 487 s / 3.2 s). The `session` line and the money rows
(`cost`, `credits`) were readable but not carried over.

| | `tui-15426` (2026-10-25) | 2026-10-28 | `tui-00MVRX…` (2026-11-01) |
|---|---|---|---|
| rounds | 200 (one turn) | 150 (whole session) | 243 (process; lifetime is larger)\* |
| time per round | 9.9 s (turn wall time) | 7.4 s measured (llm 4.2 + tools 3.2) | 8.0 s measured (llm 6.5 + tools 1.5) |
| input per round | 145k | 381k | 386k\* |
| cached | 27.6 M = 95 % | 55.8 M = 98 % | 92.2 M = 98 % |
| uncached per round | 7.0k | 8.7k | 7.0k |
| output per round | 1.8k | 6.2k | 2.7k |
| tool calls per round | — | — | 1.0 (53 calls in 53 rounds, the one turn measured end-to-end) |
| tool time share | — | 43 % | 18.5 % |
| edit failures | 0 | — | 2 in 77 |
| compactions | — | — | 2 in 14 turns |
| cost | $0.88 (365 calls) | never appeared (P38, fixed) | $1.35 billed |

\* The rounds figure is the current PROCESS's, the tokens are the
SESSION's: before `362a307` a resume started the rounds at 1 while `usage`
kept the session total, so this quotient is inflated (review N142). The
earlier rows cannot be re-checked (their sessions are gone), and the
2026-10-28 row reports 150 rounds for 55.8 M cached — 372k per round, high
enough to suspect the same defect. The unmarked `cached`, `uncached` and
`output` figures are ratios of the same lifetime and survive it.

Token caveat: the `input / cached / output` columns are the harness's
counters (`%Usage{}`), not the provider's. For the same day the key's own
`/api/usage` reported 23.4 M in / 22.3 M cached / 170.9k out over 24 h —
the two rows do not reconcile, and the endpoint's hourly buckets do not
even sum to its own totals (N116). Compare token rows between runs, never
against the provider; the money row is the provider's.

Read: the per-round time is 25 % lower on a *harder* round — 2.6× the
prefix and 3.5× the output per round — and the in-flight turn ran at
2.6 s/call (9 calls, 23.3 s). The cache mechanism holds: the uncached
delta per round is the same order (7.0k → 8.7k), so the 98 % is mostly
the same tail over a larger prefix, not a second win. Tools are 43 % of
the round (3.2 of 7.4 s) — the next number to move (H3/H5).

Two honesty notes. The baseline is *wall* time per round; the 7.4 s here
is `llm_ms + tool_ms`, which excludes compaction, store writes and
scheduler gaps — so the comparison, if anything, understates the gain.
And the cost half is open for two reasons. The `cost` row never appeared:
`add_usage/2` threw away the sampled state, so every round re-baselined
and no delta was ever written (review P38 — the credits row did show,
because the balance rides a broadcast). And a fresh run is needed
anyway: cached tokens are paid every round, and 372k of them per round is
2.7× the baseline's 138k, so a better hit *ratio* on a larger prefix can
still cost more per round. Only the provider's own money row decides, and
that is the row to carry over next time.

**Read (2026-11-01).** The third reading says: the model still makes one
tool call per round — the one turn measured end-to-end carried 53 tool
calls in 53 rounds (22 reads, 18 shells, 10 edits, 3 `todowrite`), so H4
stands — and F5 is a small lever: the peer batches 1.16 tools per call,
which is worth ~14 % of its rounds. Over the session that is 838 tool calls in
14 user turns (≈60 per turn), with `shell` still 60 % of them (507/838),
so H3 stands. What moved is the tool share of the round: 18.5 % now
(5m56s of 32m10s) against 43 % in the 2026-10-28 row — F2's ceiling is
smaller, not gone. Edit failures are 2 in 77 calls and every other tool
error was a `todowrite`; no unknown-tool error at all, so H5 is a small tax
and H8 is falsified here. Two compactions in 14 user turns — one of them
the manual `compact` (1 of 838 tool calls) — so H6's churn is real, though
the lever is now being used.

The 372k-cached-per-round figure in the honesty note above is the N142
artifact, not a second prefix: divide the session's cached total by the
session's rounds (~850, from 838 tool calls at one per round plus the turn
ends) and the average context is ~140k — the same order as the baseline.
The money row ($1.35 billed) is unaffected.

**The peer, counted (2026-11-01).** opencode's own store
(`session_message`: one assistant row is one provider call, `content[]` the
parts of that call) holds 2 298 calls and 2 665 tool parts, so **1.16 tool
calls per call** — 1 825 calls with exactly one tool, 374 with two or more
(max 12). So it batches, but at ~1.2: batching saves ~14 % of the rounds
(2 665 → 2 298), not the 3–4× the older anecdote implied. Per call it
writes 833 output tokens and 2 069 chars of reasoning, and its
`created → streamed` time is **4.24 s mean, 2.59 s median** (p90 9.0 s).
Its last turns are 42, 53 and 85 calls in 194, 380 and 500 s — 4.6–7.2 s
of wall per round.

Our side, read later the same day because the session is live: 977 tool
calls over 15 turns ≈ 992 lifetime rounds (a round is one provider call;
tool calls plus turn ends is a lower bound), so **0.98 tool calls per
round**, 881 output tokens and 2 471 chars of reasoning per call. The
current process reports **4.31 s per round** of `llm_ms` and 1.94 s of
`tool_ms` (230 rounds), i.e. 6.25 s of wall per round. The one task both
harnesses ran (the merge-and-review turn in the second reading) took
opencode 53 calls in 380 s; the TUI had passed 53 rounds at 7m23s when the
snapshot was written.

So the counters say the gap is **~1.1–1.5×, not multiples**: same cache
ratio (98 %), comparable calls per turn (42–85 vs 53), comparable provider
time (4.24 vs 4.31 s), ours writing ~6 % more output and ~19 % more
reasoning per call. The 10–12-call turns of the earlier reading are real
but sit beside 42–85-call turns; comparing the latter is the fair picture.
This is still not a controlled A/B — the tasks and the prompts differ —
but the order of magnitude is gone. **The original "feels slower" is not
reproduced in the model counters** — see §8's first risk. What remains is
the UI's own cost (streaming, rendering, input handling) and task mix, not
rounds or tokens.

---

## 7. Phase 2 — fixes, in this order

Each fix is its own commit with a before/after table from Phase 0's
metrics. Stop after any fix that reaches the target.

### F1 — make the prefix stable (H1)

Preferred shape: **the block speaks in bands, not numbers.** Below
`warn_at` send nothing; inside the band send "you are approaching the
soft line"; past `soft` send the current advice. The round counter and the
exact token count leave the prompt. The model keeps the decision it was
given in ADR 040 (act at a step boundary) while the prefix stays
byte-stable for most of a turn.

Fallback if the band text proves too coarse: keep the numbers, move the
block to a trailing message after the history (provider-dependent; some
reject a second system message, so this needs a capability check, not a
guess).

**Result (2026-10-25).** The band shipped (`8f3951c`, 98.4 % cached on
rounds 2-3) and the fallback became the shape for *all four* blocks, not
only the budget one — via a trailing `<system-reminder>` **user** message,
so no provider has to accept a second system message. Reason: the band
fixed the block that moved every round, but the **todo block** changes
whenever the model writes its list, which is by definition a change. On
the live session (121,345 tokens, a full cold pre-prefill = $0.018) two
`todowrite` calls in one day were exactly the two ~2 ct requests in the
provider's usage list, while warm rounds stayed under 1 ct. The same
mechanism covers the date row (midnight) and a band flip. The system
message is now session-constant; the tail is re-sent every round anyway,
so a change there costs the tail. opencode reached the same rule from the
other side (`session/instruction-state.ts`: freeze the baseline, render
changes as messages; `plugin/plan.ts`: "appending near the tail so the
cached prefix stays warm").

**Extended 2026-11-01.** The remaining blocks (env, todos, capabilities)
joined the tail, and the tail itself is capped at 4,096 B
(`Prompt.trailer_max/0`), with the constant half of the environment moved
into the base prompt (`ea6e2d0`) and the assembled size surfaced in
`/stats` (`41ab6a5`). The live session holds 97.9 % cached. The cap is a
guard rather than a target: the realistic trailer is ~1.4 kB, three
quarters of it the todo list.

**Target:** cache hit ratio > 80 % after round 1; per-round latency flat.
**Must not regress:** ADR 040's behavior — the model should still act
before the hard line. Measure compaction-forced-mid-turn count.

### F2 — parallel tool calls in the auto subset (H2)

Run the calls the gate classified `auto` concurrently, capped (4, like the
subagent cap), keeping the round atomic. Constraints to respect:

- the gate classifies the whole round first — it already does;
- start/finish events are currently ordered per call (review F2); parallel
  execution needs ids on the events or a stated unordered contract;
- a user stop between calls still has to be honored, so the runner needs a
  between-call interrupt check, not just a per-tool one;
- approval-needed calls stay serial — they park anyway.

**Target:** `tool_ms` on a 4-read round drops to ≈ 1 call, not 4.

**Status 2026-11-01:** open — `ToolRunner.execute/3` is still one
`Enum.reduce`. The prize is smaller than the first reading suggested:
tools are 18.5 % of the round now, not 43 %.

### F3 — reduce the edit-retry tax (H5)

A strictly ordered fallback chain (exact → line-trimmed → whitespace-
normalized → indentation-flexible → block-anchor), each stage requiring
exactly one match, refusing otherwise, and reporting which strategy
matched. The fail-closed rule stays; ambiguity under normalization is
still an error. This is the one place where copying opencode's replacer
design is cheaper than inventing one.

**Target:** zero `old_string not found` on a task set that currently
produces them; never a wrong-location edit in the test suite.

**Status 2026-11-01:** open, and smaller here than feared — 2 of 77 `edit`
calls failed on `old_string not found`, and every other tool error was a
`todowrite` (since guarded). Worth removing before it becomes a tax, not
before the per-call cost work.

### F4 — trim the coaching, keep the data (H6)

Drop the per-request prose about step boundaries and `compact`; keep the
band advice (F1). Reconsider "read the full file before editing" — the
rule is right for correctness and expensive for context; a read of the
target region plus surrounding context, with a follow-up read when the
edit fails, may dominate. Measure duplication reads and compaction count.

**Target:** compactions per turn halve; repeated reads disappear.

**Status 2026-11-01:** open — `default.txt` still says "Read the full file
before editing it" and still explains `compact`. Compaction runs twice in
14 user turns, so the churn is real; the manual `compact` tool was used
once.

### F5 — batch by policy, not by hope (H4)

A prompt rule — "do not mix a call that needs approval with observation
calls" — plus the measurement. Cheap, reversible, measurable. Only after
F1/F2, because a batched round is only faster once the round itself is
cheap.

**Status 2026-11-01:** open, and now aimed at the right thing. The model
does NOT batch: 53 tool calls in 53 measured rounds, and the store's whole
session is ≈60 calls per turn. The peer batches 1.16 tools per call, so
the ceiling is ~14 % of the rounds — worth trying, not a fix for the
perceived slowdown.

### F6 — later, separately

Tool-surface collapse (H8), a prompt family for non-Claude models (H7),
and the 644 M accounting anomaly. These are real, but they are not the
first thing to prove.

**Status 2026-11-01:** the 644 M anomaly is resolved (§8) and H8 is
falsified for the measured session (no unknown-tool error in 838 calls).
The tool-surface collapse and the non-Claude prompt family are still open;
the latter is now the more interesting of the two, because the per-call
gap to opencode sits in output volume, which a prompt family can move.

---

## 8. Risks, and what cancels the plan

- **The effect does not reproduce.** → **This is where the counters now
  point (2026-11-01).** Provider time per call is 4.24 s in opencode
  against 4.31 s here; tool calls per call 1.16 against 0.98; output
  tokens per call 833 against 881; the cache ratio is 98 % on both sides.
  The effect the plan started from is not visible in the model layer.
  What survives is the metrics work (Phase 0) and the tail/cache rule
  (F1); F2 and F5 are small levers (18 % of the round, ~14 % of the
  rounds), not the cause. The next investigation is the UI's own cost and
  task mix, which this plan does not measure.
- **The provider does not cache on this route.** H1's mechanism is dead;
  F1 still removes pointless prompt churn, but check `cached_tokens`
  before spending a day on it.
- **Per-round timing itself is noisy.** Wall time is dominated by how much
  the model writes; record output tokens alongside `llm_ms` and compare at
  similar output size, or a terse round will look like a fast one.
- **Instrumentation changes behavior.** No extra provider calls, no disk
  writes per round.
- **The 644 M input count is a double count.** → **Resolved 2026-11-01.**
  It was not a double count: `Usage` accumulates the whole prompt of every
  provider call and is durable across resumes, while the stored
  message/display rows are the post-compaction context, not a call log.
  644 M at a ~300 k compaction line is ≈2 100 calls, which matches a
  long-lived session. The real defect was on the *other* counter —
  `timing` did not survive a resume (review N142, fixed in `362a307`), so
  `/stats` divided one lifetime's tokens by another lifetime's rounds.
  The money row was never affected: it is the provider's own delta.
- **The per-round denominator is a different lifetime from its numerator.**
  A resumed session before `362a307` reported the process's rounds and the
  session's tokens. Any table read from an older build has this defect;
  re-read it on the current build before comparing, and never divide the
  `usage` totals by `timing.rounds` across a restart.

---

## 9. Open questions for the owner

1. ~~Does the ollama-cloud route fill `prompt_tokens_details.cached_tokens`?~~
   **Answered (2026-10-24): yes.** The OpenAI-compatible response carries
   it (verified), ReqLLM maps it, the harness drops it. The route is also
   confirmed: layer 0 in `priv/coding-agent/config.toml` sets
   `provider = "openai"` + `base_url = https://ollama.com/v1`, and the
   empty user table does not erase it.
   **Also answered:** both clients do share one key, so the 26 % is a
   blend and the harness's own ratio is at most that.
2. ~~May the budget block become band-only (F1), or is the exact count part
   of ADR 040's contract?~~ **Answered (2026-10-25):** it became band-only,
   and then moved to the tail; ADR 040's contract is the *decision* (act at
   a step boundary), not the number. The numbers stayed in the sidebar.
3. ~~`/stats` as a slash command, or metrics in the session export only?~~
   **Answered:** it is a slash command and writes a copy (`y`), because the
   popup itself was not copyable (P37).
4. ~~Is "one tool call per round" acceptable to you as a style, or is
   batching a goal in itself?~~ **Answered by measurement (2026-11-01):**
   it is not a style — the model makes one call per round (53 in 53
   measured rounds). The peer harness batches, but only 1.16 tools per
   call (374 of 2 298 calls carry two or more), which is worth ~14 % of
   the rounds; its turns are 42–85 calls, not 10–12. Batching is a small
   lever, not a style question.

---

## 10. Non-goals

Startup time, `mix test` wall time (≈ 98 s, its own topic), the sandbox's
process-spawn cost as a general question, a benchmarking harness, and any
rewrite of the turn loop. This plan is about *this* asymmetry: the same
work costing more turns, or slower turns, than a peer harness.

---

## 11. Addendum 2026-12-25 — same model, new "feels slower" report

The owner reported again that the coding agent with the same model
(`ollama_cloud:deepseek-v4.1-flash`) feels much slower than opencode and
takes visibly more tool rounds ("let me check this, check that"). The
counters in §6 were read before the UI work; this is a fresh config/prompt
comparison, **not yet a controlled A/B**. Deferred: the owner wants to
finish the concept/UI phases first before spending live rounds on this.

**Verified config differences (read from the host today):**

| | coding-agent (`~/.config/coding-agent/config.toml`) | opencode (`~/.config/opencode/*`, `~/.local/state/opencode/model.json`) |
|---|---|---|
| model | `ollama_cloud:deepseek-v4.1-flash` | recent: `ollama-cloud/deepseek-v4.1-flash:1214` |
| reasoning / variant | `reasoning_effort = "high"` (global, sent as req_llm's `:reasoning_effort`) | per-model variant: `deepseek-v4.1-flash:1214` → `default` (bare `deepseek-v4.1-flash` and `:1017` are set to `high`) |
| round budget | `max_tool_rounds = 200` | not set |
| compaction | soft `300000`, hard `450000` | `auto: true`, `prune: true`, `reserved: 150000` |
| UI verbosity | full transcript | `verbosity: "medium"` |

The model IDs also differ by suffix (`:1214` in opencode's state). The
reasoning-variant mapping is the first thing to pin down: opencode's
`default` variant for the model opencode was actually running, against our
explicit `high`, is the largest single config-level lever and is a
config-only A/B.

**Hypotheses, ranked by expected effect × cost:** (each needs an A/B or
measurement; do not promote to fact)

1. **Reasoning effort is higher here (config).** Our explicit `high` against
   opencode's `default` variant for `:1214` would inflate hidden reasoning
   and the number of "let me check" steps. *Test:* start the coding agent
   with `reasoning_effort = "default"` (or `medium`) and repeat the same
   task; compare rounds, output tokens, reasoning chars, wall time.
2. **Prompts push exploratory behaviour (H6/H7).**
   `priv/coding-agent/agents/build.md` says "Work directly and verify after
   acting: read before editing, run the tests, check the diff" and "When
   something is uncertain, look it up in the code rather than guessing";
   `priv/coding-agent/prompts/default.txt` says "Read the full file before
   editing it" and "Search the codebase to understand the task". Together
   with `high`, this rewards more read/verify loops than direct action.
   *Test:* prompt tightening (F4) is already open; add "batch independent
   calls", "stop exploring when enough context is present" and remove
   repeated reassurance prose.
3. **Tool calls still run sequentially (H2/F2).** `ToolRunner.execute/3` is
   one `Enum.reduce`; opencode runs independent calls of a round
   concurrently. Every read/search spawns its own `bwrap` process, so the
   serial sum is visible. *Test:* F2 (bounded parallel auto calls, stable
   result order).
4. **Tool outputs stay in context until compaction.** Opencode's
   `compaction.prune = true` discards old tool outputs; our harness keeps
   large outputs until the soft/hard line. Larger contexts slow every
   round and encourage re-verification. *Test:* measure average context /
   cached tokens per round and compare with pruning old tool results.

**Order if resumed:** (1) config-only reasoning-effort A/B first, then
prompt tightening, then F2 parallel tools, then tool-output pruning. The
config/UI phases of `05-ui-navigation.md` stay the priority until the
owner can use the coding agent comfortably again.
