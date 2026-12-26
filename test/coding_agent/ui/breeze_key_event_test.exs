# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.KeyEventTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Breeze.KeyEvent

  describe "truthy?/1" do
    test "accepts the boolean and the string spelling Breeze can deliver" do
      assert KeyEvent.truthy?(true)
      assert KeyEvent.truthy?("true")
      refute KeyEvent.truthy?(false)
      refute KeyEvent.truthy?("false")
      refute KeyEvent.truthy?(nil)
      refute KeyEvent.truthy?(1)
    end
  end

  describe "modified?/1" do
    test "is set by ctrl, alt and meta in either spelling" do
      assert KeyEvent.modified?(%{"ctrlKey" => true})
      assert KeyEvent.modified?(%{"altKey" => "true"})
      assert KeyEvent.modified?(%{"metaKey" => true})
      refute KeyEvent.modified?(%{"ctrlKey" => false})
      refute KeyEvent.modified?(%{})
    end

    test "ignores shift, which is how capitals are typed" do
      refute KeyEvent.modified?(%{"shiftKey" => true})
    end
  end

  describe "printable_text?/1" do
    test "accepts letters, digits, punctuation and non-ASCII" do
      assert KeyEvent.printable_text?("a")
      assert KeyEvent.printable_text?("/")
      assert KeyEvent.printable_text?("ä")
      assert KeyEvent.printable_text?("→")
    end

    test "rejects control characters and the editing keys" do
      refute KeyEvent.printable_text?("")
      refute KeyEvent.printable_text?("\n")
      refute KeyEvent.printable_text?("\r")
      refute KeyEvent.printable_text?("\t")
      refute KeyEvent.printable_text?("\e")
      refute KeyEvent.printable_text?(<<127>>)
      refute KeyEvent.printable_text?(<<0>>)
    end

    test "rejects invalid UTF-8 and non-binaries" do
      refute KeyEvent.printable_text?(<<0xFF, 0xFE>>)
      refute KeyEvent.printable_text?(nil)
      refute KeyEvent.printable_text?(:enter)
    end
  end

  describe "plain_text?/1" do
    test "is a single unmodified printable character" do
      assert KeyEvent.plain_text?(%{"key" => "a"})
      assert KeyEvent.plain_text?(%{"key" => "ä"})
    end

    test "is false for chords, multi-character keys and missing keys" do
      refute KeyEvent.plain_text?(%{"key" => "a", "ctrlKey" => true})
      refute KeyEvent.plain_text?(%{"key" => "enter"})
      refute KeyEvent.plain_text?(%{"key" => "ab"})
      refute KeyEvent.plain_text?(%{})
      refute KeyEvent.plain_text?(:not_a_map)
    end
  end

  describe "printable_input/1" do
    test "returns the typed character" do
      assert KeyEvent.printable_input(%{"key" => "x"}) == "x"
    end

    test "returns nil for a chord, a control key and a named key" do
      assert KeyEvent.printable_input(%{"key" => "x", "metaKey" => "true"}) == nil
      assert KeyEvent.printable_input(%{"key" => "enter"}) == nil
      assert KeyEvent.printable_input(%{"key" => <<127>>}) == nil
      assert KeyEvent.printable_input(%{}) == nil
    end

    test "returns a batched paste only when it is printable text" do
      batched = %{"key" => "hello", "__batched_printable__" => true}
      assert KeyEvent.printable_input(batched) == "hello"

      batched = %{"key" => "a\nb", "__batched_printable__" => "true"}
      assert KeyEvent.printable_input(batched) == nil
    end

    test "a multi-character key without the batch flag is not text" do
      assert KeyEvent.printable_input(%{"key" => "hello"}) == nil
    end
  end
end
