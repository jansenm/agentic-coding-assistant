# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.CLIServiceTest do
  @moduledoc "Phase 02 step 3: CLI mode selection and service entry point wiring."
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias CodingAgent.CLI

  setup do
    original = System.get_env("CODING_AGENT_MODE")

    on_exit(fn ->
      if original,
        do: System.put_env("CODING_AGENT_MODE", original),
        else: System.delete_env("CODING_AGENT_MODE")
    end)

    :ok
  end

  test "mode detects the service subcommand and CODING_AGENT_MODE" do
    assert CLI.mode(["service", "--store", "x"], nil) == {:service, ["--store", "x"]}
    assert CLI.mode(["--store", "x"], "service") == {:service, ["--store", "x"]}
    assert CLI.mode(["--store", "x"], "SERVICE") == {:service, ["--store", "x"]}
    assert CLI.mode(["prompt"], nil) == {:tui, ["prompt"]}
    assert CLI.mode(["--resume", "abc"], "tui") == {:tui, ["--resume", "abc"]}
  end

  test "coding_agent service routes to the service runner without TUI setup" do
    System.delete_env("CODING_AGENT_MODE")
    parent = self()
    path = Path.join(System.tmp_dir!(), "cli-service-#{System.unique_integer([:positive])}.node")

    runner = fn service_opts, halt ->
      send(parent, {:service_runner, service_opts, is_function(halt, 1)})
      :ok
    end

    halt = fn code -> send(parent, {:halt, code}) end

    output =
      capture_io(fn ->
        assert :ok =
                 CLI.run(["service", "--runtime-file", path],
                   halt: halt,
                   service_runner: runner
                 )
      end)

    assert output == ""
    assert_receive {:service_runner, opts, true}
    assert opts[:runtime_path] == path
    refute_received {:halt, _}
  end

  test "CODING_AGENT_MODE=service selects service mode with plain options" do
    System.put_env("CODING_AGENT_MODE", "service")
    parent = self()

    path =
      Path.join(System.tmp_dir!(), "cli-service-env-#{System.unique_integer([:positive])}.node")

    runner = fn service_opts, _halt ->
      send(parent, {:service_runner, service_opts})
      :ok
    end

    halt = fn code -> send(parent, {:halt, code}) end

    assert :ok =
             CLI.run(["--runtime-file", path], halt: halt, service_runner: runner)

    assert_receive {:service_runner, opts}
    assert opts[:runtime_path] == path
    refute_received {:halt, _}
  end
end
