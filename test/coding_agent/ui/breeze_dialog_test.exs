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
end
