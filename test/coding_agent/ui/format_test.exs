# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.FormatTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Format

  describe "bytes/1" do
    test "keeps sub-kilobyte counts in bytes" do
      assert Format.bytes(0) == "0 B"
      assert Format.bytes(512) == "512 B"
      assert Format.bytes(1023) == "1023 B"
    end

    test "rounds at the unit boundary instead of truncating" do
      assert Format.bytes(1024) == "1 KB"
      assert Format.bytes(1536) == "2 KB"
      assert Format.bytes(1024 * 1024 - 1) == "1024 KB"
    end

    test "switches to megabytes with one decimal" do
      assert Format.bytes(1024 * 1024) == "1.0 MB"
      assert Format.bytes(1024 * 1024 * 3 / 2) == "1.5 MB"
    end
  end

  describe "age/2" do
    defp ago(seconds), do: DateTime.add(~U[2026-12-26 12:00:00Z], -seconds, :second)

    test "reads as now within the first minute" do
      assert Format.age(~U[2026-12-26 12:00:00Z], ~U[2026-12-26 12:00:00Z]) == "now"
      assert Format.age(ago(59), ~U[2026-12-26 12:00:00Z]) == "now"
    end

    test "counts minutes, hours and days" do
      assert Format.age(ago(60), ~U[2026-12-26 12:00:00Z]) == "1m ago"
      assert Format.age(ago(59 * 60), ~U[2026-12-26 12:00:00Z]) == "59m ago"
      assert Format.age(ago(60 * 60), ~U[2026-12-26 12:00:00Z]) == "1h ago"
      assert Format.age(ago(24 * 60 * 60), ~U[2026-12-26 12:00:00Z]) == "1d ago"
    end

    test "a missing timestamp has no age" do
      assert Format.age(nil) == "-"
    end

    test "the boundary between minutes and hours is exact" do
      now = ~U[2026-12-26 12:00:00Z]
      assert Format.age(ago(59 * 60 + 59), now) == "59m ago"
      assert Format.age(ago(60 * 60), now) == "1h ago"
    end
  end
end
