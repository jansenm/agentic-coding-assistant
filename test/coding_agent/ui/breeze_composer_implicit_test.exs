# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.ComposerImplicitTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Breeze.ComposerImplicit
  alias CodingAgent.UI.Keymap

  defp state_with_spec(spec) do
    attrs = %{
      :"composer-send" => spec,
      :"textarea-value" => "",
      :"textarea-submit-on-enter" => true,
      :"br-submit" => true
    }

    {:ok, state, _opts} = ComposerImplicit.init([], attrs, %{})
    state
  end

  defp state_with_keymap(keymap, value \\ "", cursor \\ nil) do
    attrs = %{
      :"composer-send" => Keymap.spec(keymap, :send_input),
      :"composer-keymap" => keymap,
      :"textarea-value" => value,
      :"textarea-cursor" => cursor,
      :"textarea-submit-on-enter" => true,
      :"br-submit" => true
    }

    {:ok, state, _opts} = ComposerImplicit.init([], attrs, %{})
    state
  end

  test "a configured non-Enter send key (ctrl-j) submits" do
    state = state_with_spec("ctrl-j")
    event = %{"key" => "j", "ctrlKey" => true}

    assert {{:submit, %{value: ""}}, _state} = ComposerImplicit.handle_event(:input, event, state)
  end

  test "plain Enter still inserts a newline under a custom send spec" do
    state = state_with_spec("ctrl-j")

    assert {{:change, %{value: "\n"}}, next} =
             ComposerImplicit.handle_event(:input, %{"key" => "Enter"}, state)

    assert next.value == "\n"
  end

  test "non-editing keymap actions route to the view" do
    state = state_with_keymap(Keymap.defaults())

    for {event, action} <- [
          {%{"key" => "ShiftTab"}, :switch_agent},
          {%{"key" => "Tab", "shiftKey" => true}, :switch_agent},
          {%{"key" => "Escape"}, :interrupt},
          {%{"key" => "c", "ctrlKey" => true}, :abort},
          {%{"key" => "\x03"}, :abort},
          {%{"key" => "t", "ctrlKey" => true}, :toggle_tool_output},
          {%{"key" => "\x14"}, :toggle_tool_output},
          {%{"key" => "x", "ctrlKey" => true}, :menu},
          {%{"key" => "\x18"}, :menu},
          {%{"key" => "\x10"}, :history_prev},
          {%{"key" => "\x0e"}, :history_next}
        ] do
      assert {{:change, {:key_action, ^action}}, _state} =
               ComposerImplicit.handle_event(:input, event, state)
    end
  end

  test "plain Tab no longer switches agents" do
    state = state_with_keymap(Keymap.defaults(), "abc")

    assert {:noreply, same, consumed: true} =
             ComposerImplicit.handle_event(:input, %{"key" => "\t"}, state)

    assert same.value == "abc"
  end

  test "custom action bindings are honored" do
    {keymap, []} = Keymap.merge(Keymap.defaults(), %{"toggle_tool_output" => "ctrl-y"})
    state = state_with_keymap(keymap)

    assert {{:change, {:key_action, :toggle_tool_output}}, _state} =
             ComposerImplicit.handle_event(:input, %{"key" => "y", "ctrlKey" => true}, state)
  end

  test "editing actions execute through the keymap" do
    state = state_with_keymap(Keymap.defaults(), "abc")

    assert {{:change, %{value: "ab", cursor: 2}}, _} =
             ComposerImplicit.handle_event(:input, %{"key" => "Backspace"}, state)

    assert {{:change, %{value: "abc\n", cursor: 4}}, _} =
             ComposerImplicit.handle_event(:input, %{"key" => "Enter"}, state)

    assert {:noreply, left} =
             ComposerImplicit.handle_event(:input, %{"key" => "ArrowLeft"}, state)

    assert left.cursor == 2

    assert {:noreply, home} =
             ComposerImplicit.handle_event(:input, %{"key" => "Home"}, state)

    assert home.cursor == 0

    state = state_with_keymap(Keymap.defaults(), "abc", 1)

    assert {{:change, %{value: "ac", cursor: 1}}, _} =
             ComposerImplicit.handle_event(:input, %{"key" => "Delete"}, state)

    state = state_with_keymap(Keymap.defaults(), "abc\ndef", 1)

    assert {{:change, %{value: "a\ndef", cursor: 1}}, _} =
             ComposerImplicit.handle_event(:input, %{"key" => "k", "ctrlKey" => true}, state)

    state = state_with_keymap(Keymap.defaults(), "abc\ndef", 5)

    assert {{:change, %{value: "abc\n", cursor: 4}}, _} =
             ComposerImplicit.handle_event(:input, %{"key" => "u", "ctrlKey" => true}, state)

    state = state_with_keymap(Keymap.defaults(), "hello world")

    assert {{:change, %{value: "hello", cursor: 5}}, _} =
             ComposerImplicit.handle_event(:input, %{"key" => "w", "ctrlKey" => true}, state)
  end

  test "editing and send overrides replace the Breeze defaults" do
    {keymap, []} =
      Keymap.merge(Keymap.defaults(), %{
        "insert_newline" => "ctrl-j",
        "cursor_left" => "ctrl-g",
        "kill_word" => "ctrl-y"
      })

    state = state_with_keymap(keymap, "abc")

    # ArrowLeft was removed from cursor_left: it is consumed as unbound and
    # cannot fall through to Breeze's hardcoded textarea binding.
    assert {:noreply, same, consumed: true} =
             ComposerImplicit.handle_event(:input, %{"key" => "ArrowLeft"}, state)

    assert same.cursor == 3

    # ctrl-g is now cursor_left.
    assert {:noreply, moved} =
             ComposerImplicit.handle_event(:input, %{"key" => "g", "ctrlKey" => true}, state)

    assert moved.cursor == 2

    # Enter no longer inserts a newline; ctrl-j does.
    assert {:noreply, unmoved, consumed: true} =
             ComposerImplicit.handle_event(:input, %{"key" => "Enter"}, state)

    assert unmoved.value == "abc"

    assert {{:change, %{value: "abc\n"}}, _} =
             ComposerImplicit.handle_event(:input, %{"key" => "j", "ctrlKey" => true}, state)

    # ctrl-w is unbound after the override and swallowed; ctrl-y kills a word.
    assert {:noreply, same_word, consumed: true} =
             ComposerImplicit.handle_event(:input, %{"key" => "w", "ctrlKey" => true}, state)

    assert same_word.value == "abc"

    state = state_with_keymap(keymap, "hello world")

    assert {{:change, %{value: "hello", cursor: 5}}, _} =
             ComposerImplicit.handle_event(:input, %{"key" => "y", "ctrlKey" => true}, state)
  end

  test "default bindings still match ctrl/shift/alt enter and legacy ESC-CR" do
    state = state_with_spec("ctrl-enter,shift-enter,alt-enter")

    for event <- [
          %{"key" => "Enter", "ctrlKey" => true},
          %{"key" => "Enter", "shiftKey" => true},
          %{"key" => "Enter", "altKey" => true},
          %{"key" => "\e\r"}
        ] do
      assert {{:submit, _}, _} = ComposerImplicit.handle_event(:input, event, state)
    end
  end
end
