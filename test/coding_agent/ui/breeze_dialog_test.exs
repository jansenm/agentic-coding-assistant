# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.BreezeDialogTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Breeze.Dialog

  test "plain strings stay compatible as muted lines" do
    line = Dialog.normalize_line("hello")
    assert line.spans == [%{text: "hello", class: "text-muted"}]
    assert Dialog.line_text(line) == "hello"
  end

  test "styled lines fit to width without overflowing spans" do
    line =
      Dialog.line([
        Dialog.span("Sessions", "bold text-primary"),
        Dialog.span(" · ", nil),
        Dialog.span("12 session(s)", "text-muted")
      ])

    assert Dialog.fit_line(line, 80) == line
    fitted = Dialog.fit_line(line, 12)
    assert Dialog.line_width(fitted) <= 12
    assert Dialog.line_text(fitted) |> String.ends_with?("…")
  end

  test "keyhints mirror the main bar and wrap on item boundaries" do
    keybindings = [
      %{key: "Enter", label: "resume"},
      %{key: "d", label: "delete"},
      %{key: "Esc", label: "close"}
    ]

    [single] = Dialog.keybinding_lines(keybindings, 80)
    assert Dialog.line_text(single) == "Enter resume · d delete · Esc close"
    assert Enum.at(single.spans, 0) == %{text: "Enter", class: "text-accent bold"}
    assert Enum.any?(single.spans, &(&1 == %{text: " · ", class: "text-muted"}))

    rows = Dialog.keybinding_lines(keybindings, 20)
    assert length(rows) == 2
    assert Enum.map(rows, &Dialog.line_text/1) == ["Enter resume", "d delete · Esc close"]

    footer = Dialog.footer_lines(keybindings, 80)
    assert length(footer) == 2
    assert hd(footer).spans == []
    assert Dialog.line_text(List.last(footer)) == "Enter resume · d delete · Esc close"
  end

  test "empty keybindings produce no footer" do
    assert Dialog.footer_lines([], 80) == []
  end

  describe "wrap_line/3" do
    test "leaves a line that already fits alone" do
      line = Dialog.line([Dialog.span("short", "text")])

      assert Dialog.wrap_line(line, 20) == [line]
    end

    test "splits a long line on spaces instead of cutting it" do
      line = Dialog.line([Dialog.span("alpha beta gamma delta", "text")])
      rows = Dialog.wrap_line(line, 12)

      assert length(rows) > 1
      assert Enum.all?(rows, &(Dialog.line_width(&1) <= 12))
      assert Enum.map(rows, &Dialog.line_text/1) |> Enum.join(" ") =~ "alpha"
      assert Enum.map(rows, &Dialog.line_text/1) |> Enum.join(" ") =~ "delta"
    end

    test "keeps the class of the span it wrapped" do
      line = Dialog.line([Dialog.span(String.duplicate("x", 30), "text-accent")])
      rows = Dialog.wrap_line(line, 10)

      assert Enum.all?(rows, fn row -> Enum.all?(row.spans, &(&1.class == "text-accent")) end)
    end

    test "indents the continuation rows by :indent, and only those" do
      line = Dialog.line([Dialog.span("alpha beta gamma", "text")])
      [first, second | _] = Dialog.wrap_line(line, 10, indent: 3)

      assert Dialog.line_text(first) == "alpha beta"
      assert String.starts_with?(Dialog.line_text(second), "   ")
    end

    test "splits inside one span, so a single long class run still wraps" do
      words = Enum.join(List.duplicate("word", 8), " ")
      rows = Dialog.wrap_line(Dialog.line([Dialog.span(words, "text")]), 14)

      assert length(rows) > 1
      assert Enum.all?(rows, &(Dialog.line_width(&1) <= 14))
    end

    test "a word wider than the dialog survives to be truncated by fit_line" do
      line = Dialog.line([Dialog.span(String.duplicate("a", 40), "text")])
      [row] = Dialog.wrap_line(line, 10)

      assert Dialog.line_width(row) == 40
      assert Dialog.line_width(Dialog.fit_line(row, 10)) <= 10
    end

    test "wrap_lines/3 flattens every line" do
      lines = [
        Dialog.line([Dialog.span("one two three four", "text")]),
        Dialog.line([Dialog.span("five", "text")])
      ]

      rows = Dialog.wrap_lines(lines, 9)

      assert length(rows) > length(lines)
      assert String.ends_with?(Dialog.line_text(List.last(rows)), "five")
    end
  end

  describe "markdown_lines/2" do
    test "renders bold instead of showing the asterisks" do
      [line] = Dialog.markdown_lines("Which **implementation**?", 40)

      assert Dialog.line_text(line) == "Which implementation?"
      assert Enum.any?(line.spans, &(&1.text == "implementation" and &1.class == "bold"))
    end

    test "renders a list item as a bullet and its inline code distinctly" do
      lines = Dialog.markdown_lines("- Alpha uses `GenServer`", 40)
      text = Enum.map_join(lines, "\n", &Dialog.line_text/1)

      assert text =~ "• Alpha uses GenServer"

      assert Enum.any?(lines, fn line ->
               Enum.any?(line.spans, &(&1.text =~ "GenServer" and &1.class == "text-accent"))
             end)
    end

    test "a paragraph break becomes two lines, not one run-on line" do
      lines = Dialog.markdown_lines("first\n\nsecond", 40)

      assert length(lines) >= 2
      assert Enum.map_join(lines, "|", &Dialog.line_text/1) =~ "first|"
    end

    test "the agent's text is wrapped to the width it is given" do
      long = String.duplicate("word ", 30)
      lines = Dialog.markdown_lines(long, 20)

      assert length(lines) > 1
      assert Enum.all?(lines, &(Dialog.line_width(&1) <= 20))
    end
  end
end
