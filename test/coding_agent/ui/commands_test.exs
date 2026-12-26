# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.CommandsTest do
  use ExUnit.Case, async: true

  alias CodingAgent.UI.Commands
  alias CodingAgent.UI.Menu

  test "every command has unique name, usage and a resolvable parse" do
    names = Enum.map(Commands.all(), & &1.name)
    assert names == Enum.uniq(names)

    for c <- Commands.all() do
      assert c.usage |> String.starts_with?("/" <> c.name)
      assert c.summary != ""
      assert is_atom(c.action)
      assert is_binary(c.category) and c.category != ""
    end
  end

  test "categorized/0 lists every command once, alphabetically inside categories" do
    categories = Commands.categorized()

    names =
      categories |> Enum.flat_map(fn {_category, commands} -> commands end) |> Enum.map(& &1.name)

    assert Enum.sort(names) == Enum.sort(Enum.map(Commands.all(), & &1.name))

    for {category, commands} <- categories do
      assert category != ""
      assert Enum.map(commands, & &1.name) == Enum.sort(Enum.map(commands, & &1.name))
    end

    help =
      Commands.help_lines()
      |> CodingAgent.UI.Breeze.Dialog.normalize_lines()
      |> Enum.map_join("\n", &CodingAgent.UI.Breeze.Dialog.line_text/1)

    for {category, _commands} <- categories do
      assert help =~ category
    end

    assert help =~ "/agent [name]"
    assert help =~ "  ctrl-x m"
  end

  test "default ctrl-x shortcuts follow the frequency policy" do
    keys = Map.new(Commands.all(), &{&1.name, &1.key})
    assert keys["new"] == "n"
    assert keys["review"] == nil
    assert keys["undo"] == nil
    assert keys["debug"] == nil
    assert keys["fork"] == nil
    assert keys["move"] == nil
    assert keys["handoff"] == nil
    assert keys["quit"] == nil
  end

  test "resolve/1 finds a command by name, nil otherwise" do
    assert %{action: :switch_model} = Commands.resolve("model")
    assert Commands.resolve("nope") == nil
  end

  test "parse/1 splits a command and its args" do
    assert {:command, %{action: :switch_model}, ["gpt"]} = Commands.parse("/model gpt")
    assert {:command, %{action: :quit}, []} = Commands.parse("  /quit  ")
  end

  test "parse/1 leaves non-commands and unknown names as text" do
    assert :text = Commands.parse("hello")
    assert :text = Commands.parse("/")
    assert :text = Commands.parse("/notacommand")
    assert :text = Commands.parse("and/or just text")
  end

  test "filter/1 matches by prefix and by summary, empty lists all" do
    assert length(Commands.filter("")) == length(Commands.all())
    # by NAME prefix (nothing else is named "undo")
    assert Enum.map(Commands.filter("und"), & &1.name) == ["undo"]
    # by SUMMARY substring — "switch session" is in the summary, not the name
    assert "sessions" in Enum.map(Commands.filter("switch session"), & &1.name)
    # the two combine: `mod` prefix-matches `model` AND matches `catalog`'s
    # summary ("refresh the model catalog"); results are alphabetical
    assert Enum.map(Commands.filter("mod"), & &1.name) == ["catalog", "model"]

    # empty query lists every command alphabetically for the `/` palette
    assert Enum.map(Commands.filter(""), & &1.name) ==
             Enum.sort(Enum.map(Commands.all(), & &1.name))

    # the first token narrows; the rest is treated as the argument
    assert Enum.map(Commands.filter("model qw"), & &1.name) == ["model"]
  end

  test "the menu is a projection of the registry (ADR 034)" do
    menu_actions = menu_actions()
    registry_actions = Commands.menu_commands() |> Enum.map(& &1.action)

    assert menu_actions == registry_actions
    assert :create_workspace in menu_actions

    menu_names = Menu.main_menu().items |> Enum.map(& &1.name)
    assert menu_names == Enum.sort(Enum.map(Commands.all(), & &1.name))

    # fast-path letters are unique across the menu; unkeyed commands are
    # still listed and navigable with arrows/Enter
    keys = Commands.menu_commands() |> Enum.map(& &1.key) |> Enum.reject(&is_nil/1)
    assert keys == Enum.uniq(keys)
  end

  describe "ctrl-x shortcut overrides" do
    test "can assign, change and remove shortcuts" do
      {commands, warnings} =
        Commands.apply_key_overrides(%{
          "new" => "n",
          "about" => "p",
          "sidebar" => "b"
        })

      assert warnings == []

      keys = Map.new(commands, &{&1.name, &1.key})
      assert keys["new"] == "n"
      assert keys["about"] == "p"
      assert keys["sidebar"] == "b"
      assert keys["help"] == "h"

      {commands, warnings} =
        Commands.apply_key_overrides(%{"sidebar" => "", "about" => "p"})

      assert warnings == []
      keys = Map.new(commands, &{&1.name, &1.key})
      assert keys["sidebar"] == nil
      assert keys["about"] == "p"

      menu = Menu.main_menu(%{"about" => "i"})
      assert Enum.find(menu.items, &(&1.name == "about")).key == "i"

      help =
        Commands.help_lines(%{"about" => "i"})
        |> CodingAgent.UI.Breeze.Dialog.normalize_lines()
        |> Enum.map_join("\n", &CodingAgent.UI.Breeze.Dialog.line_text/1)

      assert help =~ "/about"
      assert help =~ "ctrl-x i"
    end

    test "rejects conflicting, duplicate and invalid overrides" do
      {commands, warnings} = Commands.apply_key_overrides(%{"about" => "p"})
      keys = Map.new(commands, &{&1.name, &1.key})
      assert keys["about"] == nil
      assert keys["sidebar"] == "p"
      assert Enum.any?(warnings, &(&1 =~ "conflicts with sidebar"))

      {commands, warnings} = Commands.apply_key_overrides(%{"new" => "z", "undo" => "z"})
      keys = Map.new(commands, &{&1.name, &1.key})
      assert keys["new"] == "z"
      assert keys["undo"] == nil
      assert Enum.any?(warnings, &(&1 =~ "duplicated"))

      {commands, warnings} =
        Commands.apply_key_overrides(%{"stats" => "long", "nope" => "x"})

      keys = Map.new(commands, &{&1.name, &1.key})
      assert keys["stats"] == nil
      assert length(warnings) == 2
    end
  end

  test "every registry command action is owned by the TUI resolver" do
    # the TUI resolves each action through run_command_action/3; this
    # guards against a record whose action nothing handles
    handled = %{
      :help => :special,
      :new_session => :special,
      :switch_agent => :special,
      :export => :special,
      :undo => :special,
      :compact => :special,
      :show_stats => :special,
      :refresh_catalog => :special,
      :switch_session => :menu,
      :show_projects => :special,
      :show_workspaces => :menu,
      :show_workspace => :special,
      :show_about => :special,
      :show_sandbox => :special,
      :create_workspace => :special,
      :show_review => :special,
      :fork_session => :special,
      :move_session => :special,
      :handoff => :special,
      :switch_model => :menu,
      :subagents => :menu,
      :toggle_tool_output => :menu,
      :toggle_sidebar => :menu,
      :toggle_debug => :menu,
      :show_keymaps => :menu,
      :quit => :menu
    }

    for c <- Commands.all() do
      assert Map.has_key?(handled, c.action),
             "command #{inspect(c.name)} has action #{inspect(c.action)} nothing handles"
    end
  end

  defp menu_actions do
    Menu.main_menu().items |> Enum.map(& &1.action)
  end
end
