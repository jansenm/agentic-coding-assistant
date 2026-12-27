# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.CommandTextTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.CommandText

  describe "lines/2" do
    test "a one-liner stays one line" do
      assert CommandText.lines("git status") == ["git status"]
    end

    test "each shell layer gets its own line, indented one step deeper" do
      # The important part — the command — must end up on its own line, so a
      # narrow pane cannot cut it off at the right edge.
      assert CommandText.lines("cd /w && git fetch --prune") == [
               "cd /w && \\",
               "   git fetch --prune"
             ]
    end

    test "an env call splits its assignments from the command, one step deeper" do
      lines = CommandText.lines("env -i A=B C=D git fetch --prune")

      assert length(lines) == 2
      assert hd(lines) =~ "env -i A=B C=D"
      assert List.last(lines) =~ "git fetch --prune"
      # the command is indented deeper than the assignments
      indented = List.last(lines)
      assert String.starts_with?(indented, "   ")
    end

    test "a long layer is wrapped, and the wrap continues with a backslash" do
      cmd =
        "cd /home/mjansen/work/agent-workspace/main/agentic-coding-assistant && env -i " <>
          "HOME=/home/mjansen PATH=/usr/local/bin:/usr/bin:/bin SHELL=/bin/sh " <>
          "MIX_ENV=test timeout 900 mix test"

      lines = CommandText.lines(cmd)

      assert length(lines) > 3
      assert Enum.at(lines, 0) =~ "cd /home/mjansen"
      assert List.last(lines) =~ "mix test"
      # every line but the last carries a continuation
      refute List.last(lines) =~ "\\"
      assert Enum.all?(Enum.drop(lines, -1), &(&1 =~ ~r/\\$/))
    end

    test "nothing exceeds the requested width unless a single word does" do
      cmd = "cd /w && env -i AAAAAAAAAAAA=BBBBBBBBBBBB CCCCCCCCCCCC=DDDDDDDDDDDD git fetch"

      for line <- CommandText.lines(cmd, 40) do
        assert String.length(line) <= 40 or not String.contains?(line, " ")
      end
    end

    test "quotes are respected: a pipe or semicolon inside them does not split" do
      lines = CommandText.lines(~s{grep -n "a|b" x ; echo done})

      assert length(lines) == 2
      assert hd(lines) =~ ~s{"a|b"}
      assert List.last(lines) =~ "echo done"
    end

    test "an escaped operator is not a separator" do
      assert CommandText.lines("echo a \\; b") == ["echo a \\; b"]
    end

    test "an empty or nil command has no lines" do
      assert CommandText.lines("") == []
      assert CommandText.lines(nil) == []
      assert CommandText.lines("   ") == []
    end

    test "text/2 joins the layout back into one string" do
      assert CommandText.text("cd /w && true") == "cd /w && \\\n   true"
    end
  end
end
