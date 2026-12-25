# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.KeymapTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Keymap

  @defaults Keymap.defaults()

  test "enter inserts a newline by default (ADR 011)" do
    assert Keymap.resolve(@defaults, %{key: :enter, mod: :none}) == :insert_newline
  end

  test "ctrl-enter and shift-enter both send" do
    assert Keymap.resolve(@defaults, %{key: :enter, mod: :ctrl}) == :send_input
    assert Keymap.resolve(@defaults, %{key: :enter, mod: :shift}) == :send_input
  end

  test "send bindings serialize/parse for alternate UI adapters (Breeze)" do
    spec = Keymap.spec(@defaults, :send_input)
    assert spec == "ctrl-enter,shift-enter,alt-enter"
    assert Keymap.parse_patterns(spec) == Map.get(@defaults, :send_input)
  end

  test "alt-enter remains the legacy ESC-CR send alias" do
    assert Keymap.resolve(@defaults, %{key: :enter, mod: :alt}) == :send_input
  end

  test "unknown key resolves to :unbound" do
    assert Keymap.resolve(@defaults, %{key: :f1, mod: :none}) == :unbound
  end

  test "readline bindings per ADR 006" do
    assert Keymap.resolve(@defaults, %{key: :ctrl_a, mod: :none}) == :cursor_home
    assert Keymap.resolve(@defaults, %{key: :ctrl_e, mod: :none}) == :cursor_end
    assert Keymap.resolve(@defaults, %{key: :ctrl_k, mod: :none}) == :kill_to_end
    assert Keymap.resolve(@defaults, %{key: :ctrl_p, mod: :none}) == :history_prev
  end

  test "ctrl-x starts the command menu" do
    assert Keymap.resolve(@defaults, %{key: :ctrl_x, mod: :none}) == :menu
  end

  test "help categories cover every action alphabetically" do
    categories = Keymap.categorized(@defaults)

    names =
      Enum.flat_map(categories, fn {_category, entries} ->
        Enum.map(entries, fn {action, _patterns} -> Atom.to_string(action) end)
      end)

    expected =
      @defaults
      |> Map.keys()
      |> Enum.reject(&(&1 == :__overridden))
      |> Enum.map(&Atom.to_string/1)
      |> Enum.sort()

    assert Enum.sort(names) == expected

    for {category, entries} <- categories do
      assert category != ""

      assert Enum.map(entries, fn {action, _patterns} -> Atom.to_string(action) end) ==
               entries
               |> Enum.map(fn {action, _patterns} -> Atom.to_string(action) end)
               |> Enum.sort()
    end

    help =
      Keymap.help_lines(@defaults)
      |> CodingAgent.UI.Breeze.Dialog.normalize_lines()
      |> Enum.map_join("\n", &CodingAgent.UI.Breeze.Dialog.line_text/1)

    assert help =~ "Editing"
    assert help =~ "History & scrolling"
    assert help =~ "View & control"
    assert help =~ "send_input"
    refute help =~ "__overridden"
  end

  test "merge overrides defaults; missing :mod means none" do
    {km, warnings} =
      Keymap.merge(@defaults, %{
        "insert_newline" => "ctrl-j",
        "send_input" => "enter"
      })

    assert Keymap.resolve(km, %{key: :enter, mod: :none}) == :send_input
    assert Keymap.resolve(km, %{key: :ctrl_j, mod: :none}) == :insert_newline
    assert warnings == []
  end

  test "merge reports unknown actions and ignores them" do
    {km, warnings} = Keymap.merge(@defaults, %{"send-input" => "enter", "banana" => "x"})
    assert Keymap.resolve(km, %{key: :enter, mod: :none}) == :send_input
    assert warnings == ["banana"]
  end

  test "merge parses alt- and ctrl- prefixed specs" do
    {km, _} = Keymap.merge(@defaults, %{"send-input" => "alt-enter,ctrl-m"})
    assert Keymap.resolve(km, %{key: :enter, mod: :alt}) == :send_input
    assert Keymap.resolve(km, %{key: :ctrl_m, mod: :none}) == :send_input
  end

  describe "bounded key vocabulary (review F1)" do
    test "an unknown key name in a spec is inert, not an atom" do
      # `zzz_not_a_key` is outside the bridge vocabulary, so its pattern
      # resolves to :unknown_key and matches nothing. The overridden
      # action is therefore unbound (its default send bindings are replaced).
      {km, _} = Keymap.merge(@defaults, %{"send_input" => "zzz_not_a_key"})

      assert Keymap.resolve(km, %{key: :unknown_key, mod: :none}) == :unbound
      assert Keymap.resolve(km, %{key: :enter, mod: :ctrl}) == :unbound
      # shift is the weak modifier: without its own send binding it falls
      # back to plain enter (newline), never silently to another action.
      assert Keymap.resolve(km, %{key: :enter, mod: :shift}) == :insert_newline
      assert Keymap.resolve(km, %{key: :enter, mod: :alt}) == :unbound
      # unrelated defaults are untouched
      assert Keymap.resolve(km, %{key: :enter, mod: :none}) == :insert_newline
    end

    test "unknown ctrl/alt/shift key names are rejected, known ones survive" do
      {km, _} =
        Keymap.merge(@defaults, %{
          "send_input" => "alt-enter,ctrl-j,shift-enter,ctrl-nope,alt-nope"
        })

      assert Keymap.resolve(km, %{key: :enter, mod: :alt}) == :send_input
      assert Keymap.resolve(km, %{key: :ctrl_j, mod: :none}) == :send_input
      assert Keymap.resolve(km, %{key: :enter, mod: :shift}) == :send_input
      assert Keymap.resolve(km, %{key: :unknown_key, mod: :none}) == :unbound
      assert Keymap.resolve(km, %{key: :unknown_key, mod: :alt}) == :unbound
    end
  end

  describe "modifier fallback lattice (review B)" do
    test "a shifted special with no explicit binding falls back to its plain binding" do
      # Regression: mapping every shifted special to :shift used to
      # unbind these, which had worked as their plain keys.
      assert Keymap.resolve(@defaults, %{key: :page_up, mod: :shift}) == :scroll_up
      assert Keymap.resolve(@defaults, %{key: :page_down, mod: :shift}) == :scroll_down
    end

    test "Shift+Tab switches agents; plain Tab is unbound" do
      assert Keymap.resolve(@defaults, %{key: :back_tab, mod: :none}) == :switch_agent
      assert Keymap.resolve(@defaults, %{key: :tab, mod: :shift}) == :switch_agent
      assert Keymap.resolve(@defaults, %{key: :tab, mod: :none}) == :unbound
    end

    test "an explicit shift binding wins over the fallback (shift+enter sends)" do
      # This is the whole reason the fallback is ordered
      # specific-before-generic: a blanket shift->none would make
      # shift+enter plain enter and never reach its own binding.
      assert Keymap.resolve(@defaults, %{key: :enter, mod: :shift}) == :send_input
      # plain enter is always newline; ctrl/alt send as well
      assert Keymap.resolve(@defaults, %{key: :enter, mod: :none}) == :insert_newline
      assert Keymap.resolve(@defaults, %{key: :enter, mod: :ctrl}) == :send_input
      assert Keymap.resolve(@defaults, %{key: :enter, mod: :alt}) == :send_input
    end

    test "alt/ctrl are deliberate chords and do NOT fall back" do
      # ctrl+enter is a send binding; a plain ctrl chord on an unbound
      # special must not silently run the plain action.
      assert Keymap.resolve(@defaults, %{key: :tab, mod: :ctrl}) == :unbound
      assert Keymap.resolve(@defaults, %{key: :page_up, mod: :ctrl}) == :unbound
    end

    test "a shifted letter still falls back (terminal folds shift into the char)" do
      # not a control candidate by itself, but resolve/2 is pure: given
      # :a+shift it must find the plain :a binding if one exists
      {km, _} = Keymap.merge(@defaults, %{"insert_newline" => "a"})
      assert Keymap.resolve(km, %{key: :a, mod: :shift}) == :insert_newline
    end
  end
end
