# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.CompactionDeferredTest do
  @moduledoc "OTP review finding 3: background compaction events are deferred until accepted."
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Events, Interrupt}
  alias CodingAgent.Core.Session.{Compactor, State, Store, Usage}

  setup do
    id = "compaction-deferred-#{System.unique_integer([:positive])}"
    {:ok, _} = Registry.register(CodingAgent.EventRegistry, {Events.key(), id}, nil)
    on_exit(fn -> Store.delete(id) end)
    {:ok, id: id}
  end

  defp warning_state(id) do
    context =
      ReqLLM.Context.new([
        ReqLLM.Context.system("s"),
        ReqLLM.Context.user(String.duplicate("x", 4000))
      ])

    %State{
      id: id,
      model: "ollama:test",
      status: :idle,
      test_mode: false,
      context: context,
      context_window: 1_000,
      compaction_soft_limit: 500,
      compaction_hard_limit: 900,
      usage: Usage.from_map(%{last_input_tokens: 500, input_tokens: 0, output_tokens: 0})
    }
  end

  test "with_deferred_events collects events without publishing or writing display rows", %{
    id: id
  } do
    state = warning_state(id)
    refute Interrupt.requested?(id)
    assert Store.display(id) == []

    {{warned, true}, events} =
      Compactor.with_deferred_events(fn -> Compactor.warn_approaching(state) end)

    assert warned.compaction_warned
    assert [info] = events
    assert {:info, text} = info
    assert text =~ "context at"
    refute_receive {:agent, ^id, {:info, _}}, 100
    assert Store.display(id) == []

    assert :ok = Compactor.deliver_events(state, events)
    assert_receive {:agent, ^id, {:info, ^text}}, 500
    assert Enum.any?(Store.display(id), &(&1.text == text))
  end
end
