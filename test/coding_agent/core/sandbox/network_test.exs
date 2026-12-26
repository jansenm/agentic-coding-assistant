# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Sandbox.NetworkTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Core.Sandbox.Network

  defp layer(value), do: %{"sandbox" => %{"network" => value}}

  describe "from_layers/1" do
    test "no configuration means no network" do
      assert Network.from_layers([]) == :off
      assert Network.from_layers([%{}, %{}, %{}]) == :off
      assert Network.default() == :off
    end

    test "the shipped or global layer may grant it" do
      assert Network.from_layers([layer("full"), %{}]) == :full
      assert Network.from_layers([%{}, layer("full")]) == :full
    end

    test "the global layer wins over the shipped one" do
      assert Network.from_layers([layer("full"), layer("off")]) == :off
    end

    test "a PROJECT layer cannot grant it" do
      # the non-elevation rule: a checked-out repository must not be able to
      # give itself the network
      assert Network.from_layers([%{}, %{}, layer("full")]) == :off
      assert Network.from_layers([layer("off"), %{}, layer("full"), layer("full")]) == :off
    end

    test "atoms and strings both read" do
      assert Network.from_layers([layer(:full), %{}]) == :full
      assert Network.from_layers([%{}, layer(:off)]) == :off
    end

    test "an unknown value is an error, never a silent off" do
      assert_raise ArgumentError, ~r/invalid \[sandbox\] network/, fn ->
        Network.from_layers([layer("yes please"), %{}])
      end
    end

    test "a sandbox section that is not a map is ignored" do
      assert Network.from_layers([%{"sandbox" => "nonsense"}, %{}]) == :off
    end
  end

  describe "requested?/1" do
    test "a project layer that asks counts as a request" do
      assert Network.requested?([%{}, %{}, layer("full")])
      assert Network.requested?([%{}, %{}, %{}, layer("full")])
    end

    test "no project layer, or a project layer saying off, is no request" do
      refute Network.requested?([])
      refute Network.requested?([%{}, %{}])
      refute Network.requested?([%{}, %{}, layer("off")])
      refute Network.requested?([layer("full"), layer("full")])
    end

    test "a request is a request even when the policy already grants it" do
      # the two questions are independent: the repo states a wish, the
      # shipped/global layers decide the policy
      assert Network.requested?([layer("full"), %{}, layer("full")])
    end

    test "a typo in the request is an error, not silence" do
      assert_raise ArgumentError, ~r/invalid \[sandbox\] network/, fn ->
        Network.requested?([%{}, %{}, layer("yes")])
      end
    end
  end

  describe "full?/1 and label/1" do
    test "only :full is full" do
      assert Network.full?(:full)
      refute Network.full?(:off)
      refute Network.full?(nil)
    end

    test "the label is the spelling a human sees" do
      assert Network.label(:full) == "full"
      assert Network.label(:off) == "off"
      assert Network.label(nil) == "off"
    end
  end
end
