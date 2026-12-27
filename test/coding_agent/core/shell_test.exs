# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Tools.ShellTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias CodingAgent.Core.Permissions
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Tools.Shell

  @tmp_root System.tmp_dir!() |> Path.join("agent-shell-#{System.unique_integer()}")

  setup_all do
    File.mkdir_p!(@tmp_root)
    on_exit(fn -> File.rm_rf!(@tmp_root) end)
    :ok
  end

  setup do
    File.rm_rf!(@tmp_root)
    File.mkdir_p!(@tmp_root)
    tool = tool_for_scope()
    {:ok, tool: tool, scope_root: @tmp_root}
  end

  defp tool_for_scope do
    Shell.tool(%{root: @tmp_root})
  end

  describe "tool behavior" do
    test "captures stdout, stderr and the exit code", %{tool: tool} do
      {:ok, out} =
        ReqLLM.Tool.execute(tool, %{
          "command" => "echo hello; echo err >&2; exit 3"
        })

      assert out =~ "hello"
      assert out =~ "err"
      assert out =~ "exit 3"
    end

    test "runs with cwd pinned to the scope root", %{tool: tool} do
      {:ok, out} = ReqLLM.Tool.execute(tool, %{"command" => "pwd"})
      assert out =~ @tmp_root
    end

    test "times out, kills the command and returns partial output", %{tool: tool} do
      {:ok, out} =
        ReqLLM.Tool.execute(tool, %{
          "command" => "echo start; sleep 10; echo never-ever-ran",
          "timeout_secs" => 1
        })

      assert out =~ "TIMED OUT"
      assert out =~ "start"
      # the echoed command line contains the marker; the *output section*
      # must not — kill happened before the sleep ended
      [_header, output] = String.split(out, "--- output ---\n", parts: 2)
      assert output == "start\n"
    end

    test "hard cap refuses oversized timeouts", %{tool: tool} do
      {:error, msg} = ReqLLM.Tool.execute(tool, %{"command" => "x", "timeout_secs" => 5000})
      assert msg =~ "hard cap"
      assert msg =~ "split the work"
    end

    test "non-numeric timeouts are rejected", %{tool: tool} do
      # req_llm schema-validates before our callback sees it
      assert {:error, %ReqLLM.Error.Validation.Error{} = e} =
               ReqLLM.Tool.execute(tool, %{"command" => "x", "timeout_secs" => "banana"})

      assert Exception.message(e) =~ "timeout_secs"
    end

    test "empty or missing command is rejected", %{tool: tool} do
      assert {:error, _} = ReqLLM.Tool.execute(tool, %{"command" => ""})
      assert {:error, _} = ReqLLM.Tool.execute(tool, %{})
    end

    test "effective_timeout clamps and defaults" do
      assert {:ok, 300} = Shell.effective_timeout(%{})
      assert {:ok, 900} = Shell.effective_timeout(%{"timeout_secs" => 900})
      assert {:ok, 1} = Shell.effective_timeout(%{"timeout_secs" => 0})
      assert {:error, msg} = Shell.effective_timeout(%{"timeout_secs" => 9999})
      assert msg =~ "hard cap"
      assert {:ok, 300} = Shell.effective_timeout("not a map")
    end

    test "soft cap export matches the default" do
      assert Shell.soft_cap() == 300
    end

    test "escalations/1 reads the coarse booleans the agent states" do
      assert Shell.escalations(%{}) == []
      assert Shell.escalations(%{"network" => true}) == [:network]
      assert Shell.escalations(%{"change_vcs" => true}) == [:change_vcs]
      assert Shell.escalations(%{network: true, change_vcs: true}) == [:network, :change_vcs]
      assert Shell.escalations(%{"network" => false}) == []
      assert Shell.escalations("nope") == []
    end

    test "escalated?/1" do
      refute Shell.escalated?(%{"command" => "echo hi"})
      assert Shell.escalated?(%{"command" => "curl x", "network" => true})
    end

    test "reason/1 reads and trims the stated reason" do
      assert Shell.reason(%{"reason" => "why"}) == "why"
      assert Shell.reason(%{reason: "why"}) == "why"
      assert Shell.reason(%{"reason" => "  "}) == nil
      assert Shell.reason(%{}) == nil
      assert Shell.reason("nope") == nil
    end

    test "escalation_verdict/1 requires a reason for an escalation" do
      assert :ok = Shell.escalation_verdict(%{"command" => "echo hi"})
      assert :ok = Shell.escalation_verdict(%{"network" => true, "reason" => "why"})

      assert {:error, msg} = Shell.escalation_verdict(%{"network" => true})
      assert msg =~ "reason"

      assert {:error, _} = Shell.escalation_verdict(%{"change_vcs" => true})
      assert {:error, _} = Shell.escalation_verdict(%{"network" => true, "reason" => "  "})
    end

    test "profile/2 carries the scope mounts and the escalations" do
      scope = %{root: @tmp_root, mounts: %{rw: ["/rw"], ro: ["/ro"], hide: ["/hide"]}}

      profile = Shell.profile(scope, %{"network" => true})

      assert profile.root == @tmp_root
      assert profile.network == true
      assert profile.change_vcs == false
      assert profile.rw == ["/rw"]
      assert profile.ro == ["/ro"]
      assert profile.hide == ["/hide"]
    end

    test "profile/2 carries the session id so esc can kill a running shell (ADR 017/018)" do
      profile = Shell.profile(%{root: @tmp_root, session_id: "sess-1"}, %{})
      assert profile.session_id == "sess-1"
    end

    test "profile/2 tolerates a bare root and no mounts" do
      profile = Shell.profile(%{root: @tmp_root}, %{})

      assert profile.rw == []
      assert profile.ro == []
      assert profile.hide == []
      assert profile.scratch == nil
    end

    test "profile/2 derives the session scratch from the scope (ADR 022)" do
      scope = %{root: @tmp_root, session_id: "shell-scratch-x"}
      profile = Shell.profile(scope, %{})

      assert profile.scratch == CodingAgent.Core.Session.Scratch.path("shell-scratch-x")

      # a bare root scope has no session id and keeps the tmpfs
      assert Shell.profile(%{root: @tmp_root}, %{}).scratch == nil
    end

    test "profile/2 marks the root read-only for a read-only shell scope" do
      rw = Shell.profile(%{root: @tmp_root}, %{})
      ro = Shell.profile(%{root: @tmp_root, shell_mode: :ro}, %{})

      assert rw.root_ro == false
      assert ro.root_ro == true
    end

    # -- the EROFS note (P5, fourth path) ----------------------------------

    test "note/2: no EROFS in the output means no note" do
      assert Shell.note(Shell.profile(%{root: @tmp_root}, %{}), "hi\n") == ""
      assert Shell.note(Shell.profile(%{root: @tmp_root}, %{}), "") == ""
    end

    test "note/2: a write hit on a read-only path names the missing change_vcs grant and the git tool" do
      note = Shell.note(Shell.profile(%{root: @tmp_root}, %{}), "dd: Read-only file system\n")

      assert note =~ "note: a write hit a read-only path"
      assert note =~ "without the SHELL tool's `change_vcs` option"
      assert note =~ "use the `git` tool"
      # conditional, because the profile knows the grant, not the path
      assert note =~ "that is what failed"
    end

    test "note/2: it says that change_vcs belongs to the shell tool, not to the sandbox" do
      # An agent read the old sentence as "the sandbox has a change_vcs switch"
      # and never tried it (measured: a `git push --delete` in a shell call,
      # answered with a HIGH issue against the harness). The note now names
      # the tool that owns the parameter and how to apply it to THIS call.
      note = Shell.note(Shell.profile(%{root: @tmp_root}, %{}), "dd: Read-only file system\n")

      assert note =~ "it is a parameter of this tool, not of the sandbox"
      assert note =~ "re-run THIS call with `change_vcs: true` and a reason"
    end

    test "note/2: a call that already has change_vcs gets the standing sentence only" do
      profile = Shell.profile(%{root: @tmp_root}, %{"change_vcs" => true})
      note = Shell.note(profile, "git: Read-only file system\n")

      assert note =~ "Only the sandbox root and the configured cache mounts are writable"
      refute note =~ "without change_vcs"
      refute note =~ "the git tool"
    end

    test "note/2: no grant widens a path outside the scope root (N115)" do
      # Measured: deleting a file in the OTHER worktree from this one — the
      # note offered `change_vcs`, which cannot bind another tree's files.
      erofs = "mv: cannot remove 'x': Read-only file system\n"

      for args <- [%{}, %{"change_vcs" => true}] do
        note = Shell.note(Shell.profile(%{root: @tmp_root}, args), erofs)

        assert note =~ "not writable by any grant"
        assert note =~ "change_vcs widens the repository's git state, not the filesystem"
      end
    end

    test "note/2: root_ro wins — a policy is named, and no flag is offered" do
      profile = Shell.profile(%{root: @tmp_root, shell_mode: :ro}, %{})
      note = Shell.note(profile, "sh: Read-only file system\n")

      assert note =~ "shell_mode: :ro"
      assert note =~ "a policy, not a missing flag"
      refute note =~ "change_vcs"
      # and the root is NOT called writable, because it is not
      refute note =~ "Only the sandbox root"
    end
  end

  describe "gate integration (ADR 010, LLM-free)" do
    test "shell defaults to :allow under the (required) confining sandbox (ADR 030)" do
      policy = Permissions.load(nil, nil)
      # shell/git joined the allow class with ADR 030; the escalation
      # ask is the GATE's fallback, not the pure policy default.
      assert Permissions.effective(policy, "shell", "", "default") == :allow
      #    (write_file comparison for regression clarity)
      assert Permissions.effective(policy, "write_file", "", "default") == :allow
    end

    test "an explicit ask policy still interrupts and executes on approval" do
      id = "shell-gate-#{System.unique_integer()}"
      toml = Path.join(@tmp_root, "ask-shell.toml")
      File.write!(toml, "[permissions.shell]\n\"*\" = \"ask\"\n")

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          scope_root: @tmp_root,
          test_mode: true,
          policy: Permissions.load(nil, toml)
        )

      marker = Path.join(@tmp_root, "shell-ran-#{System.unique_integer()}")

      :ok =
        Session.debug_gate(id, [
          %{id: "s1", name: "shell", arguments: %{"command" => "touch #{marker}"}}
        ])

      {:ok, state} = Session.state(id)
      assert state.status == :interrupted
      refute File.exists?(marker)

      {:ok, state2} = Session.decide(id, [%{id: "s1", decision: :approve}])
      assert state2.status == :idle
      assert File.exists?(marker)
    end

    test "a rejected shell call leaves no trace", do: reject_rejected_shell()
  end

  # -- Command redirects ------------------------------------------------------
  #
  # EVERYTHING CHECKED FOR IN HERE NEEDS TO BE JUSTIFIED. An assertion in this
  # block is not "an input the matcher happens to get right" — it is a claim
  # about a SHAPE, and a shape is only worth a test if a measurement or an
  # owner ruling put it there. Before adding one, answer: which round did this
  # cost, or which ruling demands it? "It would be nice to know" is not a
  # reason — that is exactly how the seven-row table grew, and it is why it
  # had to be deleted again.
  #
  # The evolution, so the same trip is not taken twice:
  #
  #   v1  2026-09-15  amendment 2 of ADR 010: a seven-row table — grep, rg,
  #                   ag, ack, sg, git, timeout. Leading word only.
  #   v2  2026-10-13  renamed: `blacklisted?` -> `redirect`, `:ok | {:hint,
  #                   msg}`. The hint became ADVICE, escapable by stating an
  #                   escalation — a hint may not steer the honest spelling
  #                   away while `bash -c '…'` reaches the gate and runs.
  #   v3  2026-10-25  a `cd <path> &&` prefix was to be stripped and what
  #                   follows judged. MEASURED against the 161 `shell` calls
  #                   this repo's own store holds: hint firings went 1 -> 79,
  #                   because 78 of those calls are `cd ~/Projects/… && <prog>`
  #                   — the ordinary way this caller names its directory.
  #                   Built, measured, never shipped.
  #   v4  2026-10-28  the table is gone. One rule: a PLAIN grep search.
  #
  # Why v4 looks like this — the two numbers that justify every assertion
  # below. On that same corpus (8 sessions, 519 display rows, 161 shell calls)
  # the table fired TWICE, and both firings were a COMPOSED command (`grep … |
  # head`, `grep … $(…)`) where shell was the RIGHT call, because the
  # derivation is what keeps the result small: two false positives, zero true
  # positives, 159 calls untouched. The rule is therefore not "the leading word
  # is grep" but "the leading word is grep AND the command is not composed" —
  # and the second half is the load-bearing one. A composed command is never
  # hinted: the tools have no pipeline, so `grep -rn foo lib | head -40` is
  # already the cheaper answer and a hint would steer away from it.
  #
  # What is checked, and what each assertion stands on:
  #
  #   plain grep search        the ONE shape where the tool is strictly better:
  #                            caps (200 results, 500 chars per line, 1 MiB per
  #                            file), NAMES the files a walk skipped, spills the
  #                            full list, says "no matches" in a sentence
  #                            instead of exiting 1 — and is allow-by-policy
  #   rg / ag / ack / sg       the same search under another name; sg is
  #                            sushi-ripgrep's wrapper and the clash with Unix
  #                            `sg` is accepted (an agent does not set-group a
  #                            file)
  #   /usr/bin/grep            a caller naming the path means the same program;
  #                            basename, never prefix matching
  #   FOO=1 grep               an env prefix is how a caller passes NO_COLOR or
  #                            GREP_OPTIONS; the assignments are dropped before
  #                            the program word is read
  #   composed -> :ok          the measured false positives; `|`, `&&`, `;`, a
  #                            redirection, `$(…)`, a backtick
  #   `cd … && grep` -> :ok    composed by its own `&&`; stripping the prefix
  #                            is the 1 -> 79 amplifier, not a fix (v3)
  #   git -> :ok               the row never fired on a git call here: no call in
  #                            the corpus has `git` as its LEADING word — the
  #                            33 that mention git do it mid-command (`cd … &&
  #                            git …`). Where a git WRITE does hit the
  #                            read-only `.git` it already explains itself:
  #                            through real bwrap, `git commit` prints
  #                            "index.lock: Read-only file system" and
  #                            `Shell.note/2` appends the cause, naming the git
  #                            tool and `change_vcs: true` plus a reason. Same
  #                            one round, and a note cannot fire on a call that
  #                            would have worked
  #   timeout -> :ok           both parameter schemas already document it
  #   stated escalation        owner ruling 2026-10-13: advice, never a wall.
  #                            A REASONLESS escalation is NOT an escape — it
  #                            must reach the gate and be refused there as
  #                            `:no_reason`; the pair is what keeps a bare
  #                            `true` from becoming one
  #   degenerate input -> :ok  `redirect/1` runs on whatever the model sent; it
  #                            may not be the thing that crashes a round
  #
  # What is deliberately NOT checked, and why (this list is the point — it is
  # where the table used to grow):
  #
  #   * evader spellings (`bash -c 'grep'`, `find -exec grep`, `git grep`,
  #     `awk`). Catching them is an arms race against spellings that buys
  #     nothing: the scope root is read-only unless write access is granted, so
  #     the hint exists to save a ROUND, not to bound anything. Two of them are
  #     asserted as `:ok` to pin the shallowness itself, not to bless them.
  #   * `sed -n`, `cat`, `ls` — the old "one-line follow-ups". Each needs its
  #     own collision check (`cat` the pager alias, `ls` the Lisp interpreter),
  #     and none is strictly worse than its tool the way a plain search is:
  #     `cat` of two lines costs one round either way. Their ABSENCE stays
  #     pinned, so re-adding a row is a test change someone has to argue for.
  #   * shell quoting. A quoted env value with a space defeats the first-word
  #     read (`BAR='a b' grep …` runs), and a pattern containing `<` or `>` is
  #     read as a redirection (also runs). Both are false NEGATIVES, and that
  #     is the direction this rule is allowed to err in; a shell parser is not
  #     worth the round it would save.
  #   * the hint's exact wording. The assertions name the CLAIM ("grep tool",
  #     "allow-by-policy"), never the sentence: the prose is meant to be
  #     edited, the claim is not.
  #   * one gate round trip per shape. A session costs ~4x a unit assertion and
  #     buys the same claim; the gate's half — hint in, tool result out, no
  #     keystroke — is asserted once per OUTCOME (redirected, mixed batch, not
  #     redirected), not once per spelling.

  describe "command redirects (ADR 010 amendment 2, narrowed 2026-10-28)" do
    test "shell grep is redirected with a hint to the native grep tool", %{tool: tool} do
      {:hint, hint} = Shell.redirect(%{"command" => "grep -rn handle_call lib/"})
      assert hint =~ "grep tool"
      assert hint =~ "allow-by-policy"

      # direct tool execution is untouched — the gate is the policy point
      # (cwd is the tmp scope; make the file first)
      File.write!(Path.join(@tmp_root, "t.ex"), "def f, do: 1")
      assert {:ok, out} = ReqLLM.Tool.execute(tool, %{"command" => "grep -c def t.ex"})
      assert out =~ "exit 0"
    end

    test "the whole grep family is redirected: rg, ag, ack, sg" do
      for prog <- ["rg", "ag", "ack", "sg"] do
        assert {:hint, hint} = Shell.redirect(%{"command" => "#{prog} pattern lib/"})
        assert hint =~ "grep tool"
      end
    end

    test "absolute-path programs are recognized by basename" do
      assert {:hint, hint} =
               Shell.redirect(%{"command" => "/usr/bin/grep -n foo bar.ex"})

      assert hint =~ "grep tool"
      assert {:hint, hint} = Shell.redirect(%{"command" => "/bin/grep foo bar"})
      assert hint =~ "grep tool"
    end

    test "non-grep leading programs are not redirected: sed, cat, ls, touch, mix" do
      # the old "one-line follow-ups" — see the block comment above, "What is
      # deliberately NOT checked". Each of these is an assertion that the row
      # is ABSENT, so re-adding one is a test change someone has to argue for.
      assert :ok = Shell.redirect(%{"command" => "sed -n '1,5p' mix.exs"})
      assert :ok = Shell.redirect(%{"command" => "cat mix.exs"})
      assert :ok = Shell.redirect(%{"command" => "ls lib"})
      assert :ok = Shell.redirect(%{"command" => "mix test"})
      assert :ok = Shell.redirect(%{"command" => "echo hello"})
    end

    test "deliberately shallow: pipes, chains and evader spellings get no hint" do
      assert :ok = Shell.redirect(%{"command" => "echo hi | grep hi"})
      assert :ok = Shell.redirect(%{"command" => "bash -c 'grep -rn x lib'"})
      assert :ok = Shell.redirect(%{"command" => "find . -name '*.ex' -exec grep x {} +"})

      # COMPOSED is not a duplicate: the derivation is the reason shell was the
      # right call (measured 2026-10-28 — both real firings in the corpus were
      # of this shape, and both were false positives)
      assert :ok = Shell.redirect(%{"command" => "grep -q foo bar && touch marker"})
      assert :ok = Shell.redirect(%{"command" => "grep -rn foo lib | head -40"})
      assert :ok = Shell.redirect(%{"command" => "grep -rc TODO lib | sort -t: -k2 -rn | head"})
      assert :ok = Shell.redirect(%{"command" => "rg -l 'def handle_call' lib | wc -l"})
      assert :ok = Shell.redirect(%{"command" => "grep foo > out.txt"})
      assert :ok = Shell.redirect(%{"command" => "grep foo 2>&1"})
      assert :ok = Shell.redirect(%{"command" => "grep $(cat pattern) lib"})
      assert :ok = Shell.redirect(%{"command" => "grep `cat pattern` lib"})
      assert :ok = Shell.redirect(%{"command" => "cd lib; grep -rn foo"})
    end

    test "a `cd <path> &&` prefix makes the call composed, so it runs" do
      # the shape is still one a caller writes (49% of the shell calls in this
      # repo's store); it is deliberately NOT stripped: stripping it took the
      # matcher from 1/161 to 79/161 hint firings on that corpus
      assert :ok = Shell.redirect(%{"command" => "cd /work/repo && grep -rn handle_call lib"})
      assert :ok = Shell.redirect(%{"command" => "cd lib && grep -rn foo"})
    end

    test "git through shell is not redirected: the failure note is the teacher" do
      # the row was removed 2026-10-28. `git commit` without change_vcs fails
      # with "index.lock: Read-only file system", and Shell.note/2 appends the
      # cause naming the git tool and change_vcs — same one round, no false
      # positives (measured through real bwrap; see Shell's comment).
      assert :ok = Shell.redirect(%{"command" => "git add -A"})
      assert :ok = Shell.redirect(%{"command" => "git status"})
      assert :ok = Shell.redirect(%{"command" => "git log --oneline -20"})
      assert :ok = Shell.redirect(%{"command" => "/usr/bin/git status"})
    end

    test "timeout through shell is not redirected: the parameter is documented" do
      assert :ok = Shell.redirect(%{"command" => "timeout 30 mix test"})
    end

    test "a stated escalation makes the redirect advice, not a wall" do
      # the same plain search, now asking to run as written: goes to the gate
      assert :ok =
               Shell.redirect(%{
                 "command" => "grep -rn x lib",
                 "network" => true,
                 "reason" => "the search needs a remote index"
               })

      # and the gate then refuses the *reasonless* escalation, as before
      assert :ok = Shell.redirect(%{"command" => "grep -rn x lib", "network" => true})
    end

    test "degenerate inputs are :ok, not crashes" do
      assert :ok = Shell.redirect(%{})
      assert :ok = Shell.redirect(%{"command" => ""})
      assert :ok = Shell.redirect(%{"command" => nil})
      assert :ok = Shell.redirect("grep foo")
      assert :ok = Shell.redirect(nil)
    end

    test "gate answers redirected shell calls with NO keystroke (no interruption)" do
      id = "shell-bl-#{System.unique_integer()}"

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          scope_root: @tmp_root,
          test_mode: true
        )

      log =
        capture_log(fn ->
          :ok =
            Session.debug_gate(id, [
              %{id: "g1", name: "shell", arguments: %{"command" => "grep -rn gate lib/"}}
            ])
        end)

      {:ok, state} = Session.state(id)
      # the point of the feature: no human pause — the call is answered
      # with the steering message in the same round
      refute state.status == :interrupted
      assert state.pending_tool_calls == []

      last = ReqLLM.Context.to_list(state.context) |> List.last()
      assert last.role == :tool
      assert text_of(last) =~ "please use the grep tool"
      assert log =~ "gate: shell command redirected (native tool)"
      assert log =~ "\"g1\""
    end

    test "gate redirects only the redirectable call in a mixed batch" do
      id = "shell-bl-mixed-#{System.unique_integer()}"

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          scope_root: @tmp_root,
          test_mode: true
        )

      log =
        capture_log(fn ->
          :ok =
            Session.debug_gate(id, [
              %{id: "m1", name: "shell", arguments: %{"command" => "grep -rn gate lib/"}},
              %{
                id: "m2",
                name: "write_file",
                arguments: %{"path" => "bl-mixed.txt", "content" => "ok"}
              }
            ])
        end)

      {:ok, state} = Session.state(id)
      # m2 ran (allow class), m1 was answered without a pause
      assert File.read!(Path.join(@tmp_root, "bl-mixed.txt")) == "ok"
      refute state.status == :interrupted

      tool_msgs =
        state.context |> ReqLLM.Context.to_list() |> Enum.filter(&(&1.role == :tool))

      contents = Enum.map_join(tool_msgs, "\n", &text_of/1)
      assert contents =~ "please use the grep tool"
      assert log =~ "gate: shell command redirected (native tool)"
      assert log =~ "\"m1\""
    end

    test "non-redirected shell calls run allow-by-default (ADR 030)" do
      id = "shell-bl-neg-#{System.unique_integer()}"

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          scope_root: @tmp_root,
          test_mode: true
        )

      :ok =
        Session.debug_gate(id, [
          %{id: "n1", name: "shell", arguments: %{"command" => "touch bl-neg-marker"}}
        ])

      {:ok, state} = Session.state(id)
      refute state.status == :interrupted
      assert File.exists?(Path.join(@tmp_root, "bl-neg-marker"))
    end
  end

  defp reject_rejected_shell do
    id = "shell-gate-#{System.unique_integer()}"
    toml = Path.join(@tmp_root, "reject-shell.toml")
    File.write!(toml, "[permissions.shell]\n\"*\" = \"ask\"\n")

    {:ok, _} =
      CodingAgent.Core.Session.Supervisor.start_session(
        id: id,
        scope_root: @tmp_root,
        test_mode: true,
        policy: Permissions.load(nil, toml)
      )

    marker = Path.join(@tmp_root, "never-#{System.unique_integer()}")

    :ok =
      Session.debug_gate(id, [
        %{id: "s2", name: "shell", arguments: %{"command" => "touch #{marker}"}}
      ])

    {:ok, _} = Session.decide(id, [%{id: "s2", decision: :reject}])
    refute File.exists?(marker)

    {:ok, state} = Session.state(id)
    last = ReqLLM.Context.to_list(state.context) |> List.last()
    assert last.role == :tool
    assert text_of(last) =~ "rejected"
  end

  defp text_of(%ReqLLM.Message{content: parts}) when is_list(parts) do
    Enum.map_join(parts, "", fn
      %ReqLLM.Message.ContentPart{text: t} -> t || ""
      _ -> ""
    end)
  end

  defp text_of(%ReqLLM.Message{content: c}) when is_binary(c), do: c
end
