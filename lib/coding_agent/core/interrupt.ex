# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Interrupt do
  @moduledoc """
  User-stop coordination for running turns (opencode's esc) — in ONE
  place.

  ## Why a separate process + ETS

  A running turn executes its blocking loop in a worker task; a user stop
  is requested from the TUI/Control process and must reach streaming and
  tool code promptly. The stop flag and active-stream cancel closure live in
  a named ETS table owned by the separate `CodingAgent.Core.Interrupt.Table`
  process (OTP review finding 7), so a restart of this coordinator does not
  lose a pending stop or a running stream's hard-cancel handle. Reads on the
  token-frequency streaming path are direct ETS lookups (`requested?/1`);
  only writes go through the owner.

  ## Two-tier stop

  - **Cooperative**: `requested?/1` is checked between stream events
    (text AND reasoning) and at loop boundaries; the partial answer is
    kept (opencode parity).
  - **Hard**: while a stream is active the session `register/2`s a
    closure that closes the underlying `ReqLLM.StreamResponse`;
    `request/1` fires it in a monitored, bounded process, killing the
    HTTP work and unblocking the session even if no further delta would
    ever arrive (the reasoning-only stall).

  Client calls catch exits and degrade rather than taking a TUI/worker
  caller down when the coordinator is briefly restarting.
  """

  use GenServer

  require Logger

  alias CodingAgent.Core.Interrupt.Table

  @call_timeout 5_000

  # A hard cancel closes a provider stream; a wedged StreamServer must not
  # leave the cancel worker alive forever.
  @cancel_timeout 5_000

  @typedoc "Session id whose turn is being stopped."
  @type id :: String.t()

  @typedoc "Closure that closes the active provider stream."
  @type cancel_fun :: (-> any())

  @type snapshot :: %{
          requested?: boolean(),
          at: integer() | nil,
          cancelling?: boolean()
        }

  # -- Client -----------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Requests the running turn for `id` to stop: raises the flag and fires
  the registered stream cancel closure (if a stream is active). Safe to
  call at any time and idempotent.
  """
  @spec request(id()) :: :ok
  def request(id) do
    case safe_call({:request, id}) do
      :ok -> :ok
      _ -> :ok
    end
  end

  @doc "Clears the flag and any registered cancel handle (turn-end reset)."
  @spec clear(id()) :: :ok
  def clear(id) do
    _ = safe_call({:clear, id})
    :ok
  end

  @doc false
  @spec own(id(), pid()) :: :ok
  def own(id, pid) when is_pid(pid) do
    _ = safe_call({:own, id, pid})
    :ok
  end

  @doc false
  @spec clear_for(id(), pid()) :: :ok
  def clear_for(id, pid) when is_pid(pid) do
    _ = safe_call({:clear_for, id, pid})
    :ok
  end

  @doc """
  Registers the cancel closure for the currently active stream. Called
  by the session right after the stream is created and unregistered when
  the stream ends.
  """
  @spec register(id(), cancel_fun()) :: :ok
  def register(id, fun) when is_function(fun, 0) do
    _ = safe_call({:register, id, fun})
    :ok
  end

  @doc "Drops the active-stream cancel handle (stream ended/aborted)."
  @spec unregister(id()) :: :ok
  def unregister(id) do
    _ = safe_call({:unregister, id})
    :ok
  end

  @doc """
  Cooperative read for the hot streaming path: a direct ETS lookup, no
  message to this process. Returns false when the table is absent rather
  than raising.
  """
  @spec requested?(id()) :: boolean()
  def requested?(id) do
    case Table.fetch(id) do
      %{requested?: true} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  @doc "Observability snapshot for the TUI/tests."
  @spec snapshot(id()) :: snapshot()
  def snapshot(id) do
    case Table.fetch(id) do
      nil ->
        %{requested?: false, at: nil, cancelling?: false}

      row ->
        %{
          requested?: Map.get(row, :requested?, false),
          at: Map.get(row, :at),
          cancelling?: is_function(Map.get(row, :cancel))
        }
    end
  rescue
    _ -> %{requested?: false, at: nil, cancelling?: false}
  end

  defp safe_call(message) do
    GenServer.call(__MODULE__, message, @call_timeout)
  catch
    :exit, reason ->
      Logger.debug("interrupt coordinator unavailable: #{inspect(reason)}")
      {:error, :unavailable}
  end

  # -- Server -----------------------------------------------------------------

  @impl true
  def init(nil) do
    # The ETS table is owned by CodingAgent.Core.Interrupt.Table (started
    # before this process); the coordinator holds no durable state of its
    # own so a restart never loses a flag or cancel handle.
    {:ok, %{}}
  end

  @impl true
  def handle_call({:request, id}, _from, state) do
    cancel = Table.request(id)
    fire_cancel(cancel)
    {:reply, :ok, state}
  end

  def handle_call({:clear, id}, _from, state) do
    Table.clear(id)
    {:reply, :ok, state}
  end

  def handle_call({:own, id, pid}, _from, state) do
    Table.own(id, pid)
    {:reply, :ok, state}
  end

  def handle_call({:clear_for, id, pid}, _from, state) do
    Table.clear_for(id, pid)
    {:reply, :ok, state}
  end

  def handle_call({:register, id, fun}, _from, state) do
    Table.register(id, fun)
    {:reply, :ok, state}
  end

  def handle_call({:unregister, id}, _from, state) do
    Table.unregister(id)
    {:reply, :ok, state}
  end

  # Fire the cancel in a bounded, monitored worker: the TUI/worker must
  # never block on a wedged StreamServer, a crash in provider-stack
  # cleanup must not take the caller down, and a hanging close must not
  # leave the worker alive forever (OTP review finding 7).
  defp fire_cancel(nil), do: :ok

  defp fire_cancel(fun) do
    spawn(fn ->
      {pid, ref} =
        spawn_monitor(fn ->
          try do
            fun.()
          rescue
            e -> Logger.debug("interrupt cancel raised: #{Exception.message(e)}")
          catch
            kind, reason -> Logger.debug("interrupt cancel #{kind}: #{inspect(reason)}")
          end
        end)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} ->
          :ok
      after
        @cancel_timeout ->
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
          after
            100 -> :ok
          end
      end
    end)

    :ok
  end
end
