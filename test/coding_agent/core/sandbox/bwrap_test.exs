# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Sandbox.BwrapTest do
  use ExUnit.Case, async: false

  import CodingAgent.SandboxCase

  alias CodingAgent.Core.Sandbox.Bwrap
  alias CodingAgent.Core.Session.Scratch
  alias CodingAgent.Core.Tools.Shell

  @tmp_root System.tmp_dir!() |> Path.join("agent-bwrap-#{System.unique_integer([:positive])}")

  # The shipped notice the sandbox binds over a hidden path. Derived here
  # the same way `Bwrap` derives it (app dir), so the argv test does not
  # hard-code an absolute path.
  defp notice_path do
    Path.join([
      Application.app_dir(:coding_agent),
      "priv",
      "coding-agent",
      "sandbox",
      "README.txt"
    ])
  end

  setup_all do
    File.mkdir_p!(@tmp_root)
    on_exit(fn -> File.rm_rf!(@tmp_root) end)
    :ok
  end

  setup do
    File.rm_rf!(@tmp_root)
    File.mkdir_p!(@tmp_root)
    # NOTE: the argv/3 tests are pure and need no configured sandbox; the
    # integration tests below select Bwrap explicitly via put_sandbox/1
    # (restored on exit, ADR 030).
    {:ok, root: @tmp_root}
  end

  describe "argv/3 (pure)" do
    test "always mounts the root read-only first", %{root: root} do
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root})

      assert Enum.take(argv, 3) == ["--ro-bind", "/", "/"]
      assert triple_in(argv, {"--bind", root, root})
    end

    test "unshares all namespaces and keeps the network off by default", %{root: root} do
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root})

      assert "--unshare-all" in argv
      refute "--share-net" in argv
    end

    test "grants the network only when the profile says so", %{root: root} do
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root, network: true})

      assert "--share-net" in argv
    end

    test "runs as the overflow id and binds a passwd that names the caller's home",
         %{root: root} do
      passwd = Path.join(@tmp_root, "passwd")
      File.write!(passwd, "nobody:x:65534:65534:nobody:/var/lib/nobody:/sbin/nologin\n")

      argv =
        Bwrap.argv(root, {:shell, "echo hi"}, %{
          root: root,
          identity: {:overflow, 65534, 65534, passwd}
        })

      assert sublist?(argv, ["--uid", "65534", "--gid", "65534"])
      assert triple_in(argv, {"--ro-bind", passwd, "/etc/passwd"})
    end

    test "the id flags follow --unshare-all, which is what makes them legal", %{root: root} do
      passwd = Path.join(@tmp_root, "passwd")
      File.write!(passwd, "x\n")

      argv =
        Bwrap.argv(root, {:shell, "echo hi"}, %{
          root: root,
          identity: {:overflow, 65534, 65534, passwd}
        })

      unshare = Enum.find_index(argv, &(&1 == "--unshare-all"))

      assert unshare < Enum.find_index(argv, &(&1 == "--uid"))
      assert unshare < Enum.find_index(argv, &(&1 == "--gid"))
    end

    test "maps the caller's own id when no identity is resolved", %{root: root} do
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root})

      refute "--uid" in argv
      refute "--gid" in argv
      refute triple_in(argv, {"--ro-bind", "/etc/passwd", "/etc/passwd"})
    end

    test "re-binds an existing .git read-only for plain shell", %{root: root} do
      init_git!(root)
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root})
      git = Path.join(root, ".git")

      assert triple_in(argv, {"--ro-bind", git, git})
    end

    test "leaves .git writable when change_vcs is granted", %{root: root} do
      init_git!(root)
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root, change_vcs: true})
      git = Path.join(root, ".git")

      assert triple_in(argv, {"--bind", git, git})
    end

    test "finds .git ABOVE a scope that is a subdirectory (review scope_root)", %{root: root} do
      # A session started in `root/pkg/sub` must still bind the repo's
      # `.git`, or git writes die on the read-only `/` bind (EROFS).
      init_git!(root)
      sub = Path.join(root, "pkg/sub")
      File.mkdir_p!(sub)
      git = Path.join(root, ".git")

      argv = Bwrap.argv(sub, {:shell, "echo hi"}, %{root: sub, change_vcs: true})

      # the git dir (outside the scope) is bound explicitly
      assert triple_in(argv, {"--bind", git, git})
    end

    test "no .git anywhere above leaves no git bind", %{root: root} do
      # `root` is a fresh tmp dir with no repo up to the filesystem root
      # (tmp dirs are not in a work tree) — so no `.git` triple.
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root})

      refute Enum.any?(["--bind", "--ro-bind"], fn flag ->
               argv
               |> Enum.chunk_every(3, 1, :discard)
               |> Enum.any?(fn [f, src, _] -> f == flag and Path.basename(src) == ".git" end)
             end)
    end

    test "binds the scope root read-only when root_ro is set", %{root: root} do
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root, root_ro: true})

      assert triple_in(argv, {"--ro-bind", root, root})
      # and NOT the read-write root bind
      refute triple_in(argv, {"--bind", root, root})
    end

    test "binds the scope root read-write by default", %{root: root} do
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root})

      assert triple_in(argv, {"--bind", root, root})
    end

    test "root_ro keeps .git read-only (and change_vcs cannot widen it)", %{root: root} do
      init_git!(root)
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root, root_ro: true, change_vcs: true})
      git = Path.join(root, ".git")

      assert triple_in(argv, {"--ro-bind", root, root})
      assert triple_in(argv, {"--ro-bind", git, git})
      refute triple_in(argv, {"--bind", git, git})
    end

    test "a git worktree binds its gitdir AND common dir read-write (change_vcs)", %{root: root} do
      # A worktree's `.git` is a gitfile pointing OUTSIDE the scope root;
      # a commit also writes objects/refs in the shared common dir. Both
      # must be bound or git dies on index.lock (found live).
      {wt, common} = init_worktree!(root)
      argv = Bwrap.argv(wt, {:exec, "git", ["commit"]}, %{root: wt, change_vcs: true})

      assert triple_in(
               argv,
               {"--bind", Path.join(common, ".git/worktrees/wt"),
                Path.join(common, ".git/worktrees/wt")}
             )

      assert triple_in(argv, {"--bind", Path.join(common, ".git"), Path.join(common, ".git")})
    end

    test "a git worktree binds its gitdirs read-only for plain shell", %{root: root} do
      {wt, common} = init_worktree!(root)
      argv = Bwrap.argv(wt, {:shell, "git log"}, %{root: wt})

      assert triple_in(
               argv,
               {"--ro-bind", Path.join(common, ".git/worktrees/wt"),
                Path.join(common, ".git/worktrees/wt")}
             )

      assert triple_in(argv, {"--ro-bind", Path.join(common, ".git"), Path.join(common, ".git")})
    end

    test "a hidden path becomes the shipped notice, read-only", %{root: root} do
      dir = Path.join(root, "secret-dir")
      file = Path.join(root, "secret-file")
      File.mkdir_p!(dir)
      File.write!(file, "secret")

      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root, hide: [dir, file]})

      notice = notice_path()

      # A directory gets the notice DIRECTORY (the README sits inside it),
      # a file gets the notice file itself. Both are `--ro-bind`: a hidden
      # path is present and says so, and is not writable.
      assert triple_in(argv, {"--ro-bind", Path.dirname(notice), dir})
      assert triple_in(argv, {"--ro-bind", notice, file})
    end

    test "sets resource caps in the shell prelude", %{root: root} do
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root})
      command = List.last(argv)

      assert command =~ "ulimit -u 512"
      assert command =~ "ulimit -f 4194304"
      assert command =~ "ulimit -t 1800"
      assert command =~ "echo hi"
    end

    test "mounts configured rw paths that exist, skips missing ones", %{root: root} do
      cache = Path.join(root, "cache")
      File.mkdir_p!(cache)
      missing = Path.join(root, "nope")

      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root, rw: [cache, missing]})

      assert triple_in(argv, {"--bind", cache, cache})
      refute triple_in(argv, {"--bind", missing, missing})
    end

    test "mounts configured ro paths that exist", %{root: root} do
      ro = Path.join(root, "readonly")
      File.mkdir_p!(ro)

      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root, ro: [ro]})

      assert triple_in(argv, {"--ro-bind", ro, ro})
    end

    test "scratch tmpfs comes before the scope bind so a scope under /tmp survives", %{root: root} do
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root})

      tmpfs_at = Enum.find_index(argv, &(&1 == "/tmp"))
      bind_at = Enum.find_index(argv, &(&1 == root))

      assert tmpfs_at < bind_at
    end

    test "no session scratch keeps the per-call tmpfs (behaviour unchanged)", %{root: root} do
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root, scratch: nil})

      assert triple_in(argv, {"--tmpfs", "/tmp"})
      assert Enum.member?(argv, "--size")
      refute triple_in(argv, {"--bind", "/tmp", "/tmp"})
    end

    test "a session scratch is bound over /tmp instead of the tmpfs", %{root: root} do
      scratch = Path.join(root, "scratch")
      File.mkdir_p!(scratch)
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root, scratch: scratch})

      assert triple_in(argv, {"--bind", scratch, "/tmp"})
      refute triple_in(argv, {"--tmpfs", "/tmp"})
      refute Enum.member?(argv, "--size")
    end

    test "TMPDIR is set by --setenv, not by the prelude", %{root: root} do
      argv = Bwrap.argv(root, {:shell, "echo hi"}, %{root: root})

      assert setenv(argv, "TMPDIR") == "/tmp"
      refute List.last(argv) =~ "TMPDIR"
    end

    test "wrap/2 creates the session scratch lazily", %{root: root} do
      scratch = Path.join(root, "lazy-scratch")
      refute File.dir?(scratch)

      assert {:ok, _exe, _argv} = Bwrap.wrap({:shell, "true"}, %{root: root, scratch: scratch})
      assert File.dir?(scratch)
      assert File.stat!(scratch).mode |> Bitwise.band(0o777) == 0o700
    end

    test "refuses a missing scope root" do
      missing = Path.join(@tmp_root, "does-not-exist")

      assert {:error, {:no_sandbox_root, _}} = Bwrap.wrap("echo hi", %{root: missing})
    end
  end

  describe "availability" do
    test "id is :bwrap" do
      assert Bwrap.id() == :bwrap
    end

    test "probe is a boolean and is memoised" do
      first = Bwrap.probe()
      assert is_boolean(first)
      assert Bwrap.probe() == first
    end
  end

  describe "integration (real bwrap)" do
    setup do
      # bwrap is a hard dependency (ADR 030/046) and test_helper.exs
      # refuses to start the suite without it, so there is nothing to skip
      # here (review P13).
      :ok
    end

    test "runs a command confined and sees the scope root", %{root: root} do
      put_sandbox(Bwrap)
      tool = Shell.tool(%{root: root})

      assert {:ok, out} = ReqLLM.Tool.execute(tool, %{"command" => "pwd"})
      assert out =~ root
    end

    test "writes reach the real tree, commits do not", %{root: root} do
      init_git!(root)
      File.write!(Path.join(root, "app.txt"), "v1\n")
      git!(root, ~w(add app.txt))
      git!(root, ~w(commit -m init))

      put_sandbox(Bwrap)
      tool = Shell.tool(%{root: root})

      assert {:ok, out} =
               ReqLLM.Tool.execute(tool, %{
                 "command" => "echo v2 > app.txt && git commit -am x"
               })

      assert out =~ "Read-only file system"
      # P5, fourth path: the failure now names the missing grant and the
      # tool that has it, instead of leaving the model to deduce EROFS.
      assert out =~ "note: a write hit a read-only path"
      assert out =~ "without the SHELL tool's `change_vcs` option"
      assert out =~ "use the `git` tool"
      # N115: the standing sentence, in real output — no grant widens the
      # filesystem, so the note must not read as "get the flag and write".
      assert out =~ "not writable by any grant"
      assert File.read!(Path.join(root, "app.txt")) == "v2\n"
    end

    test "a read-only agent's EROFS note names the policy, not a missing flag",
         %{
           root: root
         } do
      put_sandbox(Bwrap)
      tool = Shell.tool(%{root: root, shell_mode: :ro})

      assert {:ok, out} = ReqLLM.Tool.execute(tool, %{"command" => "echo x > blocked.txt"})
      assert out =~ "Read-only file system"
      assert out =~ "bound read-only (shell_mode: :ro)"
      # `change_vcs` cannot re-open a read-only root, so the note must not
      # send the agent after a lever it does not have.
      refute out =~ "change_vcs"
      refute File.exists?(Path.join(root, "blocked.txt"))
    end

    test "a failure that is not EROFS gets no note", %{root: root} do
      put_sandbox(Bwrap)
      tool = Shell.tool(%{root: root})

      assert {:ok, out} = ReqLLM.Tool.execute(tool, %{"command" => "ls no-such-file"})
      assert out =~ "exit"
      refute out =~ "note: a write hit a read-only path"
    end

    test "root and .git cannot be deleted", %{root: root} do
      init_git!(root)
      put_sandbox(Bwrap)
      tool = Shell.tool(%{root: root})

      assert {:ok, _out} = ReqLLM.Tool.execute(tool, %{"command" => "rm -rf .git"})
      assert File.dir?(Path.join(root, ".git"))
    end

    test "the git tool commits under bwrap (change_vcs profile)", %{root: root} do
      init_git!(root)
      File.write!(Path.join(root, "app.txt"), "v1\n")

      put_sandbox(Bwrap)
      tool = CodingAgent.Core.Tools.Git.tool(%{root: root})

      assert {:ok, out} =
               ReqLLM.Tool.execute(tool, %{
                 "args" => ["add", "app.txt"]
               })

      assert out =~ "exit 0"

      assert {:ok, out} =
               ReqLLM.Tool.execute(tool, %{
                 "args" => ["commit", "-m", "by git tool"]
               })

      assert out =~ "exit 0"
      {log, 0} = System.cmd("git", ~w(log --oneline), cd: root, stderr_to_stdout: true)
      assert log =~ "by git tool"
    end

    test "/tmp persists across separate calls when a session scope is present",
         %{root: root} do
      put_sandbox(Bwrap)
      session_id = "bwrap-scratch-#{System.unique_integer([:positive])}"
      scope = %{root: root, session_id: session_id}
      scratch = Scratch.path(session_id)
      on_exit(fn -> Scratch.remove(scratch) end)

      tool = Shell.tool(scope)

      # call 1 writes, call 2 (a fresh namespace) reads
      assert {:ok, _} = ReqLLM.Tool.execute(tool, %{"command" => "echo persisted > /tmp/x"})

      assert {:ok, out} = ReqLLM.Tool.execute(tool, %{"command" => "cat /tmp/x"})
      assert out =~ "persisted"

      # and TMPDIR agrees with the hardcoded /tmp
      assert {:ok, out} =
               ReqLLM.Tool.execute(tool, %{"command" => "echo v > $TMPDIR/y; cat /tmp/y"})

      assert out =~ "v"
    end

    test "the host's shared /tmp is not visible inside the sandbox", %{root: root} do
      put_sandbox(Bwrap)
      host_marker = Path.join(Scratch.base_dir(), "host-only-#{System.unique_integer()}")
      File.mkdir_p!(Scratch.base_dir())
      File.write!(host_marker, "secret")
      on_exit(fn -> File.rm(host_marker) end)

      tool = Shell.tool(%{root: root, session_id: "isolated"})
      on_exit(fn -> Scratch.remove(Scratch.path("isolated")) end)

      assert {:ok, out} = ReqLLM.Tool.execute(tool, %{"command" => "ls /tmp"})
      refute out =~ "host-only-"
    end

    test "a spilled output is readable at the announced path (N99)", %{root: root} do
      put_sandbox(Bwrap)
      session_id = "bwrap-spill-#{System.unique_integer([:positive])}"
      on_exit(fn -> Scratch.remove(Scratch.path(session_id)) end)

      tool = Shell.tool(%{root: root, session_id: session_id})

      # 300 KiB > Exec's 256 KiB cap, so the overflow spills
      assert {:ok, out} =
               ReqLLM.Tool.execute(tool, %{"command" => "yes xx | head -c 300000"})

      assert [path] = Regex.run(~r/full output at ([^\s]+)/, out, capture: :all_but_first)

      # bwrap binds the scratch over /tmp, so the announced path is the
      # /tmp one — and a CONFINED `tail` opens it, which is the only
      # assertion that matters: the model is told to read this path.
      assert String.starts_with?(path, "/tmp/spill/shell-")
      assert {:ok, tail} = ReqLLM.Tool.execute(tool, %{"command" => "tail -c 40 #{path}"})
      assert tail =~ "xx"
    end

    test "the git tool commits inside a linked worktree (change_vcs binds both gitdirs)",
         %{root: root} do
      {wt, _repo} = init_worktree!(root)
      File.write!(Path.join(wt, "b.txt"), "b\n")

      put_sandbox(Bwrap)
      tool = CodingAgent.Core.Tools.Git.tool(%{root: wt})

      assert {:ok, out} = ReqLLM.Tool.execute(tool, %{"args" => ["add", "b.txt"]})
      assert out =~ "exit 0"

      assert {:ok, out} = ReqLLM.Tool.execute(tool, %{"args" => ["commit", "-m", "wt commit"]})
      assert out =~ "exit 0"

      {log, 0} = System.cmd("git", ~w(log --oneline), cd: wt, stderr_to_stdout: true)
      assert log =~ "wt commit"
    end

    test "git argv is not re-parsed by a shell inside the sandbox", %{root: root} do
      init_git!(root)
      marker = Path.join(root, "injected-#{System.unique_integer()}")
      put_sandbox(Bwrap)
      tool = CodingAgent.Core.Tools.Git.tool(%{root: root})

      assert {:ok, _out} =
               ReqLLM.Tool.execute(tool, %{
                 "args" => ["log", "--oneline", "; touch #{marker}"]
               })

      refute File.exists?(marker)
    end
  end

  defp triple_in(argv, triple), do: sublist?(argv, Tuple.to_list(triple))

  defp setenv(argv, key) do
    case Enum.find_index(argv, &(&1 == key)) do
      nil -> nil
      i -> Enum.at(argv, i + 1)
    end
  end

  defp sublist?(_list, []), do: true
  defp sublist?([], _), do: false

  defp sublist?([h | t], [h | t2]), do: sublist?(t, t2)

  defp sublist?([_ | t], needle), do: sublist?(t, needle)

  defp init_git!(root) do
    git!(root, ~w(init -q -b main))
    git!(root, ~w(config user.email test@example.com))
    git!(root, ~w(config user.name test))
  end

  # A repo plus a linked worktree at `<root>/wt`. Its `.git` is a gitfile
  # pointing at `<repo>/.git/worktrees/wt`, and the shared object/ref
  # store lives in `<repo>/.git`. Returns {worktree_dir, repo_dir}.
  defp init_worktree!(root) do
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    init_git!(repo)
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -m init))

    wt = Path.join(root, "wt")

    {_, 0} =
      System.cmd("git", ["worktree", "add", "-b", "feature", wt],
        cd: repo,
        stderr_to_stdout: true
      )

    {wt, repo}
  end

  defp git!(root, args) do
    {_, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
  end
end
