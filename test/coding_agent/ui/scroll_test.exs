# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.ScrollTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Scroll

  describe "page_step/2" do
    test "the default leaves context: 70% of the pane, never the whole pane" do
      # a 30-row pane moves 21 rows, leaving 9 rows of overlap
      assert Scroll.page_step(30) == 21
      assert Scroll.page_step(10) == 7
    end

    test "a fixed line count wins over the percentage" do
      assert Scroll.page_step(40, page_lines: 10) == 10
    end

    test "the step never covers the whole pane and never drops below one line" do
      assert Scroll.page_step(3, page_percent: 100) == 2
      assert Scroll.page_step(1) == 1
      assert Scroll.page_step(2, page_percent: 1) == 1
    end

    test "a configured value is validated, not trusted" do
      assert Scroll.page_step(30, page_percent: 0) == 21
      assert Scroll.page_step(30, page_percent: 500) == 21
      assert Scroll.page_step(30, page_lines: -5) == 21
      assert Scroll.page_step(30, page_percent: "40") == 12
      assert Scroll.page_step(30, page_lines: "4") == 4
    end

    test "a string page_lines is parsed from a ui.toml value" do
      assert %{page_percent: 70, page_lines: 10} = Scroll.from_map(%{"page_lines" => 10})
      assert %{page_lines: 12} = Scroll.from_map(%{"page_lines" => "12"})
      assert %{page_lines: 0} = Scroll.from_map(%{"page_lines" => "nope"})
    end
  end

  describe "from_map/1" do
    test "an empty or foreign section degrades to the default" do
      assert Scroll.from_map(nil) == Scroll.default()
      assert Scroll.from_map(%{}) == Scroll.default()
      assert Scroll.from_map("nonsense") == Scroll.default()
    end

    test "reads percent and lines" do
      assert Scroll.from_map(%{"page_percent" => 50, "page_lines" => 8}) ==
               %{page_percent: 50, page_lines: 8}
    end
  end
end
