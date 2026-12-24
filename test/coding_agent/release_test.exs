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
end
