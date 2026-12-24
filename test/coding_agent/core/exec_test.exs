# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.ExecTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Core.Exec
  alias CodingAgent.Core.Interrupt
  alias CodingAgent.Core.Sandbox

  @tmp_root System.tmp_dir!() |> Path.join("agent-exec-#{System.unique_integer([:positive])}")

  setup_all do
    File.mkdir_p!(@tmp_root)
    on_exit(fn -> File.rm_rf!(@tmp_root) end)
    :ok
  end

  setup do
    File.rm_rf!(@tmp_root)
    File.mkdir_p!(@tmp_root)
    %{profile: %{root: @tmp_root}}
  end

  defp tmp(name), do: Path.join(@tmp_root, name)

  describe "run/5 stdin (ADR 030)" do
    test "feeds the payload to the child's standard input", %{profile: profile} do
      file = tmp("via-tee.txt")

      assert {:ok, output, 0} =
               Exec.run({:exec, "tee", [file]}, @tmp_root, 10, profile, stdin: "hello\n")

      # tee echoes stdin to stdout AND writes the file
      assert output =~ "hello"
      assert File.read!(file) == "hello\n"
    end

    test "is byte-exact, including multibyte and empty payloads", %{profile: profile} do
      file = tmp("bytes.txt")
      content = String.duplicate("ü✓ line\n", 500)

      assert {:ok, _, 0} =
               Exec.run({:exec, "tee", [file]}, @tmp_root, 10, profile, stdin: content)

      assert File.read!(file) == content

      empty = tmp("empty.txt")
      assert {:ok, _, 0} = Exec.run({:exec, "tee", [empty]}, @tmp_root, 10, profile, stdin: "")
      assert File.read!(empty) == ""
    end

    test "the writer sees EOF: the child terminates without a timeout", %{profile: profile} do
      # `cat` with no path reads stdin until EOF; without the pipe-close
      # trick it would hang until the deadline.
      assert {:ok, output, 0} =
               Exec.run({:exec, "cat", []}, @tmp_root, 10, profile, stdin: "drained\n")

      assert output == "drained\n"
    end

    test "works through the shell spec form too", %{profile: profile} do
      file = tmp("shell-stdin.txt")

      assert {:ok, _, 0} =
               Exec.run({:shell, "cat > #{file}"}, @tmp_root, 10, profile, stdin: "via shell\n")

      assert File.read!(file) == "via shell\n"
    end

    test "a payload larger than one port message arrives whole", %{profile: profile} do
      file = tmp("large.txt")
      content = :crypto.strong_rand_bytes(300_000)

      assert {:ok, _, 0} =
               Exec.run({:exec, "tee", [file]}, @tmp_root, 30, profile, stdin: content)

      assert File.read!(file) == content
    end

    test "a child that dies before draining the payload is an outcome, not an exit",
         %{profile: profile} do
      # `dd` opens its output first and exits WITHOUT reading stdin when
      # the open fails. Past the pipe buffer (~64 KiB) the write end then
      # sees EPIPE, which the VM delivers as an EXIT signal to the port's
      # owner — the CALLER. That killed the turn and the model never saw
      # the reason (review N107); 10 KiB lands as an exit status, 300 KiB
      # as `EXIT :epipe`, so the size decides.
      missing = tmp("missing/out.txt")
      content = :crypto.strong_rand_bytes(300_000)

      assert {:ok, output, 1} =
               Exec.run({:exec, "dd", ["of=#{missing}", "status=none"]}, @tmp_root, 30, profile,
                 stdin: content
               )

      # the child's own stderr is the outcome
      assert output =~ "failed to open"
      assert output =~ "missing/out.txt"
      refute File.exists?(missing)
    end
  end

  describe "stdin caller death (OTP review finding 6)" do
    test "killing the caller stops the helper and its OS child", %{profile: profile} do
      tag = "exec-caller-death-#{System.unique_integer([:positive])}"
      marker = tmp("#{tag}.marker")

      caller =
        spawn(fn ->
          Exec.run(
            {:shell, "sleep 0.3; touch #{marker}"},
            @tmp_root,
            10,
            profile,
            stdin: "x"
          )
        end)

      on_exit(fn -> if Process.alive?(caller), do: Process.exit(caller, :kill) end)

      ref = Process.monitor(caller)
      assert eventually(fn -> os_process_with?(tag) end)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}, 1_000

      assert eventually(fn -> not os_process_with?(tag) end, 80)
      Process.sleep(500)
      refute File.exists?(marker)
    end
  end

  defp os_process_with?(needle) do
    {out, _} = System.cmd("ps", ["-eo", "args"], stderr_to_stdout: true)
    String.contains?(out, needle)
  end

  defp eventually(fun, tries \\ 100)

  defp eventually(_fun, 0), do: false

  defp eventually(fun, tries) do
    if fun.() do
      true
    else
      Process.sleep(20)
      eventually(fun, tries - 1)
    end
  end

  describe "run/5 env" do
    test "overrides are visible to the child", %{profile: profile} do
      assert {:ok, output, 0} =
               Exec.run({:shell, "printf '%s' \"$CA_TEST_VAR\""}, @tmp_root, 10, profile,
                 env: [{"CA_TEST_VAR", "from-env"}]
               )

      assert output == "from-env"
    end

    test "an override wins over the inherited value", %{profile: profile} do
      System.put_env("CA_TEST_INHERITED", "parent")
      on_exit(fn -> System.delete_env("CA_TEST_INHERITED") end)

      assert {:ok, output, 0} =
               Exec.run({:shell, "printf '%s' \"$CA_TEST_INHERITED\""}, @tmp_root, 10, profile,
                 env: [{"CA_TEST_INHERITED", "child"}]
               )

      assert output == "child"
    end

    test "the git editor neutralization shape works (review F7)", %{profile: profile} do
      assert {:ok, output, 0} =
               Exec.run(
                 {:shell, "printf '%s %s' \"$GIT_EDITOR\" \"$GIT_PAGER\""},
                 @tmp_root,
                 10,
                 profile,
                 env: [{"GIT_EDITOR", "true"}, {"GIT_PAGER", "cat"}]
               )

      assert output == "true cat"
    end
  end

  describe "run/5 truncate option (review F2/F5)" do
    test "default keeps head+tail with a marker", %{profile: profile} do
      # 300 KiB > 256 KiB: the default truncates
      cmd = "yes xx | head -c 300000"
      assert {:ok, out, 0} = Exec.run({:shell, cmd}, @tmp_root, 10, profile)
      assert out =~ "output truncated"
    end

    test "truncate: false returns the raw bytes, no marker", %{profile: profile} do
      cmd = "yes xx | head -c 300000"
      assert {:ok, out, 0} = Exec.run({:shell, cmd}, @tmp_root, 10, profile, truncate: false)
      refute out =~ "output truncated"
      # > the 256 KiB cap, so the raw path really was not cut
      assert byte_size(out) > 256 * 1024
    end

    test "with a session scratch the overflow spills and the marker names it (ADR 038)" do
      scratch = Path.join(@tmp_root, "scratch")
      File.mkdir_p!(scratch)
      profile = %{root: @tmp_root, scratch: scratch}

      cmd = "yes xx | head -c 300000"
      assert {:ok, out, 0} = Exec.run({:shell, cmd}, @tmp_root, 10, profile, label: "shell")

      assert out =~ "output truncated"

      # The named path must be openable (N99): the test sandbox does not
      # bind the scratch over /tmp, so the announced path is the host path
      # — asserting a literal "/tmp/spill/…" would pin the fabrication.
      assert [path] = Regex.run(~r/full output at ([^\s]+)/, out, capture: :all_but_first)
      assert String.starts_with?(path, Path.expand(scratch))
      assert byte_size(File.read!(path)) > 256 * 1024
    end

    test "the held memory does not grow with the output size (OOM fix, N34)" do
      # The freeze, 2026-09-30: `collect` buffered EVERY chunk, so a fast
      # printer grew the BEAM to 11 GB before truncation ran at exit. The
      # accumulator now streams past `@max_bytes` into the spill, so the
      # footprint is a function of the CAP, not the output.
      #
      # The metric matters (review N34): the output is a chain of refc
      # BINARIES, which live OUTSIDE the process heap — `:memory` does not
      # see them, so the first cut of this test was green even on the
      # buggy version. `:binary` (a list of `{ref, size, refc?}`) does.
      #
      # 64 MiB of output in 256 KiB chunks (a 4 ms pause between them so
      # the consumer drains and the port mailbox stays small — a
      # saturating producer floods it and makes the number
      # scheduling-dependent). 256 chunks, not 1024: the per-chunk `sleep`
      # is a process spawn, so the iteration count dominated the test's
      # wall clock (≈5 s) without changing what it measures — the
      # footprint is a function of the output total.
      #
      # Fixed: the accumulator holds O(cap) plus the mailbox backlog,
      # measured ~10-12 MB here (3-16 MB across runs and shapes) and FLAT
      # from 64 to 8192 chunks (512 MB output). Buggy: it held the whole
      # stream, 64 MB here (128 MB with the final materialization). 40 MB
      # separates them with margin — the old metric (`:memory`) never saw
      # the refc binaries and was green on the bug (N34).
      peak = peak_binary_for(256)
      assert peak < 40 * 1024 * 1024, "peak #{peak} bytes"

      # and the spill really happened, with the in-file cap marker
      scratch = Path.join(@tmp_root, "scratch-oom-256")
      host = Path.wildcard(Path.join(scratch, "spill/shell-*")) |> List.first()
      assert host != nil
      file = File.read!(host)
      assert byte_size(file) >= 16 * 1024 * 1024
      assert file =~ "spill truncated"
    end

    # Emits `chunks` x 256 KiB with a short pause; returns the worker's
    # peak binary footprint.
    defp peak_binary_for(chunks) do
      scratch = Path.join(@tmp_root, "scratch-oom-#{chunks}")
      File.mkdir_p!(scratch)
      profile = %{root: @tmp_root, scratch: scratch, session_id: nil}
      me = self()

      cmd = "for i in $(seq 1 #{chunks}); do printf '%262144s' x; sleep 0.004; done"

      {pid, ref} =
        spawn_monitor(fn ->
          out = Exec.run({:shell, cmd}, @tmp_root, 60, profile, label: "shell")
          send(me, {:done, out})
        end)

      peak = sample_binary(pid, 0)
      assert_receive {:done, {:ok, out, 0}}, 60_000
      assert Process.demonitor(ref, [:flush])
      assert out =~ "output truncated"
      peak
    end

    # The process's own binary footprint (refc + heap binaries), summed.
    # `Process.info(pid, :memory)` misses refc binaries entirely — the
    # whole point of the metric choice.
    defp sample_binary(pid, peak) do
      case Process.info(pid, :binary) do
        {:binary, binaries} ->
          total = binaries |> Enum.map(&elem(&1, 1)) |> Enum.sum()
          Process.sleep(2)
          sample_binary(pid, max(peak, total))

        nil ->
          peak
      end
    end

    test "a chatty command is stopped on time, not at its deadline (N33)" do
      # Before the fix the stop flag was read only in the `after` tick,
      # which never fires while data keeps arriving: a build printing
      # progress every 20 ms ignored esc until its deadline. The flag is
      # now checked after every chunk too.
      id = "exec-chatty-stop-#{System.unique_integer([:positive])}"
      profile = %{root: @tmp_root, session_id: id}
      Interrupt.clear(id)

      task =
        Task.async(fn ->
          Exec.run({:shell, "while true; do echo tick; sleep 0.02; done"}, @tmp_root, 60, profile)
        end)

      Process.sleep(400)
      Interrupt.request(id)

      assert {:stopped, out} = Task.await(task, 5_000)
      assert out =~ "tick"
      Interrupt.clear(id)
    end
  end

  describe "cancellation (esc kills a running command)" do
    test "a stop request kills a silent command well before its deadline", %{profile: profile} do
      id = "exec-stop-#{System.unique_integer([:positive])}"
      profile = Map.put(profile, :session_id, id)
      started = System.monotonic_time(:millisecond)

      task =
        Task.async(fn ->
          # 60s deadline; the process prints nothing, so only the stop
          # tick can end it.
          Exec.run({:shell, "echo started; sleep 60"}, @tmp_root, 60, profile)
        end)

      # let the port open, then request the stop
      Process.sleep(100)
      CodingAgent.Core.Interrupt.request(id)

      assert {:stopped, out} = Task.await(task, 5_000)
      assert out =~ "started"
      assert System.monotonic_time(:millisecond) - started < 5_000

      CodingAgent.Core.Interrupt.clear(id)
    end

    test "without a session id the command keeps its own deadline", %{profile: profile} do
      # the bare-scope profile has no :session_id; even a set flag keyed
      # by nothing must not stop it (there is no id to look up)
      assert {:timeout, _} =
               Exec.run({:shell, "sleep 60"}, @tmp_root, 1, profile)
    end
  end

  describe "stdin_command/2 (shared EOF spelling)" do
    test "wraps a shell spec in a head -c pipeline" do
      assert {:ok, "/bin/sh", ["-c", command]} =
               Sandbox.stdin_command(7, {:shell, "tee out.txt"})

      assert command =~ "head -c 7"
      assert command =~ "tee out.txt"
    end

    test "keeps exec argv as positional parameters (no re-parsing)" do
      assert {:ok, "/bin/sh", ["-c", command, "sh", exe, "a b", "; rm -rf /"]} =
               Sandbox.stdin_command(3, {:exec, "sh", ["a b", "; rm -rf /"]})

      assert command =~ "head -c 3"
      assert command =~ ~s(exec "$@")
      assert Path.type(exe) == :absolute
    end
  end
end
