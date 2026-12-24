# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.CLITuiTest do
  use ExUnit.Case, async: true

  alias CodingAgent.CLI

  test "default TUI options use the fixed fullscreen panel and hide the terminal cursor" do
    quit = fn _event, term -> {:stop, term} end
    opts = CLI.breeze_server_options([workspace: :workspace], quit)

    assert opts[:screen] == :fullscreen
    refute Keyword.has_key?(opts, :inline_height)
    assert opts[:hide_cursor] == true
    assert opts[:mouse] == false
    assert opts[:start_opts][:workspace] == :workspace
    assert opts[:start_opts][:mode] == :panel
    assert opts[:global_keybindings] == [{"F10", "Quit", quit}]
  end

  test "inline mode opts into inline scrollback while still hiding the terminal cursor" do
    quit = fn _event, term -> {:stop, term} end
    opts = CLI.breeze_server_options([mode: :inline], quit)

    assert opts[:screen] == :inline
    assert opts[:inline_height] == :auto
    assert opts[:hide_cursor] == true
    assert opts[:start_opts][:mode] == :inline
  end
end
