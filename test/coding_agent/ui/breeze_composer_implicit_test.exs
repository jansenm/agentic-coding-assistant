# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.ComposerImplicitTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Breeze.ComposerImplicit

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
