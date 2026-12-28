# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.TranscriptTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Breeze.Transcript

  defp info(text), do: %{role: :info, text: text}
  defp info(text, id), do: %{role: :info, text: text, id: id}

  defp entries(n), do: Enum.map(1..n, &info("line #{&1}"))

  defp tool(id, name, content), do: %{role: :tool, id: id, label: "tool · #{name}", text: content}

  describe "layout and height" do
    test "an info entry is its label, wrapped body and air row" do
      assert Transcript.height(info("x"), 80) == 3
      assert length(Transcript.layout_entry(info("x"), 80).lines) == 3
    end

    test "long lines wrap at the pane width and the height follows" do
      narrow = Transcript.height(info(String.duplicate("x", 100)), 20)
      wide = Transcript.height(info(String.duplicate("x", 100)), 100)
      assert narrow > wide
    end

    test "markdown, reasoning, tool and assistant entries all lay out" do
      mixed = [
        %{role: :assistant, text: "# Plan\n\n- **bold** item\n\n```\ncode line\n```"},
        %{role: :reasoning, text: "## Think\n\n- reason"},
        %{role: :summary, text: "the summary text"},
        tool("t1", "shell", "line 1\nline 2"),
        %{role: :user, text: "hello", agent: "build"}
      ]

      for entry <- mixed do
        layout = Transcript.layout_entry(entry, 40)
        assert layout.height == length(layout.lines)
        assert layout.height >= 3
      end
    end

    test "the height cache follows width and changed content for the same id" do
      entry = info(String.duplicate("x", 80), "cache-entry-#{System.unique_integer([:positive])}")
      narrow = Transcript.height(entry, 20)
      wide = Transcript.height(entry, 80)
      assert narrow > wide

      grown = Map.put(entry, :text, entry.text <> "\nsecond")
      assert Transcript.height(grown, 80) == wide + 1
    end
  end

  describe "from_display/1" do
    test "a store row becomes a transcript entry with its seq as id" do
      row = %{kind: :assistant, text: "hello", seq: 7, agent: "build"}

      assert %{role: :assistant, text: "hello", id: "display-7", agent: "build"} =
               Transcript.from_display(row)
    end

    test "a tool row is labelled after its meta and gets the tool id" do
      entry =
        Transcript.from_display(%{kind: :tool, text: "out", seq: 3, meta: {:tool, "shell"}})

      assert %{role: :tool, id: "tool-display-3", label: "tool · shell"} = entry
    end

    test "a tool row without usable meta still gets a label" do
      assert %{label: "tool"} =
               Transcript.from_display(%{kind: :tool, text: "out", seq: 1, meta: :other})
    end

    test "child entries keep their agent attribution and tool content" do
      assert Transcript.from_display({:user, "q", "build"}) ==
               %{role: :user, text: "q", agent: "build"}

      assert Transcript.from_display({:assistant, "a"}) == %{role: :assistant, text: "a"}

      assert %{role: :tool, id: "t1", label: "tool · grep", text: "x", content: "x"} =
               Transcript.from_display({:tool, "t1", "grep", "x"})
    end

    test "an unknown shape stays visible instead of being dropped" do
      assert %{role: :info, text: ":unexpected"} = Transcript.from_display(:unexpected)
    end
  end

  describe "incremental markdown for the live stream" do
    defp text_of(spans), do: Enum.map_join(spans, "", & &1.text)

    # Every tick renders the entry it is given, so a naive implementation
    # re-parses the whole answer 16 times a second. The cache is only allowed
    # to be faster, never different: these tests compare it against the plain
    # renderer, span text for span text.
    defp same_as_whole?(text, width \\ 40) do
      text_of(Transcript.render_markdown(text, width, :assistant, "__stream-assistant")) ==
        text_of(Breeze.Markdown.render(text, width))
    end

    test "a stream grown paragraph by paragraph renders exactly like a whole render" do
      final =
        Enum.reduce(1..8, "", fn step, acc ->
          text = acc <> "paragraph #{step} with `code` and **bold** words here.\n\n"
          assert same_as_whole?(text), "differs after #{step} paragraph(s)"
          text
        end)

      assert String.contains?(
               text_of(Transcript.render_markdown(final, 40, :assistant, nil)),
               "bold"
             )
    end

    test "a code fence keeps its content literal across ticks" do
      fenced = "intro\n\n```\ncode **not bold**\n\nstill code\n```\n\nafter **bold**\n\n"

      assert same_as_whole?(fenced)
      # The fence's `**` stays literal: the cached prefix must not be re-rendered
      # as prose just because the tail was appended.
      refute text_of(Transcript.render_markdown(fenced, 40, :assistant, "__stream-assistant")) =~
               "code not bold"
    end

    test "an unfinished fence is never frozen into the cache" do
      # Only an open fence in the tail: nothing may be cut, so every tick
      # renders the whole thing and the output still matches.
      assert same_as_whole?("intro\n\n```\nstill typing\n")
      assert same_as_whole?("intro\n\n```\nstill typing\n\n")
    end

    test "a rewritten answer falls back to a whole render" do
      assert same_as_whole?("first answer\n\nsecond paragraph\n\n")
      assert same_as_whole?("a different answer entirely\n\n")
      assert same_as_whole?("short\n\n")
    end

    test "only the streaming ids are cached" do
      text = "one\n\ntwo\n\n"
      whole = text_of(Breeze.Markdown.render(text, 40))

      assert text_of(Transcript.render_markdown(text, 40, :assistant, nil)) == whole
      assert text_of(Transcript.render_markdown(text, 40, :assistant, "fixed-entry")) == whole

      assert text_of(Transcript.render_markdown(text, 40, :assistant, "__stream-assistant")) ==
               whole

      assert text_of(Transcript.render_markdown(text, 40, :reasoning, "__stream-reasoning")) ==
               whole
    end

    test "reasoning is still muted through the cached path" do
      spans =
        Transcript.render_markdown("**thinking** here\n\n", 40, :reasoning, "__stream-reasoning")

      assert Enum.all?(spans, fn span -> span.style[:italic] == true end)
    end
  end

  describe "viewport" do
    test "empty transcript" do
      assert Transcript.viewport([], 5, 0, 80) == {0, []}
    end

    test "follow mode shows the tail" do
      {clamped, selected} = Transcript.viewport(entries(10), 4, 0, 80)
      assert clamped == 0

      # 30 lines total, 4-row pane -> line 26 is the pane top; entry 9
      # spans lines 24..26 (clipped to its last line), entry 10 lines
      # 27..29, then entry 10's padding is the last visible row.
      assert List.last(selected) |> elem(0) == Enum.at(entries(10), 9)
      assert Enum.all?(selected, fn {_entry, _top, h} -> h == 3 end)
    end

    test "offset scrolls up the window through the history" do
      entries = entries(10)
      {clamped, selected} = Transcript.viewport(entries, 4, 5, 80)
      assert clamped == 5
      assert selected != []

      {clamped_top, top_selected} = Transcript.viewport(entries, 4, 999, 80)
      assert clamped_top == 30 - 4
      assert List.first(top_selected) |> elem(0) == hd(entries)
    end

    test "partial entries at the top and bottom are included" do
      big = %{role: :assistant, text: "x\n\nx\n\nx\n\nx\n\nx\n\nx\n\nx\n\nx"}
      entries = [info("a"), big, info("b")]
      big_h = Transcript.height(big, 80)
      info_h = Transcript.height(info("a"), 80)
      total = info_h + big_h + info_h

      {clamped, selected} = Transcript.viewport(entries, 4, 8, 80)
      assert clamped == 8
      pane_top = total - 4 - 8
      assert selected == [{big, info_h - pane_top, big_h}]
    end

    test "short content sits at the pane top, not floating at the bottom" do
      entries = [info("a"), info("b")]
      {clamped, selected} = Transcript.viewport(entries, 9, 0, 80)
      assert clamped == 0
      assert List.first(selected) == {hd(entries), 0, 3}
      assert List.last(selected) == {List.last(entries), 3, 3}
    end

    test "visible lines are clipped line-accurately and capped at the pane height" do
      entries = entries(10)
      {_clamped, selected} = Transcript.viewport(entries, 4, 5, 80)
      lines = Transcript.visible_lines(selected, 4, 80)
      assert length(lines) == 4

      # the first visible line is inside an entry (body or padding), not
      # necessarily a label; labels only appear at entry starts
      assert Enum.any?(lines, fn line -> line.kind in [:label, :body, :padding] end)

      {_clamped, short_selected} = Transcript.viewport([info("a")], 9, 0, 80)
      assert length(Transcript.visible_lines(short_selected, 9, 80)) == 3
    end

    test "the tail is measured lazily" do
      {clamped, selected} = Transcript.viewport(entries(1000), 2, 0, 80)
      assert clamped == 0
      assert length(selected) == 1
    end

    test "viewport_lines agrees with viewport + visible_lines" do
      entries = entries(8)

      for pane <- [1, 3, 4, 9],
          offset <- [0, 1, 5, 19, 99] do
        {clamped, selected} = Transcript.viewport(entries, pane, offset, 40)
        expected = Transcript.visible_lines(selected, pane, 40)
        assert Transcript.viewport_lines(entries, pane, offset, 40) == {clamped, expected}
      end
    end
  end

  describe "differential: the lazy walk == the eager algorithm it replaced" do
    defp eager_viewport(entries, height, offset, width) do
      total = Transcript.total_height(entries, width)
      clamped = min(offset, max(total - height, 0))
      top = max(total - height - offset, 0)

      {selected, _} =
        entries
        |> Enum.map_reduce(0, fn entry, cursor ->
          h = Transcript.height(entry, width)
          {{entry, cursor, h}, cursor + h}
        end)

      selected =
        selected
        |> Enum.filter(fn {_e, c, h} -> c < top + height and c + h > top end)
        |> Enum.map(fn {e, c, h} -> {e, c - top, h} end)

      {clamped, selected}
    end

    defp mixed_entries do
      [
        info("a note"),
        %{role: :user, text: "hey", agent: "build"},
        %{role: :assistant, text: "answer one\n\nwith two paragraphs", agent: "build"},
        %{role: :reasoning, text: "some thinking text that wraps around the pane width"},
        tool("t1", "shell", "line1\nline2\nline3"),
        tool("t2", "read_file", "contents"),
        info("a longer info line that could wrap at a narrow width"),
        %{role: :assistant, text: String.duplicate("x ", 120), agent: "plan"},
        %{role: :user, text: "again"},
        info("tail")
      ]
    end

    test "identical entries, pane-relative positions and clamps across offsets" do
      entries = mixed_entries()

      for width <- [40, 80],
          pane <- [3, 9, 24],
          offset <- [0, 1, 7, 50, 500, 99_999] do
        assert eager_viewport(entries, pane, offset, width) ==
                 Transcript.viewport(entries, pane, offset, width),
               "mismatch at width=#{width} pane=#{pane} offset=#{offset}"
      end
    end

    test "identical for content shorter than the pane" do
      entries = [info("a"), info("b")]

      for pane <- [9, 24],
          offset <- [0, 5, 99_999] do
        assert eager_viewport(entries, pane, offset, 80) ==
                 Transcript.viewport(entries, pane, offset, 80)
      end
    end
  end
end
