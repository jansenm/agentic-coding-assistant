# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.InterruptRestartTest do
  @moduledoc "OTP review finding 7: interrupt state survives a coordinator restart; clients never exit."
  use ExUnit.Case, async: false

  alias CodingAgent.Core.Interrupt

  defp restart_coordinator do
    if Process.whereis(Interrupt) == nil do
      _ = Supervisor.restart_child(CodingAgent.Supervisor, Interrupt)
    end

    :ok
  end

  setup do
    on_exit(fn -> restart_coordinator() end)
    :ok
  end

  test "flag and active cancel closure survive a coordinator restart" do
    id = "interrupt-restart-#{System.unique_integer([:positive])}"
    test_pid = self()

    assert :ok = Interrupt.register(id, fn -> send(test_pid, :cancelled) end)
    assert :ok = Interrupt.request(id)
    assert_receive :cancelled, 500

    assert :ok = Supervisor.terminate_child(CodingAgent.Supervisor, Interrupt)
    assert Process.whereis(Interrupt) == nil

    assert Interrupt.requested?(id)
    assert %{requested?: true, cancelling?: true} = Interrupt.snapshot(id)

    {:ok, _pid} = Supervisor.restart_child(CodingAgent.Supervisor, Interrupt)
    assert :ok = Interrupt.request(id)
    assert_receive :cancelled, 1_000
    Interrupt.clear(id)
    refute Interrupt.requested?(id)
  end

  test "client calls degrade instead of exiting while the coordinator is down" do
    id = "interrupt-down-#{System.unique_integer([:positive])}"

    assert :ok = Supervisor.terminate_child(CodingAgent.Supervisor, Interrupt)
    assert Process.whereis(Interrupt) == nil

    assert :ok = Interrupt.request(id)
    assert :ok = Interrupt.register(id, fn -> :ok end)
    assert :ok = Interrupt.unregister(id)
    assert :ok = Interrupt.clear(id)
    assert %{requested?: false, cancelling?: false} = Interrupt.snapshot(id)

    {:ok, _pid} = Supervisor.restart_child(CodingAgent.Supervisor, Interrupt)
    assert :ok = Interrupt.request(id)
    Interrupt.clear(id)
  end
end
