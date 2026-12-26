# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.TestSandbox.Stub do
  @moduledoc """
  Test sandbox double: confines and is available. `wrap/2` returns a fixed
  argv so the gate's auto-run path can be exercised without a real bwrap.
  Lives in test/support (a compiled module) on purpose: the sandbox
  resolver loads modules to inspect them, and an in-memory nested stub is
  not discoverable that way.

  ADR 030 makes this the suite's default (`config/test.exs`): every test
  session needs a *confining* sandbox, and this double claims to confine
  without the host dependency. It does NOT actually confine — tests that
  assert real confinement semantics live in the bwrap integration tests
  (self-skipping).
  """

  @behaviour CodingAgent.Core.Sandbox

  @impl true
  def id, do: :test_stub

  @impl true
  def available?, do: true

  @impl true
  def check, do: :ok

  @impl true
  def wrap({:shell, command}, profile), do: {:ok, "/bin/sh", ["-c", command]} |> confined(profile)

  # Port.open needs an absolute path, resolved from PATH exactly as a
  # shell would; a bare "git" must not reach the port.
  def wrap({:exec, file, args}, profile) do
    case System.find_executable(file) do
      nil -> {:error, {:executable_not_found, file}}
      exe -> {:ok, exe, args} |> confined(profile)
    end
  end

  # `{:stdin, count, spec}`: the unconfined shell pipeline (ADR 030), so
  # file-tool behaviour is the same under the seam.
  def wrap({:stdin, count, spec}, profile) when is_integer(count) and count >= 0 do
    CodingAgent.Core.Sandbox.stdin_command(count, spec) |> confined(profile)
  end

  # This double does NOT confine, so the environment is the one thing it
  # still has to get right: the child must see the CONSTRUCTED environment
  # and nothing else, exactly as `bwrap --clearenv` gives it. `env -i` is
  # the same shape below the port boundary.
  defp confined({:ok, executable, argv}, profile) do
    env =
      case Map.get(profile, :child_env) do
        list when is_list(list) -> list
        _ -> CodingAgent.Core.Sandbox.Env.compose(profile)
      end

    {:ok, "/usr/bin/env",
     ["-i" | Enum.flat_map(env, fn {k, v} -> [k <> "=" <> v] end)] ++
       [executable | argv]}
  end

  defp confined({:error, _} = error, _profile), do: error
end
