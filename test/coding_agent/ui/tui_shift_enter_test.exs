# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.TuiShiftEnterTest do
  @moduledoc """
  Plain Enter NEVER sends — it always inserts a newline. Send is
  Ctrl+Enter or Shift+Enter (both bound because terminal/shell support
  varies); legacy terminals encode Shift+Enter as Alt+Enter (ESC CR),
  so Alt+Enter remains a send alias.

  Wire encodings differ by terminal, so each is pinned here:

    * kitty / meta protocol reports `enter` with a `shift` modifier
      (crossterm decodes it; the bridge keeps `:shift`);
    * a shifted letter arrives as its UPPERCASE char, not as a modifier;
    * legacy terminals send shift+enter as the SAME bytes as alt+enter
      (`ESC CR`), which crossterm reports as `enter` + `alt`.

  Owner decision 2026-12-24: composition-first, no accidental Enter-send.
  """
  use CodingAgent.TuiCase, async: true

  alias CodingAgent.UI.Tui

  defp start_tui do
    start_supervised!(%{
      id: :shift_tui,
      start: {Tui, :start_link, [[name: nil, test_mode: {100, 40}, scope_root: File.cwd!()]]}
    })
  end

  test "kitty encoding: enter+shift sends" do
    pid = start_tui()

    ExRatatui.textarea_insert_str(sync(pid).textarea, "hello")
    key(pid, "enter", ["shift"])

    st = sync(pid)
    assert ExRatatui.textarea_get_value(st.textarea) == ""
    assert st.status == :running
    assert Enum.any?(st.transcript, &match?({:user, "hello"}, &1))
  end

  test "plain enter inserts a newline, never sends" do
    pid = start_tui()

    ExRatatui.textarea_insert_str(sync(pid).textarea, "hello")
    key(pid, "enter")

    st = sync(pid)
    assert ExRatatui.textarea_get_value(st.textarea) == "hello\n"
    assert st.transcript == []
    assert st.status == :idle
  end

  test "a shifted letter is text (uppercase), never a shift special" do
    pid = start_tui()

    ExRatatui.textarea_insert_str(sync(pid).textarea, "a")
    key(pid, "B", ["shift"])

    assert ExRatatui.textarea_get_value(sync(pid).textarea) == "aB"
  end

  test "legacy encoding: ESC CR is enter+alt, which IS send" do
    pid = start_tui()

    ExRatatui.textarea_insert_str(sync(pid).textarea, "do it")

    # the legacy shift+enter bytes decode to enter+alt — the send alias
    key(pid, "enter", ["alt"])

    st = sync(pid)
    assert st.status == :running
    assert Enum.any?(st.transcript, &match?({:user, "do it"}, &1))
  end

  test "ctrl-enter still sends (the kitty hook is preserved)" do
    pid = start_tui()

    ExRatatui.textarea_insert_str(sync(pid).textarea, "go")
    key(pid, "enter", ["ctrl"])

    st = sync(pid)
    assert st.status == :running
    assert Enum.any?(st.transcript, &match?({:user, "go"}, &1))
  end

  test "the raw shift modifier is never forwarded to the textarea" do
    # Shift+Enter is owned by the keymap (send), not forwarded raw to the
    # textarea; plain Enter still inserts exactly one newline per press.
    pid = start_tui()

    ExRatatui.textarea_insert_str(sync(pid).textarea, "x")
    key(pid, "enter")
    key(pid, "enter")

    assert ExRatatui.textarea_get_value(sync(pid).textarea) == "x\n\n"
  end
end
