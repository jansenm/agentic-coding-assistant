# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.KeymapActionCoverageTest do
  @moduledoc """
  Replacement for the pre-Breeze input-action tripwire (ADR 021/056).

  Every declared default keymap action must be owned either by the Breeze
  composer implicit (send/editing/view actions) or explicitly documented as
  terminal-owned scrollback action. A new action without an owner fails here.
  """
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Breeze.ComposerImplicit
  alias CodingAgent.UI.Keymap

  @terminal_scroll_actions [:scroll_up, :scroll_down]

  test "every declared keymap action has exactly one owner" do
    declared =
      Keymap.defaults()
      |> Map.keys()
      |> Enum.reject(&(&1 == :__overridden))

    unowned =
      Enum.reject(declared, fn action ->
        ComposerImplicit.handled_action?(action) or action in @terminal_scroll_actions
      end)

    assert unowned == [],
           "keymap actions with no owner: #{inspect(unowned)}"

    # The composer implicit does not claim the terminal-owned scroll actions,
    # and both categories are disjoint.
    for action <- @terminal_scroll_actions do
      refute ComposerImplicit.handled_action?(action)
    end

    assert length(declared) ==
             Enum.count(declared, &ComposerImplicit.handled_action?/1) +
               length(@terminal_scroll_actions)
  end
end
