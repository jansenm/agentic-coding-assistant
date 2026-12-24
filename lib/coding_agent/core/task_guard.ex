# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.TaskGuard do
  @moduledoc """
  Binds the lifetime of a supervised background task to its owner.

  `Task.Supervisor.async_nolink/3` contains crashes but does not stop the
  task when its owner goes away: the task is linked to the supervisor, not
  to the session (or compaction run) that started it. A blocking tool or
  provider call therefore kept running after its session was stopped or
  killed and could still write the worktree or the store (OTP review
  finding 1/3/6).

  `guard/2` spawns a tiny monitor process watching BOTH the owner and the
  task; whichever ends first decides what happens to the other:

    * owner gone (normal, crash or `:kill`) -> the task is killed immediately,
      even while it is blocked in provider I/O, and `on_owner_down` runs;
    * task done (return or crash) -> the guard exits, leaving the owner
      untouched.

  The guard itself owns nothing and leaks no monitor: it exits on the first
  `:DOWN` and monitors both processes for its whole lifetime.
  """

  @doc """
  Guards `task_pid` against `owner_pid` ending. Called from inside the task
  process itself (the task knows its own pid; the owner is captured before
  spawning). Returns the guard pid.
  """
  @spec guard(pid(), pid(), (-> any())) :: pid()
  def guard(task_pid, owner_pid, on_owner_down \\ fn -> :ok end)
      when is_pid(task_pid) and is_pid(owner_pid) do
    spawn(fn ->
      owner_ref = Process.monitor(owner_pid)
      task_ref = Process.monitor(task_pid)

      receive do
        {:DOWN, ^owner_ref, :process, ^owner_pid, _reason} ->
          Process.exit(task_pid, :kill)

          try do
            on_owner_down.()
          rescue
            _ -> :ok
          catch
            _, _ -> :ok
          end

          :ok

        {:DOWN, ^task_ref, :process, ^task_pid, _reason} ->
          Process.demonitor(owner_ref, [:flush])
          :ok
      end
    end)
  end
end
