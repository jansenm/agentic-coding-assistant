# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.CLITuiTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias CodingAgent.CLI

  test "--help prints usage and exits without starting the TUI" do
    parent = self()

    halt = fn code ->
      send(parent, {:halt, code})
      :ok
    end

    for args <- [["--help"], ["-h"], ["help"], ["--no-halt", "--", "--help"]] do
      output = capture_io(fn -> assert :ok = CLI.run(args, halt: halt) end)
      assert output =~ "Usage:"
      assert output =~ "--resume"
      assert output =~ "service"
      assert_receive {:halt, 0}
    end
  end

  test "service --help prints usage and does not start the service" do
    parent = self()

    halt = fn code ->
      send(parent, {:halt, code})
      :ok
    end

    runner = fn _opts, _halt -> flunk("service runner must not start for --help") end

    output =
      capture_io(fn ->
        assert :ok = CLI.run(["service", "--help"], halt: halt, service_runner: runner)
      end)

    assert output =~ "Usage:"
    assert_receive {:halt, 0}
  end

  test "unknown options report usage and exit non-zero instead of starting the TUI" do
    parent = self()

    halt = fn code ->
      send(parent, {:halt, code})
      :ok
    end

    error =
      capture_io(:stderr, fn ->
        assert :ok = CLI.run(["--no-such-option"], halt: halt)
      end)

    assert error =~ "unknown or invalid option"
    assert error =~ "--no-such-option"
    assert error =~ "Usage:"
    assert_receive {:halt, 2}
  end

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
