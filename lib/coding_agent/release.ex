# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Release do
  @moduledoc """
  Build-time release adjustments (ADR 056).

  Mix's generated `bin/coding_agent start` fixes its Elixir invocation to
  `--no-halt` and drops positional arguments after `start`. The CLI reads
  its flags and initial prompt through `:init.get_plain_arguments/0`, so the
  release script is patched after assembly to forward the original arguments
  after `--` as plain arguments:

      bin/coding_agent start --resume <id> --store <path> --agent plan "prompt"

  The arguments are passed after `--` so Elixir's launcher does not treat
  them as a script filename; `CodingAgent.CLI` strips the launcher's plain-args
  prefix (`--no-halt`, `--`) before parsing its own options. The patch is an
  idempotent post-assemble release step.
  """

  @start_block "case $1 in\n  start)\n    start \"elixir\" --no-halt\n    ;;\n"

  @patched_start_block "case $1 in\n  start)\n    shift\n    start \"elixir\" --no-halt -- \"$@\"\n    ;;\n"

  @doc "Release step: patch the generated start script and return the release."
  @spec patch_release_start(map()) :: map()
  def patch_release_start(%{path: path} = release) when is_binary(path) do
    script = Path.join([path, "bin", "coding_agent"])
    contents = File.read!(script)

    File.write!(script, patch_script(contents))
    File.chmod!(script, 0o755)
    release
  end

  @doc "Pure, idempotent patch of the release start script contents."
  @spec patch_script(String.t()) :: String.t()
  def patch_script(contents) when is_binary(contents) do
    cond do
      String.contains?(contents, @patched_start_block) ->
        contents

      String.contains?(contents, @start_block) ->
        String.replace(contents, @start_block, @patched_start_block, global: false)

      true ->
        raise ArgumentError, "unexpected release start script format"
    end
  end
end
