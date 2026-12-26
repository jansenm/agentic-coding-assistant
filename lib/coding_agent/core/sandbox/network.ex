# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Sandbox.Network do
  @moduledoc """
  How much network a confined child starts with.

  The default is `:off`: the child gets its own network namespace with only
  `lo` and no DNS, so nothing can be fetched from the internet and nothing
  on the host is reachable. A call states `network: true` when it needs
  more, and the human answers that one call.

  A project that needs the network EVERY time — a Maven build whose
  integration tests reach external services, a Playwright run against a
  deployed instance — should not cost a keystroke per call. It sets:

      [sandbox]
      network = "full"

  and every child starts in the HOST's network namespace instead. That is
  the same namespace, so "localhost only" is not expressible: a child that
  can reach `127.0.0.1` can reach `example.com`. `:full` is therefore an
  honest, all-or-nothing grant, not a filter.

  ## Non-elevation

  Like `rw` in `Mounts`, this is taken from the SHIPPED and GLOBAL config
  layers only, never from a project's `.coding-agent/config.toml`: a
  checked-out repository must not be able to give itself the network. A
  repo that needs it says so in its own config, and the human confirms —
  that flow lives in `CodingAgent.Core.Sandbox.Network.Trust`.
  """

  @type policy :: :off | :full

  @doc """
  Resolves the policy from the config layers (weakest first, as returned by
  `UserConfig.layers/2`).

  Only the shipped and global layers are read; everything after them is a
  project layer and may not widen this (ADR 015 non-elevation).

  An unknown value is an error, never a silent `:off`: a typo that quietly
  changes nothing is the bug this accessor exists to kill.
  """
  @spec from_layers([map()]) :: policy()
  def from_layers(layers) when is_list(layers) do
    shipped = section(Enum.at(layers, 0, %{}))
    global = section(Enum.at(layers, 1, %{}))

    # The user's own file wins over the shipped default when it states one.
    case value(global) || value(shipped) do
      nil -> :off
      policy -> policy
    end
  end

  @doc "The policy when no configuration names one: no network."
  @spec default() :: policy()
  def default, do: :off

  @doc """
  A profile value read back as a policy: `:off` for anything that is not
  `:full`.

  Profiles are data that crosses a persistence boundary (a resumed session
  heals its sandbox profile from a map), so an unreadable value here must
  degrade to the SAFE side, not raise: `:off` is the restrictive answer.
  """
  @spec normalize(term()) :: policy()
  def normalize(:full), do: :full
  def normalize("full"), do: :full
  def normalize(_), do: :off

  @doc "Whether `policy` gives the child the host's network namespace."
  @spec full?(policy() | nil) :: boolean()
  def full?(:full), do: true
  def full?(_), do: false

  @doc "The spelling a human sees — `off` or `full`."
  @spec label(policy() | nil) :: String.t()
  def label(:full), do: "full"
  def label(_), do: "off"

  # Accepts the strings the config file carries and the atoms callers use.
  defp value(layer) do
    case Map.get(layer, "network") do
      nil -> nil
      :off -> :off
      :full -> :full
      "off" -> :off
      "full" -> :full
      other -> raise ArgumentError, invalid(other)
    end
  end

  defp section(layer) do
    case Map.get(layer, "sandbox", %{}) do
      %{} = section -> section
      _ -> %{}
    end
  end

  defp invalid(value) do
    "invalid [sandbox] network: #{inspect(value)} (must be \"off\" or \"full\")"
  end
end
