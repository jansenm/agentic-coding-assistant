# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.KeymapActionCoverageTest do
  @moduledoc """
  Replacement for the pre-Breeze input-action tripwire (ADR 021/056).

  Every declared default keymap action must be owned by the Breeze composer
  implicit (send/editing/view actions). A new action without an owner fails
  here.
  """
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Breeze.ComposerImplicit
  alias CodingAgent.UI.Keymap

  test "every declared keymap action has exactly one owner" do
    declared =
      Keymap.defaults()
      |> Map.keys()
      |> Enum.reject(&(&1 == :__overridden))

    unowned =
      Enum.reject(declared, fn action ->
        ComposerImplicit.handled_action?(action)
      end)

    assert unowned == [],
           "keymap actions with no owner: #{inspect(unowned)}"

    assert length(declared) == Enum.count(declared, &ComposerImplicit.handled_action?/1)
  end
end
