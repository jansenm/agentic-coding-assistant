# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.CompactionTest do
  # async: false — the wall-clock-budget test mutates the GLOBAL
  # `:compaction_wall_clock_ms` app env. ExUnit runs all async modules
  # first, then sync modules serially, so a sync module cannot race an
  # async one. Was `async: true`, which let a concurrent compaction see
  # the 50ms budget and fail.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias CodingAgent.Core.Compaction
  alias CodingAgent.Core.Events
  alias CodingAgent.Core.Interrupt
  alias CodingAgent.Core.Session.{Compactor, State, Usage}

  defp msg(text, role \\ :user) do
    %ReqLLM.Message{role: role, content: [ReqLLM.Message.ContentPart.text(text)]}
  end

  defp tool_msg(name, text) do
    %ReqLLM.Message{
      role: :tool,
      name: name,
      tool_call_id: "c-#{name}",
      content: [ReqLLM.Message.ContentPart.text(text)]
    }
  end

  defp assistant_call(name, args) do
    %ReqLLM.Message{
      role: :assistant,
      content: [],
      tool_calls: [
        %ReqLLM.ToolCall{id: "c-#{name}", function: %{name: name, arguments: Jason.encode!(args)}}
      ]
    }
  end

  defp ctx(n, chars_per \\ 1000) do
    msgs =
      for _i <- 1..n do
        msg(String.pad_leading("m", chars_per, "x"), :assistant)
      end

    %ReqLLM.Context{messages: [msg("system", :system) | msgs]}
  end

  defp state(opts \\ []) do
    State.new(
      Keyword.merge(
        [
          id: "compaction-test",
          context: ctx(90),
          model: "ollama:test",
          status: :idle,
          # a fixed small window so the limits are deterministic in tests
          context_window: 200_000,
          compaction_soft_limit: 100_000,
          compaction_hard_limit: 136_000
        ],
        opts
      )
    )
  end

  # -- pure plumbing (split / apply / render) -----------------------------------

  test "split: :none when there is nothing worth compacting" do
    assert Compaction.split([msg("a"), msg("b")]) == :none
  end

  test "split: keeps the system message out of the summary span" do
    assert {:ok, old, keep} = Compaction.split(ctx(90).messages)
    refute Enum.any?(old, &(&1.role == :system))
    refute Enum.any?(keep, &(&1.role == :system))
    # at least min_keep survive
    assert length(keep) >= Compaction.min_keep()
  end

  test "split: the tail never starts on a bare tool result" do
    # 1 user + 12 assistant/tool exchanges: force a cut that would land
    # on a tool result without the boundary rule
    msgs =
      [msg("hi", :user)] ++
        Enum.flat_map(1..12, fn i ->
          [assistant_call("read_file", %{path: "/f#{i}"}), tool_msg("read_file", "body #{i}")]
        end)

    assert {:ok, _old, keep} = Compaction.split(msgs)
    assert hd(keep).role in [:user, :assistant]
  end

  test "split: a kept assistant call keeps its tool results" do
    msgs =
      [msg("hi", :user)] ++
        Enum.flat_map(1..12, fn i ->
          [assistant_call("grep", %{pattern: "p#{i}"}), tool_msg("grep", "r#{i}")]
        end)

    assert {:ok, _old, keep} = Compaction.split(msgs)

    # if an assistant call is in the tail, its tool result follows it
    keep
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.each(fn [a, t] ->
      if a.role == :assistant and (a.tool_calls || []) != [] do
        assert t.role == :tool
      end
    end)
  end

  test "apply: keeps the system message and prepends the summary" do
    compacted = Compaction.apply(ctx(30), "the summary")
    msgs = ReqLLM.Context.to_list(compacted)

    assert hd(msgs).role == :system
    assert Enum.at(msgs, 1).role == :user
    assert summary_text(Enum.at(msgs, 1)) =~ "the summary"
    assert summary_text(Enum.at(msgs, 1)) =~ "compacted"
  end

  test "apply on a tiny context is a no-op" do
    ctx = ctx(2)
    assert Compaction.apply(ctx, "s") == ctx
  end

  test "apply does not resurrect the system message count" do
    # the live bug: after compaction the stored context had ZERO system
    # messages, so with_environment/with_todos silently no-op'd
    compacted = Compaction.apply(ctx(30), "s")
    assert Enum.count(ReqLLM.Context.to_list(compacted), &(&1.role == :system)) == 1
  end

  test "summary_message?/prior_summary identify our synthetic summary" do
    compacted = Compaction.apply(ctx(30), "durable fact: 42")
    [sys, summary | _] = ReqLLM.Context.to_list(compacted)

    assert Compaction.summary_message?(summary)
    refute Compaction.summary_message?(sys)
    refute Compaction.summary_message?(msg("an ordinary user turn"))
    assert Compaction.prior_summary(compacted) =~ "durable fact: 42"
    # the wrapper header is stripped, so it can be fed back as prior-summary
    refute Compaction.prior_summary(compacted) =~ "Conversation summary"
  end

  test "prior_summary is nil when no summary is present" do
    assert Compaction.prior_summary(ctx(5)) == nil
  end

  test "render skips a prior summary (it is carried forward separately)" do
    compacted = Compaction.apply(ctx(30), "unique-prior-marker")

    rendered =
      Compaction.render_chunks(ReqLLM.Context.to_list(compacted), 1_000_000) |> Enum.join("\n\n")

    refute rendered =~ "unique-prior-marker"
  end

  test "apply replaces the prior summary, not accumulating them" do
    once = Compaction.apply(ctx(30), "first")
    twice = Compaction.apply(once, "second")
    msgs = ReqLLM.Context.to_list(twice)

    assert Enum.count(msgs, &Compaction.summary_message?/1) == 1
  end

  test "split excludes the prior summary from the span (review N16)" do
    # after a compaction the summary sits at the head; later messages
    # accumulate. A split must pick the LATER span, never the summary (else
    # render empties it and the provider summarizes nothing, overwriting the
    # summary).
    compacted = Compaction.apply(ctx(30), "prior fact")

    grown =
      ReqLLM.Context.to_list(compacted) ++
        for _ <- 1..40, do: msg(String.duplicate("x", 1000), :assistant)

    assert {:ok, old, keep} = Compaction.split(grown)
    refute Enum.any?(old, &Compaction.summary_message?/1)
    refute Enum.any?(keep, &Compaction.summary_message?/1)
    # and when nothing but the summary + min_keep remain, split is :none
    assert Compaction.split(ReqLLM.Context.to_list(compacted)) == :none
  end

  test "trim keeps the summary pinned, like the system prompt (review N20b)" do
    compacted = Compaction.apply(ctx(30), "durable fact 1056 tests")

    grown =
      ReqLLM.Context.to_list(compacted) ++
        for _ <- 1..60, do: msg(String.duplicate("x", 2000), :assistant)

    ctx = %ReqLLM.Context{messages: grown}
    assert {:ok, trimmed, dropped} = Compaction.trim(ctx, 100)
    assert dropped > 0

    kept = ReqLLM.Context.to_list(trimmed)
    assert Enum.any?(kept, &Compaction.summary_message?/1)
    assert Compaction.prior_summary(trimmed) =~ "durable fact 1056 tests"
    # the summary stays right after the system message
    assert Enum.at(kept, 0).role == :system
    assert Compaction.summary_message?(Enum.at(kept, 1))
  end

  # -- the summarizer request (template + rolling) ------------------------------

  test "apply caps an oversized summary so it cannot become the overflow (review N18)" do
    huge = String.duplicate("x", 100_000)
    compacted = Compaction.apply(ctx(30), huge)
    stored = Compaction.prior_summary(compacted)
    assert byte_size(stored) < 30_000
    assert stored =~ "summary truncated"
  end

  test "the summary cap keeps head AND tail, so Next Move/Relevant Files survive (N30)" do
    # The template ends with Next Move + Relevant Files; head-first
    # truncation dropped exactly those. Build a summary whose tail is
    # identifiable.
    huge =
      "## Objective\n- start\n" <>
        String.duplicate("- detail line\n", 3_000) <>
        "## Next Move\nNEXT-MOVE-SENTINEL\n## Relevant Files\nRELEVANT-FILES-SENTINEL"

    stored = Compaction.prior_summary(Compaction.apply(ctx(30), huge))
    assert stored =~ "## Objective"
    assert stored =~ "NEXT-MOVE-SENTINEL"
    assert stored =~ "RELEVANT-FILES-SENTINEL"
  end

  test "the summary cap is a BYTE cap, not graphemes (N31)" do
    # multibyte text: 4x the grapheme count in bytes. The old String.slice
    # cut 24_000 graphemes = 96k bytes, 4x the nominal cap.
    stored = Compaction.prior_summary(Compaction.apply(ctx(30), String.duplicate("𝄞", 30_000)))
    assert byte_size(stored) < 25_000
    # still valid UTF-8 after the byte-boundary cut
    assert String.valid?(stored)
  end

  test "summary_prompt without a prior summary: template, no prior block" do
    prompt = Compaction.summary_prompt("USER: do the thing", nil)

    assert prompt =~ "<conversation>\nUSER: do the thing\n</conversation>"
    refute prompt =~ "<prior-summary>"
    # the full section template is present (none silently optional)
    for section <- [
          "## Objective",
          "## Important Details",
          "## Work State",
          "### Completed",
          "### Active",
          "### Blocked",
          "## Next Move",
          "## Relevant Files"
        ] do
      assert prompt =~ section
    end

    assert prompt =~ "Keep every section, even when empty"
    assert prompt =~ "Preserve exact file paths, symbols, commands, error strings"
    assert prompt =~ "Do not mention the summary process"
  end

  test "summary_prompt demands measurements and test results verbatim (review N17)" do
    prompt = Compaction.summary_prompt("USER: do the thing", nil)
    assert prompt =~ "measurements"
    assert prompt =~ "test results"
    assert prompt =~ "exit codes"
    assert prompt =~ "NUMBERS"
  end

  test "summary_prompt with a prior summary: carry-forward rules present" do
    prompt = Compaction.summary_prompt("USER: more", "## Objective\n- old goal")

    assert prompt =~ "<prior-summary>\n## Objective\n- old goal\n</prior-summary>"
    assert prompt =~ "Carry forward objectives"
    assert prompt =~ "the conversation wins"
    assert prompt =~ "anything you do not carry into the new summary is lost"
  end

  test "prior summary is framed as prior-summary, never as conversation (review N22)" do
    prompt = Compaction.summary_prompt("USER: more", "## Objective\n- old goal")
    # the prior must not appear inside the <conversation> block
    [conv_block | _] = String.split(prompt, "<prior-summary>", parts: 2)
    refute conv_block =~ "old goal"
  end

  test "summary_message?/1 tolerates leading whitespace (review N21)" do
    msg = %ReqLLM.Message{
      role: :user,
      content: [
        ReqLLM.Message.ContentPart.text(
          "  \n[Conversation summary — earlier messages were compacted]\n\nbody"
        )
      ]
    }

    assert Compaction.summary_message?(msg)
    assert Compaction.prior_summary([msg]) == "body"
  end

  test "a header-only summary has no prior body, not the header (review N21)" do
    msg = %ReqLLM.Message{
      role: :user,
      content: [
        ReqLLM.Message.ContentPart.text(
          "[Conversation summary — earlier messages were compacted to save context. The recent exchanges below are verbatim.]"
        )
      ]
    }

    assert Compaction.summary_message?(msg)
    assert Compaction.prior_summary([msg]) == nil
  end

  test "total_chars counts text parts" do
    msgs = [msg("hello"), msg("world", :assistant)]
    assert Compaction.total_chars(msgs) == 10
  end

  test "render flattens text blocks with roles" do
    rendered =
      Compaction.render_chunks([msg("hello"), msg("world", :assistant)], 10_000)
      |> Enum.join("\n\n")

    assert rendered == "[user] hello\n\n[assistant] world"
  end

  test "render carries tool names and call arguments (ADR 037)" do
    msgs = [
      assistant_call("read_file", %{path: "lib/foo.ex"}),
      tool_msg("read_file", "defmodule Foo")
    ]

    rendered = Compaction.render_chunks(msgs, 10_000) |> Enum.join("\n\n")
    assert rendered =~ "read_file"
    assert rendered =~ "lib/foo.ex"
    assert rendered =~ "[tool:read_file]"
  end

  test "a tool result is kept whole to 8k chars, then kept head AND tail" do
    under =
      Compaction.render_chunks([tool_msg("shell", String.duplicate("x", 8_000))], 100_000)
      |> Enum.join()

    refute under =~ "truncated for the summary"

    # the verdict of a test run lives at the END; head-only truncation
    # kept the compile noise and dropped it
    body = String.duplicate("x", 30_000) <> " VERDICT 922 passed"
    out = Compaction.render_chunks([tool_msg("shell", body)], 100_000) |> Enum.join()
    assert out =~ "truncated for the summary"
    assert out =~ "922 passed"
  end

  test "call arguments are bounded too, not only results" do
    big = assistant_call("write_file", %{path: "a.ex", content: String.duplicate("y", 20_000)})
    rendered = Compaction.render_chunks([big], 100_000) |> Enum.join()
    assert rendered =~ "truncated for the summary"
    assert byte_size(rendered) < 5_000
  end

  test "trim drops oldest complete exchanges, keeps the system message" do
    ctx = ctx(40, 5_000)
    assert {:ok, trimmed, dropped} = Compaction.trim(ctx, 1_000)
    assert dropped > 0
    msgs = ReqLLM.Context.to_list(trimmed)
    assert hd(msgs).role == :system
    assert length(msgs) < 41
  end

  test "trim is a no-op when already under target" do
    assert Compaction.trim(ctx(5), 1_000_000) == :none
  end

  # -- the session-level trigger decision (Compactor.decide/2) ------------------

  test "decide: known usage below the limit is :none (no chars fallback)" do
    s = state(usage: %{last_input_tokens: 20_000})
    assert Compactor.decide(s, 100_000) == :none
  end

  test "decide: projected chars can trigger even when the count lags" do
    # last_input_tokens is 20k (the provider has not seen the tool result
    # yet) but the context is already huge: the projected size triggers
    s = state(usage: %{last_input_tokens: 20_000}, context: ctx(400, 5_000))
    assert {:ok, {_old, _keep}} = Compactor.decide(s, 100_000)
  end

  test "decide: at/above the limit compacts" do
    s = state(usage: %{last_input_tokens: 136_000})
    assert {:ok, {old, keep}} = Compactor.decide(s, 136_000)
    assert length(keep) >= Compaction.min_keep()
    assert old != []
  end

  test "decide: no usage (first turn) falls back to the chars plan" do
    assert {:ok, {_old, _keep}} = Compactor.decide(state(), 100_000)
    assert Compactor.decide(state(context: ctx(3)), 100_000) == :none
  end

  # -- manual /compact (Compactor.compact_now/2) -------------------------------

  test "can_compact? is false for a context too short to split" do
    refute Compactor.can_compact?(state(context: ctx(3)))
    assert Compactor.can_compact?(state())
  end

  test "can_compact? is false in test_mode (the summary is a provider call)" do
    refute Compactor.can_compact?(state(test_mode: true))
  end

  test "compact_now summarizes BELOW both limits (the human asked)" do
    # last_input_tokens 1k: neither the soft nor the hard limit would fire,
    # but a manual compaction must still run.
    s = state(usage: %{last_input_tokens: 1_000})
    assert Compactor.decide(s, Compactor.soft_limit(s)) == :none

    {s2, :changed} =
      Compactor.compact_now(s, :user, fn _state, span, _prior ->
        {:ok, "sum of #{byte_size(span)}"}
      end)

    msgs = ReqLLM.Context.to_list(s2.context)
    assert hd(msgs).role == :system
    assert Enum.at(msgs, 1).role == :user
    assert s2.compaction_backoff == 0
  end

  # Found live 2026-10-01: a reasoning model spent the whole `max_tokens`
  # budget on thinking over a ~300k-char span and returned text: "", so
  # compaction failed deterministically. The output cap is NOT set here;
  # the applied summary is bounded by `Compaction.bound_summary/1` instead.
  test "the summarizer opts set no output cap (reasoning models spend it all thinking)" do
    opts = Compactor.summarize_opts(receive_timeout: 60_000)
    refute Keyword.has_key?(opts, :max_tokens)
    assert opts[:receive_timeout] == CodingAgent.Core.Config.compaction_inactivity_ms()
  end

  # The compaction agent (ADR 044): a user-authored `compaction` definition
  # supplies a MODEL (cheaper worker) and a PROMPT (what to preserve). With
  # none present, behavior is exactly as before (session model, no system
  # message). Both seams are pure, so no provider is touched.
  test "a compaction agent's pinned model wins; otherwise the session model (ADR 044)" do
    s = state(model: "ollama:session", scope_root: nil)

    # no definition at all -> session model
    assert Compactor.compaction_model(s, nil) == "ollama:session"

    pinned = %CodingAgent.Core.Agent{
      name: "compaction",
      prompt: "",
      source: "t",
      model: "ollama:cheap"
    }

    assert Compactor.compaction_model(s, pinned) == "ollama:cheap"

    model_less = %CodingAgent.Core.Agent{name: "compaction", prompt: "", source: "t", model: nil}
    assert Compactor.compaction_model(s, model_less) == "ollama:session"
  end

  test "the shipped compaction agent is found by name (ADR 044)" do
    {:ok, agents} = CodingAgent.Core.Agent.load(nil)
    assert Enum.any?(agents, &(&1.name == "compaction"))
  end

  # ADR 044 caveat: a pinned compaction model must be able to HOLD the
  # span. resolve_target/3 is pure — the caller passes the catalog result —
  # so each case is testable without a catalog. The third element is the
  # WHY (review N67): the caller says the drop in the transcript, so the
  # reason is part of the contract, not an implementation detail.
  #
  # The second element is the WINDOW the budget is computed from, not a
  # char cap: capacity is a token question and the char budget is a
  # separate, measured conversion (`input_budget/2`).
  describe "resolve_target/3 (the pinned-model window guard)" do
    test "no pin: session model, the session's own window" do
      assert Compactor.resolve_target("ollama:session", "ollama:session", :session) ==
               {"ollama:session", :session, :none}
    end

    test "a pinned model with a big window keeps its window as the budget input" do
      # no 300k ceiling any more: the budget derives from this window
      assert Compactor.resolve_target("ollama:session", "openai:gpt-4o", {:ok, 200_000}) ==
               {"openai:gpt-4o", 200_000, :none}
    end

    test "a KNOWN too-small pinned window falls back to the session model" do
      # 2 000 tokens -> 1 000 usable tokens, under the 8 000 floor
      assert Compactor.resolve_target("ollama:session", "tiny:model", {:ok, 2_000}) ==
               {"ollama:session", :session, :too_small}
    end

    test "an UNKNOWN window falls back to the session model (review N58)" do
      # The pin's window cannot be verified as big enough, so it must not be
      # handed the full span; the session model (known good) summarizes.
      assert Compactor.resolve_target("ollama:session", "ollama:cheap", :unknown) ==
               {"ollama:session", :session, :unknown}
    end

    # review N67: `:loading` and `:unknown` are the same fallback with
    # different prospects — one heals in seconds, the other never will. The
    # reason must not collapse them, or the transcript promises a resolution
    # that `:unknown` cannot deliver.
    test "a LOADING window is a different reason than an UNKNOWN one (review N67)" do
      assert {"ollama:session", :session, :loading} =
               Compactor.resolve_target("ollama:session", "ollama:cheap", :loading)
    end
  end

  describe "input_budget/3 (derived, not a constant)" do
    defp budget(window, overrides \\ []) do
      Compaction.input_budget(
        window,
        Keyword.get(overrides, :ratio, 2.5),
        span_fraction: 0.5,
        inactivity_ms: Keyword.get(overrides, :inactivity_ms, 120_000),
        prefill_tokens_per_sec: Keyword.get(overrides, :prefill_tps, 1_000)
      )
    end

    test "reproduces the old 300k constant at 1k tok/s and a 2.5 ratio" do
      # 120 s × 1 000 tok/s = 120k tokens, × 2.5 = 300k chars — the constant
      # was this budget all along, written without its units
      assert budget(500_000) == 300_000
    end

    test "the prefill budget binds on a window that could hold far more" do
      assert budget(1_000_000) == 300_000
      assert budget(4_000_000) == 300_000
    end

    test "a smaller window binds instead of the prefill budget" do
      # 200k tokens -> half = 100k tokens, × 2.5
      assert budget(200_000) == 250_000
      # 16k tokens -> half = 8k tokens, × 2.5
      assert budget(16_000) == 20_000
    end

    test "a longer inactivity budget raises the span with no code change" do
      assert budget(1_000_000, inactivity_ms: 300_000) == 750_000
    end

    test "a faster provider prefill raises the span with no code change" do
      assert budget(1_000_000, prefill_tps: 2_000) == 600_000
    end

    test "the measured ratio converts tokens to chars, 4 is not assumed" do
      # 120k tokens: 2.5 chars/token (this repo) vs 4 (prose)
      assert budget(1_000_000) == 300_000
      assert budget(1_000_000, ratio: 4.0) == 480_000
      assert budget(1_000_000, ratio: 2.0) == 240_000
    end
  end

  describe "render_chunks/2 (a span over budget becomes slices)" do
    test "under the budget is unchanged; over it is head+tail truncated with a marker" do
      small = [msg("hello"), msg("world", :assistant)]
      assert Compaction.render_chunks(small, 1_000) == ["[user] hello\n\n[assistant] world"]

      big = [msg(String.duplicate("x", 5_000))]
      out = hd(Compaction.render_chunks(big, 1_000))
      assert out =~ "summarize input truncated"
      assert byte_size(out) < 1_500
    end

    test "there is no built-in default to fall back to" do
      big = [msg(String.duplicate("x", 50_000))]
      assert big |> Compaction.render_chunks(1_000_000) |> hd() |> byte_size() > 50_000
    end

    test "a truncation boundary never splits a UTF-8 codepoint" do
      # one invalid byte in the body is the "Failed to build streaming
      # request" failure class; an odd budget forces the split
      text = String.duplicate("é", 5_000) <> String.duplicate("x", 10)
      out = hd(Compaction.render_chunks([msg(text)], 1_003))

      assert out =~ "summarize input truncated"
      assert String.valid?(out)
    end
  end

  describe "chunked summary (the fold)" do
    test "packs in order, never above the budget, never splitting a message" do
      msgs = for i <- 1..6, do: msg(String.duplicate("#{i}", 1_000), :assistant)

      chunks = Compaction.render_chunks(msgs, 2_500)

      assert length(chunks) > 1
      assert Enum.all?(chunks, &(byte_size(&1) <= 2_500))
      # order preserved: the first slice holds the first message, not the last
      assert hd(chunks) =~ String.duplicate("1", 1_000)
      refute hd(chunks) =~ String.duplicate("6", 1_000)
    end

    test "one summarize call per slice, each folding the previous answer" do
      # 16 × 60k chars, keep 6 -> the OLD span is ~600k; the derived
      # budget for a session with no measured ratio is
      # min(250k, 120k) × 4.0 = 480k chars -> two slices
      s = state(context: ctx(16, 60_000), usage: %{last_input_tokens: 1_000})
      parent = self()

      summarizer = fn _state, span, prior ->
        send(parent, {:slice, byte_size(span), prior})
        {:ok, "summary-#{byte_size(span)}"}
      end

      {s2, :changed} = Compactor.compact_now(s, :user, summarizer)

      assert_received {:slice, first_size, nil}
      assert_received {:slice, second_size, "summary-" <> _}
      assert first_size <= 480_000
      assert second_size <= 480_000

      # the LAST answer is what is stored: a small budget costs calls, not
      # memories
      assert Compaction.prior_summary(s2.context) == "summary-#{second_size}"
    end

    test "the transcript says how many parts, so a chunked compaction is not silent" do
      assert Compactor.note_text(:hard, 900_000, 2) =~ "in 2 parts"
      refute Compactor.note_text(:hard, 900_000, 1) =~ "parts"
    end
  end

  describe "chars_per_token/1 (the session's own ratio)" do
    defp ratio_state(chars, seen_tokens) do
      %State{
        id: "ratio",
        context: ReqLLM.Context.new([ReqLLM.Context.user(String.duplicate("x", chars))]),
        model: "m",
        status: :idle,
        usage: %Usage{last_input_tokens: seen_tokens}
      }
    end

    test "measures from the last prompt instead of assuming 4" do
      assert Compactor.chars_per_token(ratio_state(2_500, 1_000)) == 2.5
    end

    test "clamps both ends into the safe direction" do
      # denser than 2 chars/token: a smaller budget than the tokens allow
      assert Compactor.chars_per_token(ratio_state(1_000, 1_000)) == 2.0
      # prose-like: still capped at 4, never above
      assert Compactor.chars_per_token(ratio_state(8_000, 1_000)) == 4.0
    end

    test "falls back to the documented default before any prompt was counted" do
      assert Compactor.chars_per_token(ratio_state(2_500, 0)) ==
               Compaction.default_chars_per_token()
    end
  end

  test "the agent body is a SYSTEM message; the template stays the USER request (ADR 044)" do
    agent = %CodingAgent.Core.Agent{
      name: "compaction",
      prompt: "Always preserve the ticket id.",
      source: "t"
    }

    msgs = Compactor.summary_context("OLD SPAN", nil, agent) |> ReqLLM.Context.to_list()

    assert [%ReqLLM.Message{role: :system} = sys, %ReqLLM.Message{role: :user} = user] = msgs
    assert text_of(sys) =~ "Always preserve the ticket id."
    # the user message is still the built-in template, not the body
    assert text_of(user) =~ "OLD SPAN"
  end

  test "without an agent there is no system message (today's behavior)" do
    msgs = Compactor.summary_context("OLD SPAN", nil, nil) |> ReqLLM.Context.to_list()
    assert Enum.map(msgs, & &1.role) == [:user]
  end

  defp text_of(%ReqLLM.Message{content: content}) do
    content |> Enum.filter(&(&1.type == :text)) |> Enum.map_join("", & &1.text)
  end

  test "compact_now is :nothing when there is nothing to summarize" do
    s = state(context: ctx(3))

    {s2, :nothing} =
      Compactor.compact_now(s, :user, fn _state, _span, _prior -> flunk("must not summarize") end)

    assert s2 == s
  end

  test "compact_now is structurally inert in test_mode" do
    s = state(test_mode: true)

    {s2, :nothing} =
      Compactor.compact_now(s, :user, fn _state, _span, _prior -> flunk("must not summarize") end)

    assert s2 == s
  end

  # review N41: a failure is NEVER reported as `:nothing` — the model must
  # be able to tell "asked too early" from "the summarizer failed".
  test "compact_now reports a summarize failure as {:failed, reason}, not :nothing" do
    s = state(usage: %{last_input_tokens: 1_000})

    log =
      capture_log(fn ->
        assert {s2, {:failed, :timeout}} =
                 Compactor.compact_now(s, :user, fn _state, _span, _prior ->
                   {:error, :timeout}
                 end)

        assert s2.compaction_backoff == 3
      end)

    assert log =~ "compaction failed"
  end

  test "compact_now honors an existing backoff without a provider call (N41)" do
    s = state(usage: %{last_input_tokens: 1_000}, compaction_backoff: 2)

    assert {^s, {:failed, :backoff}} =
             Compactor.compact_now(s, :user, fn _state, _span, _prior ->
               flunk("must not summarize")
             end)
  end

  # review N43: a stop during the summarize cancels it and reports
  # :interrupted instead of blocking the whole wall clock.
  test "compact_now is :interrupted when the user stops during the summary (N43)" do
    s = state(usage: %{last_input_tokens: 1_000}, id: "n43-#{System.unique_integer()}")
    Interrupt.clear(s.id)

    parent = self()

    task =
      Task.async(fn ->
        Compactor.compact_now(s, :user, fn _state, _span, _prior ->
          send(parent, {:summarize_started, self()})

          receive do
            :release -> {:ok, "too late"}
          after
            2_000 -> {:ok, "too late"}
          end
        end)
      end)

    assert_receive {:summarize_started, _worker}, 1_000
    Interrupt.request(s.id)

    assert {^s, :interrupted} = Task.await(task, 2_000)
    assert s.compaction_backoff == 0
    Interrupt.clear(s.id)
  end

  # -- the trigger is visible (owner report 2026-10-24) -------------------------
  #
  # Four causes, one string, until 2026-10-24: `hard`, `soft`, `agent`,
  # `user` all printed "· compacting context (this can take a while)…" and
  # "· context compacted". Answering "why did that just happen?" needed the
  # store, the message BLOBs and the log timestamps. The lines now name the
  # cause, and BOTH the store row and the transcript read the same function.

  describe "the trigger names itself" do
    defp drain(id, n \\ 8) do
      Enum.flat_map(1..n, fn _ ->
        receive do
          {:agent, ^id, event} -> [event]
        after
          0 -> []
        end
      end)
    end

    test "the four causes read differently, and none is the old generic line" do
      texts = for t <- [:hard, :soft, :agent, :user], do: Compactor.note_text(t)

      assert length(Enum.uniq(texts)) == 4
      assert Enum.at(texts, 0) =~ "hard limit reached"
      assert Enum.at(texts, 1) =~ "soft limit while idle"
      assert Enum.at(texts, 2) =~ "the agent asked"
      assert Enum.at(texts, 3) =~ "you asked"
      refute Enum.any?(texts, &(&1 =~ "compacting context (this"))
    end

    test "compacted_text/1 differs per cause and stays one line" do
      for t <- [:hard, :soft, :agent, :user] do
        line = Compactor.compacted_text(t)
        assert line =~ "context compacted"
        refute line =~ "\n"
      end

      assert Compactor.compacted_text(:agent) != Compactor.compacted_text(:user)
    end

    test "a hard pass announces itself as hard, in the event and in the store row" do
      id = "trigger-hard-#{System.unique_integer([:positive])}"
      _ = Registry.register(CodingAgent.EventRegistry, {Events.key(), id}, nil)

      s = state(id: id, usage: %{last_input_tokens: 136_000})

      {_s2, true} =
        Compactor.maybe_compact(s, fn _state, _span, _prior ->
          {:ok, "## Objective\n- ship it"}
        end)

      events = drain(id)

      assert Enum.any?(events, fn
               {:info, text} -> text =~ "hard limit reached"
               _ -> false
             end)

      # the summary itself rides the event: the TUI shows the human what
      # the model now starts from
      assert Enum.any?(events, fn
               {:context_compacted, _keep, :hard, "## Objective\n- ship it"} -> true
               _ -> false
             end)

      rows = CodingAgent.Core.Session.Store.display(id)
      assert Enum.any?(rows, &(&1.kind == :info and &1.text =~ "context compacted — hard"))
      assert Enum.any?(rows, &(&1.kind == :summary and &1.text == "## Objective\n- ship it"))
    end

    test "the agent's tool and the human's /compact are told apart" do
      for {trigger, expected} <- [agent: "the agent asked", user: "you asked"] do
        id = "trigger-#{trigger}-#{System.unique_integer([:positive])}"
        _ = Registry.register(CodingAgent.EventRegistry, {Events.key(), id}, nil)

        s = state(id: id, usage: %{last_input_tokens: 1_000})

        {_s2, :changed} =
          Compactor.compact_now(s, trigger, fn _s, _span, _prior -> {:ok, "sum"} end)

        events = drain(id)

        assert Enum.any?(events, fn
                 {:info, text} -> text =~ expected
                 _ -> false
               end),
               "#{trigger} did not announce itself: #{inspect(events)}"

        assert Enum.any?(events, fn
                 {:context_compacted, _keep, ^trigger, _summary} -> true
                 _ -> false
               end)
      end
    end

    test "the idle pass says soft, not hard" do
      id = "trigger-soft-#{System.unique_integer([:positive])}"
      _ = Registry.register(CodingAgent.EventRegistry, {Events.key(), id}, nil)

      # between soft (100k) and hard (136k)
      s = state(id: id, usage: %{last_input_tokens: 101_000})
      {_s2, true} = Compactor.maybe_compact_idle(s, fn _s, _span, _prior -> {:ok, "sum"} end)

      events = drain(id)

      assert Enum.any?(events, fn
               {:info, text} -> text =~ "soft limit while idle"
               _ -> false
             end)

      assert Enum.any?(events, fn
               {:context_compacted, _keep, :soft, _summary} -> true
               _ -> false
             end)
    end
  end

  # -- warn-once ----------------------------------------------------------------

  test "warn_approaching: warns once at 80% of the soft limit" do
    s0 = state(usage: %{last_input_tokens: 90_000})
    # soft limit 100k -> warn at 80k; 90k warns
    {s1, true} = Compactor.warn_approaching(s0)
    assert s1.compaction_warned == true
    {s2, false} = Compactor.warn_approaching(s1)
    assert s2 == s1
  end

  test "warn_threshold/1 is 80% of the soft limit the sidebar shares" do
    s = state()
    assert Compactor.warn_threshold(s) == trunc(Compactor.soft_limit(s) * 0.8)
  end

  test "warn_approaching: does not warn below 80%" do
    s0 = state(usage: %{last_input_tokens: 50_000})
    {s1, false} = Compactor.warn_approaching(s0)
    assert s1.compaction_warned == false
  end

  # -- the operation: task budget, failure, abnormal exit ------------------------

  test "maybe_compact applies the summary and reports changed" do
    s = state(usage: %{last_input_tokens: 136_000})

    {s2, true} =
      Compactor.maybe_compact(s, fn _state, span, _prior ->
        {:ok, "summary of #{byte_size(span)}"}
      end)

    msgs = ReqLLM.Context.to_list(s2.context)
    # system + summary + tail
    assert hd(msgs).role == :system
    assert Enum.at(msgs, 1).role == :user
    assert s2.compaction_backoff == 0
    assert s2.compaction_warned == false
  end

  # review N46: the empty-answer retry re-entered `do_compact`, which
  # broadcast the "compacting context…" note — so the transcript recorded
  # the start twice. The note now lives before the retry loop.
  test "the empty-answer retry does not duplicate the 'compacting…' note" do
    id = "n46-#{System.unique_integer([:positive])}"
    _ = Registry.register(CodingAgent.EventRegistry, {Events.key(), id}, nil)
    s = state(id: id, usage: %{last_input_tokens: 136_000})
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    summarizer = fn _state, _span, _prior ->
      n = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)
      if n == 1, do: {:error, :empty_summary}, else: {:ok, "recovered"}
    end

    # the retry logs its reason; the NOTE is what this test asserts
    {{_s2, true}, log} = with_log(fn -> Compactor.maybe_compact(s, summarizer) end)
    assert log =~ "summarizer returned an empty answer; retrying once"

    notes =
      Enum.count(1..5, fn _ ->
        receive do
          {:agent, ^id, {:info, text}} -> String.contains?(text, "compacting context")
        after
          0 -> false
        end
      end)

    assert notes == 1
  end

  # review N67: the N58 guard dropped the pin silently, so the configured
  # (and paid for) compaction model was never used and no one could tell.
  # The note is emitted once per REASON, not once per session: `:loading`
  # heals on the catalog-ready re-resolve, and a later `:unknown` is a
  # different fact. `note_pin_dropped/2` is public for the same reason
  # `warn_approaching/1` is: the contract is testable without a provider.
  describe "note_pin_dropped/2 (review N67)" do
    defp pinned_state(id, opts \\ []) do
      root = Path.join(System.tmp_dir!(), "pin-drop-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, ".coding-agent/agents"))
      on_exit(fn -> File.rm_rf!(root) end)

      File.write!(
        Path.join(root, ".coding-agent/agents/compaction.md"),
        "---\nname: compaction\ndescription: Summarizes an older span.\nmode: internal\n" <>
          "model: ollama:cheap\n---\nbody\n"
      )

      state(Keyword.merge([id: id, scope_root: root, model: "ollama:session"], opts))
    end

    defp notes(id, n \\ 5) do
      Enum.flat_map(1..n, fn _ ->
        receive do
          {:agent, ^id, {:info, text}} -> [text]
        after
          0 -> []
        end
      end)
    end

    test ":none says nothing and records nothing" do
      id = "pin-none-#{System.unique_integer([:positive])}"
      _ = Registry.register(CodingAgent.EventRegistry, {Events.key(), id}, nil)

      s = pinned_state(id)
      assert Compactor.note_pin_dropped(s, :none) == s
      assert notes(id) == []
    end

    test "a dropped pin is said once, naming the pin and the model that runs instead" do
      id = "pin-unknown-#{System.unique_integer([:positive])}"
      _ = Registry.register(CodingAgent.EventRegistry, {Events.key(), id}, nil)

      s = pinned_state(id)
      s2 = Compactor.note_pin_dropped(s, :unknown)

      assert s2.compaction_pin_dropped == :unknown

      assert [text] = notes(id)
      assert text =~ "ollama:cheap"
      assert text =~ "ollama:session"
      assert text =~ "summarizes instead"

      # the same reason again: the user has read it, do not repeat it
      assert Compactor.note_pin_dropped(s2, :unknown) == s2
      assert notes(id) == []
    end

    test "a DIFFERENT reason is said again (loading heals, unknown does not)" do
      id = "pin-two-#{System.unique_integer([:positive])}"
      _ = Registry.register(CodingAgent.EventRegistry, {Events.key(), id}, nil)

      s = Compactor.note_pin_dropped(pinned_state(id), :loading)
      assert s.compaction_pin_dropped == :loading
      assert [loading_note] = notes(id)
      assert loading_note =~ "catalog is still loading"

      s2 = Compactor.note_pin_dropped(s, :too_small)
      assert s2.compaction_pin_dropped == :too_small
      assert [too_small_note] = notes(id)
      assert too_small_note =~ "too small"
    end

    test "test_mode stays structurally note-free" do
      id = "pin-testmode-#{System.unique_integer([:positive])}"
      _ = Registry.register(CodingAgent.EventRegistry, {Events.key(), id}, nil)

      s = pinned_state(id, test_mode: true)
      assert Compactor.note_pin_dropped(s, :unknown) == s
      assert notes(id) == []
    end

    # The wiring, end to end: a real compaction pass over a session whose
    # pinned compaction model the catalog cannot resolve. The pin must be
    # announced on the path that really calls the provider — and the pass
    # must still summarize (a drop is a fallback, not a failure).
    #
    # WHICH reason is the suite's timing, not the code's: this file is sync,
    # so it runs after the async ones and usually sees a warm catalog
    # (`:unknown`), but a targeted single-file run starts inside the ~3 s
    # warm (`:loading`). Both are the same decision, so the test pins the
    # REASON-to-TEXT coupling rather than the catalog's warm state.
    test "a compaction pass announces the dropped pin and still summarizes" do
      id = "pin-pass-#{System.unique_integer([:positive])}"
      _ = Registry.register(CodingAgent.EventRegistry, {Events.key(), id}, nil)

      s = pinned_state(id, usage: %{last_input_tokens: 136_000})

      {s2, true} = Compactor.maybe_compact(s, fn _state, _span, _prior -> {:ok, "a summary"} end)

      assert s2.compaction_pin_dropped in [:loading, :unknown]

      assert [drop] = Enum.filter(notes(id), &(&1 =~ "ollama:cheap"))
      assert drop =~ "ollama:session"
      assert drop =~ "summarizes instead"

      # the reason the state carries IS the reason the note gives
      assert drop =~
               if(s2.compaction_pin_dropped == :loading,
                 do: "still loading",
                 else: "does not know"
               )

      # the summary landed: the drop did not turn into a failure
      assert s2.compaction_backoff == 0
      assert Usage.last_input_tokens(s2.usage) < 136_000
    end
  end

  test "a successful compaction resets last_input_tokens to the shrunk size" do
    # The bug (found live): the sidebar shows Usage.last_input_tokens, and
    # a compaction left it at the pre-compaction 136k, so the display kept
    # showing the old number until the next provider turn happened to
    # report a fresh count.
    s = state(usage: %{last_input_tokens: 136_000})
    assert Usage.last_input_tokens(s.usage) == 136_000

    {s2, true} =
      Compactor.maybe_compact(s, fn _state, _span, _prior -> {:ok, "a short summary"} end)

    # the count now reflects the compacted context, not the old 136k
    assert Usage.last_input_tokens(s2.usage) < 136_000

    assert Usage.last_input_tokens(s2.usage) ==
             div(Compaction.total_chars(s2.context.messages), 4)

    # and it is what the next decision sees, so the shrunk context does
    # not immediately look over the limit again
    assert Compactor.decide(s2, Compactor.soft_limit(s2)) == :none
  end

  test "maybe_compact_idle uses the soft limit, not the hard one" do
    # 101k is between the soft (100k) and the hard (136k) limit: the idle
    # pass compacts, the pre-call hard pass would not.
    s = state(usage: %{last_input_tokens: 101_000})
    assert Compactor.decide(s, Compactor.hard_limit(s)) == :none
    assert {:ok, _} = Compactor.decide(s, Compactor.soft_limit(s))

    {_s2, true} =
      Compactor.maybe_compact_idle(s, fn _state, _span, _prior -> {:ok, "idle summary"} end)
  end

  test "maybe_compact_idle below the soft limit does nothing" do
    s = state(usage: %{last_input_tokens: 50_000})

    {s2, false} =
      Compactor.maybe_compact_idle(s, fn _state, _span, _prior -> flunk("must not") end)

    assert s2 == s
  end

  test "an empty summarizer answer is retried once before backing off (live :empty_summary)" do
    s = state(usage: %{last_input_tokens: 136_000})
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    summarizer = fn _state, _span, _prior ->
      n = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)

      # first call empty, second succeeds
      if n == 1, do: {:error, :empty_summary}, else: {:ok, "recovered summary"}
    end

    # the retry is a logged event: an empty answer is a provider oddity the
    # owner should be able to see, not a silent re-run
    {{s2, true}, log} = with_log(fn -> Compactor.maybe_compact(s, summarizer) end)
    assert log =~ "summarizer returned an empty answer; retrying once"
    assert Agent.get(counter, & &1) == 2
    assert s2.compaction_backoff == 0
    assert s2.context != s.context
  end

  test "a persistently empty summarizer backs off after the one retry" do
    s = state(usage: %{last_input_tokens: 136_000})
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    summarizer = fn _state, _span, _prior ->
      Agent.update(counter, &(&1 + 1))
      {:error, :empty_summary}
    end

    log =
      capture_log(fn ->
        {s2, false} = Compactor.maybe_compact(s, summarizer)
        assert s2.compaction_backoff == 3
      end)

    assert Agent.get(counter, & &1) == 2
    assert log =~ ":empty_summary"
  end

  test "maybe_compact on summarizer error keeps the context and backs off" do
    s = state(usage: %{last_input_tokens: 136_000})

    log =
      capture_log(fn ->
        {s2, false} =
          Compactor.maybe_compact(s, fn _state, _span, _prior -> {:error, :provider_down} end)

        assert s2.context == s.context
        assert s2.compaction_backoff == 3
      end)

    assert log =~ "compaction failed, keeping full context"
    assert log =~ ":provider_down"
  end

  test "maybe_compact on abnormal task exit keeps the context and backs off" do
    s = state(usage: %{last_input_tokens: 136_000})

    log =
      capture_log(fn ->
        {s2, false} =
          Compactor.maybe_compact(s, fn _state, _span, _prior -> raise "summarizer boom" end)

        assert s2.context == s.context
        assert s2.compaction_backoff == 3
      end)

    assert log =~ "summarizer boom"
    assert log =~ "compaction failed, keeping full context"
  end

  test "maybe_compact enforces the wall-clock budget" do
    Application.put_env(:coding_agent, :compaction_wall_clock_ms, 50)

    try do
      s = state(usage: %{last_input_tokens: 136_000})

      log =
        capture_log(fn ->
          {s2, false} =
            Compactor.maybe_compact(s, fn _state, _span, _prior -> Process.sleep(5_000) end)

          assert s2.context == s.context
          assert s2.compaction_backoff == 3
        end)

      assert log =~ "compaction summarize exceeded"
    after
      Application.delete_env(:coding_agent, :compaction_wall_clock_ms)
    end
  end

  test "maybe_compact during backoff skips and counts down (under the hard limit)" do
    s = state(usage: %{last_input_tokens: 101_000}, compaction_backoff: 2)

    {s2, false} =
      Compactor.maybe_compact(s, fn _state, _span, _prior -> flunk("must not summarize") end)

    assert s2.compaction_backoff == 1
  end

  test "maybe_compact during backoff still trims at the hard limit" do
    s =
      state(
        usage: %{last_input_tokens: 200_000},
        context: ctx(400, 5_000),
        compaction_backoff: 2
      )

    log = capture_log(fn -> assert {_s2, true} = Compactor.maybe_compact(s) end)
    assert log =~ "hard compaction limit"
  end

  test "maybe_compact in test mode is a structural skip" do
    s = state(usage: %{last_input_tokens: 136_000}, test_mode: true)

    {s2, false} =
      Compactor.maybe_compact(s, fn _state, _span, _prior -> flunk("must not summarize") end)

    assert s2 == s
  end

  test "maybe_compact below the limit only warns once" do
    s = state(usage: %{last_input_tokens: 90_000})

    {s1, true} =
      Compactor.maybe_compact(s, fn _state, _span, _prior -> flunk("must not summarize") end)

    assert s1.compaction_warned == true

    {s2, false} =
      Compactor.maybe_compact(s1, fn _state, _span, _prior -> flunk("must not summarize") end)

    assert s2 == s1
  end

  defp summary_text(%ReqLLM.Message{content: parts}) do
    Enum.map_join(parts, "", fn
      %ReqLLM.Message.ContentPart{text: t} -> t
      _ -> ""
    end)
  end
end
