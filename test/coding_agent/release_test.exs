# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.ReleaseTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Release

  @sample """
  case $1 in
    start)
      start "elixir" --no-halt
      ;;

    start_iex)
      start "iex"
      ;;
  """

  test "patch_script forwards args after start and is idempotent" do
    patched = Release.patch_script(@sample)

    assert patched =~ """
           case $1 in
             start)
               shift
               start "elixir" --no-halt -- "$@"
               ;;
           """

    assert Release.patch_script(patched) == patched
  end

  test "patch_script refuses an unexpected script shape" do
    assert_raise ArgumentError, ~r/unexpected release start script format/, fn ->
      Release.patch_script("#!/bin/sh\necho hi\n")
    end
  end

  test "env.sh template defaults RELEASE_COOKIE from ~/.erlang.cookie" do
    dir =
      Path.join(System.tmp_dir!(), "release-env-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    template = Path.expand("rel/env.sh.eex")

    run = fn env ->
      script = ". \"#{template}\"\nprintf '%s' \"${RELEASE_COOKIE-unset}\""

      {output, 0} =
        System.cmd("sh", ["-c", script], env: [{"HOME", dir} | env], stderr_to_stdout: true)

      output
    end

    assert run.([{"RELEASE_COOKIE", nil}]) == "unset"

    File.write!(Path.join(dir, ".erlang.cookie"), "home_cookie\n")
    assert run.([{"RELEASE_COOKIE", nil}]) == "home_cookie"
    assert run.([{"RELEASE_COOKIE", "explicit_cookie"}]) == "explicit_cookie"
  end
end
