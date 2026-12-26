# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.WorkspaceMultiTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Config, Permissions, ProjectMemory, Workspace}
  alias CodingAgent.Core.Sandbox.{Bwrap, Mounts}
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.{Gate, State}
  alias CodingAgent.Core.Tools
  alias CodingAgent.Core.Workspace.Sandbox, as: MemberSandbox

  defp root!(name), do: CodingAgent.TestScope.root!(name)

  defp workspace_fixture(name, opts \\ []) do
    ws_root = root!(name)
    ws_root = CodingAgent.TestScope.declare_window!(ws_root)

    a_root = Path.join(ws_root, "alpha")
    b_root = Path.join(ws_root, "beta")
    File.mkdir_p!(Path.join(a_root, "lib"))
    File.mkdir_p!(Path.join(b_root, "lib"))

    File.write!(Path.join(a_root, "lib/shared.txt"), "ALPHA\n")
    File.write!(Path.join(b_root, "lib/shared.txt"), "BETA\n")

    workspace =
      Workspace.new(
        name: "demo@topic",
        project: "demo",
        topic: "topic",
        root: ws_root,
        labels: ["test"]
      )

    a =
      MemberSandbox.from_root(a_root,
        id: "repo-a",
        repo: "alpha",
        member: "alpha",
        name: "alpha",
        ownership: Keyword.get(opts, :ownership_a, "owned"),
        role: Keyword.get(opts, :role_a)
      )

    b =
      MemberSandbox.from_root(b_root,
        id: "repo-b",
        repo: "beta",
        member: "beta",
        name: "beta",
        ownership: Keyword.get(opts, :ownership_b, "owned"),
        role: Keyword.get(opts, :role_b)
      )

    %{workspace: workspace, a: a, b: b, ws_root: ws_root, a_root: a_root, b_root: b_root}
  end

  defp scope_for(%{workspace: workspace, a: a, b: b, ws_root: ws_root}) do
    %{
      root: a.root,
      workspace_root: ws_root,
      workspace: workspace,
      sandboxes: [a, b],
      mounts: Mounts.empty(),
      session_id: "multi-tool-session",
      shell_mode: :rw
    }
  end

  defp call(id, name, args), do: %{id: id, name: name, arguments: args}

  defp tool(tools, name), do: Enum.find(tools, &(&1.name == name))

  defp triple_in?(argv, {flag, src, dest}) do
    argv
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.any?(fn [f, s, d] -> f == flag and s == src and d == dest end)
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  describe "sandbox-bound tools take an explicit repo" do
    test "missing or unknown repo is an error with the sandbox list; valid repos are isolated" do
      fx = workspace_fixture("multi-tools")
      scope = scope_for(fx)
      tools = Tools.all(scope)
      read = tool(tools, "read_file")
      write = tool(tools, "write_file")
      shell = tool(tools, "shell")

      assert read.parameter_schema[:repo][:required] == true

      {:error, missing} = Tools.resolve_repo(scope, %{"path" => "lib/shared.txt"})
      assert missing =~ "missing `repo`"
      assert missing =~ "alpha"
      assert missing =~ "beta"

      assert {:error, validation} = ReqLLM.Tool.execute(read, %{"path" => "lib/shared.txt"})
      assert Exception.message(validation) =~ "repo"

      {:error, unknown} =
        ReqLLM.Tool.execute(read, %{"repo" => "nope", "path" => "lib/shared.txt"})

      assert unknown =~ "unknown repo"
      assert unknown =~ "alpha"
      assert unknown =~ "beta"

      {:ok, "ALPHA\n"} =
        ReqLLM.Tool.execute(read, %{"repo" => "alpha", "path" => "lib/shared.txt"})

      {:ok, "BETA\n"} =
        ReqLLM.Tool.execute(read, %{"repo" => "beta", "path" => "lib/shared.txt"})

      {:ok, _} =
        ReqLLM.Tool.execute(write, %{
          "repo" => "alpha",
          "path" => "lib/shared.txt",
          "content" => "CHANGED\n"
        })

      assert File.read!(Path.join(fx.a_root, "lib/shared.txt")) == "CHANGED\n"
      assert File.read!(Path.join(fx.b_root, "lib/shared.txt")) == "BETA\n"

      {:ok, pwd} =
        ReqLLM.Tool.execute(shell, %{"repo" => "beta", "command" => "pwd"})

      assert pwd =~ Path.expand(fx.b_root)

      assert {:error, shell_validation} =
               ReqLLM.Tool.execute(shell, %{"command" => "pwd"})

      assert Exception.message(shell_validation) =~ "repo"

      {:error, shell_missing} = Tools.resolve_repo(scope, %{"command" => "pwd"})
      assert shell_missing =~ "missing `repo`"
    end

    test "per-sandbox config, permissions and AGENTS.md layers merge restrictively" do
      fx = workspace_fixture("multi-config")

      File.mkdir_p!(Path.join(fx.ws_root, ".coding-agent"))
      File.mkdir_p!(Path.join(fx.a_root, ".coding-agent"))

      File.write!(Path.join(fx.ws_root, ".coding-agent/config.toml"), ~s(model = "p:workspace"\n))
      File.write!(Path.join(fx.a_root, ".coding-agent/config.toml"), ~s(model = "p:alpha"\n))

      File.write!(Path.join(fx.ws_root, ".coding-agent/permissions.toml"), """
      [permissions.read_file]
      "secret/**" = "deny"
      """)

      File.write!(Path.join(fx.a_root, ".coding-agent/permissions.toml"), """
      [permissions.write_file]
      "**" = "deny"
      """)

      File.write!(Path.join(fx.ws_root, "AGENTS.md"), "WORKSPACE-RULE\n")
      File.write!(Path.join(fx.a_root, "AGENTS.md"), "ALPHA-RULE\n")
      File.write!(Path.join(fx.b_root, "AGENTS.md"), "BETA-RULE\n")

      assert Config.snapshot(fx.workspace, fx.a).config["model"] == "p:alpha"
      assert Config.snapshot(fx.workspace, fx.b).config["model"] == "p:workspace"

      alpha = Config.snapshot(fx.workspace, fx.a).permissions
      beta = Config.snapshot(fx.workspace, fx.b).permissions

      assert Permissions.effective(alpha, "read_file", "secret/key", fallback: :allow) == :deny
      assert Permissions.effective(beta, "read_file", "secret/key", fallback: :allow) == :deny
      assert Permissions.effective(alpha, "write_file", "lib/x.ex", fallback: :allow) == :deny
      assert Permissions.effective(beta, "write_file", "lib/x.ex", fallback: :allow) == :allow

      memory = ProjectMemory.load(fx.workspace, [fx.a, fx.b])
      assert memory =~ "WORKSPACE-RULE"
      assert memory =~ "ALPHA-RULE"
      assert memory =~ "BETA-RULE"
    end
  end

  describe "multi-sandbox session" do
    test "writes the workspace/sandbox list into the prompt and keeps per-sandbox policy" do
      fx = workspace_fixture("multi-session")

      File.mkdir_p!(Path.join(fx.ws_root, ".coding-agent"))

      File.write!(Path.join(fx.ws_root, ".coding-agent/permissions.toml"), """
      [permissions.read_file]
      "secret/**" = "deny"
      """)

      File.mkdir_p!(Path.join(fx.a_root, ".coding-agent"))

      File.write!(Path.join(fx.a_root, ".coding-agent/permissions.toml"), """
      [permissions.write_file]
      "**" = "deny"
      """)

      File.write!(Path.join(fx.ws_root, "AGENTS.md"), "WORKSPACE-RULE\n")
      File.write!(Path.join(fx.a_root, "AGENTS.md"), "ALPHA-RULE\n")

      id = "multi-session-#{System.unique_integer([:positive])}"

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: fx.workspace,
          sandboxes: [fx.a, fx.b],
          model: "ollama:test-model",
          test_mode: true
        )

      on_exit(fn -> Session.stop(id) end)

      {:ok, state} = Session.state(id)

      assert [%MemberSandbox{id: "repo-a"}, %MemberSandbox{id: "repo-b"}] = State.sandboxes(state)
      assert State.workspace(state).name == "demo@topic"

      alpha = State.sandbox(state, "alpha")
      beta = State.sandbox(state, "beta")

      assert alpha.profile.workspace_root == fx.ws_root
      assert alpha.profile.shell_mode == :rw

      assert Permissions.effective(alpha.policy, "read_file", "secret/x", fallback: :allow) ==
               :deny

      assert Permissions.effective(alpha.policy, "write_file", "x", fallback: :allow) == :deny
      assert Permissions.effective(beta.policy, "write_file", "x", fallback: :allow) == :allow
      assert alpha.base_policy
      assert beta.base_policy

      :ok = CodingAgent.Core.Session.Store.save(state)
      assert {:ok, loaded} = CodingAgent.Core.Session.Store.load(id)

      assert Permissions.effective(
               State.sandbox(loaded, "alpha").policy,
               "write_file",
               "x",
               fallback: :allow
             ) == :deny

      assert Permissions.effective(
               State.sandbox(loaded, "beta").policy,
               "write_file",
               "x",
               fallback: :allow
             ) == :allow

      [system | _] = ReqLLM.Context.to_list(state.context)
      prompt = Enum.map_join(system.content, "", &(&1.text || ""))

      assert prompt =~ "# Workspace and sandboxes"
      assert prompt =~ "requires an explicit `repo`"
      assert prompt =~ "repo: alpha"
      assert prompt =~ "repo: beta"
      assert prompt =~ "path: #{Path.expand(fx.a_root)}"
      assert prompt =~ "ownership: owned"
      assert prompt =~ "policy:"
      assert prompt =~ "WORKSPACE-RULE"
      assert prompt =~ "ALPHA-RULE"
    end

    test "workspace config reaches runtime knobs, compaction agent and subagent model" do
      fx = workspace_fixture("multi-runtime-config")

      File.mkdir_p!(Path.join(fx.ws_root, ".coding-agent/agents"))

      File.write!(Path.join(fx.ws_root, ".coding-agent/config.toml"), """
      context_window = 400000
      checkpoint_depth = 2
      provider_receive_timeout_ms = 7000
      provider_retries = 4
      provider_retry_delay_ms = 250
      subagent_concurrency = 5
      subagent_model = "ollama:workspace-cheap"
      """)

      File.write!(
        Path.join(fx.ws_root, ".coding-agent/agents/explorer.md"),
        "---\nname: explorer\ndescription: test subagent\nmode: subagent\n---\nExplore.\n"
      )

      File.write!(
        Path.join(fx.ws_root, ".coding-agent/agents/compaction.md"),
        "---\nname: compaction\ndescription: workspace summarizer\nmode: internal\n" <>
          "model: ollama:workspace-compact\n---\nSummarize.\n"
      )

      id = "multi-runtime-config-#{System.unique_integer([:positive])}"

      child_runner = fn state ->
        state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
        {state, {:ok, state}}
      end

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: fx.workspace,
          sandboxes: [fx.a, fx.b],
          model: "openai:gpt-4o",
          test_mode: true,
          interactive: true,
          subagent_runner: child_runner
        )

      on_exit(fn -> Session.stop(id) end)

      {:ok, state} = Session.state(id)
      assert state.context_window == 400_000
      assert State.sandbox(state, "alpha").profile.checkpoint_depth == 2

      assert Session.debug_runtime_config(state) == %{
               provider_retries: 4,
               provider_retry_delay_ms: 250,
               subagent_concurrency: 5,
               checkpoint_depth: 2
             }

      assert {:ok, _input, opts, _context} = Session.wire_request(state)
      assert opts[:receive_timeout] == 7_000

      assert CodingAgent.Core.Session.Compactor.compaction_agent(state).model ==
               "ollama:workspace-compact"

      :ok = Session.subscribe(id)

      task_call = %{
        id: "task-1",
        name: "task",
        arguments: %{
          "description" => "d",
          "prompt" => "go",
          "subagent_type" => "explorer"
        }
      }

      :ok = Session.debug_gate(id, [task_call])

      assert_receive {:agent, ^id, {:subagent_started, _child_id, "explorer", model}}, 2_000
      assert model == "ollama:workspace-cheap"
    end

    test "a local sandbox id alongside another sandbox keeps separate scratch dirs" do
      fx = workspace_fixture("multi-local-scratch")

      local =
        MemberSandbox.from_root(fx.a_root,
          id: "local",
          repo: "alpha",
          member: "alpha",
          name: "alpha"
        )

      id = "multi-local-scratch-#{System.unique_integer([:positive])}"

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: fx.workspace,
          sandboxes: [local, fx.b],
          model: "ollama:test-model",
          test_mode: true
        )

      on_exit(fn -> Session.stop(id) end)

      {:ok, state} = Session.state(id)
      local_sandbox = State.sandbox(state, "local")
      beta = State.sandbox(state, "beta")

      assert local_sandbox.scratch == Session.Scratch.path(id, "local")
      assert local_sandbox.scratch != Session.Scratch.path(id)
      assert beta.scratch == Session.Scratch.path(id, "repo-b")
      refute String.starts_with?(beta.scratch, local_sandbox.scratch <> "/")

      scope = CodingAgent.Core.Session.ToolRunner.scope_for_sandbox(state, local_sandbox)
      assert Session.Scratch.from_scope(scope) == local_sandbox.scratch
    end

    test "undo with an unknown repo reports unknown_sandbox" do
      fx = workspace_fixture("multi-undo-unknown")
      id = "multi-undo-unknown-#{System.unique_integer([:positive])}"

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: fx.workspace,
          sandboxes: [fx.a, fx.b],
          model: "ollama:test-model",
          test_mode: true
        )

      on_exit(fn -> Session.stop(id) end)

      assert {:error, {:unknown_sandbox, "nope"}} = Session.undo(id, repo: "nope")
      assert {:error, :nothing_to_undo} = Session.undo(id, repo: "alpha")
    end

    test "workspace config, memory, listing and export use the workspace root" do
      fx = workspace_fixture("multi-workspace-root")
      File.mkdir_p!(Path.join(fx.ws_root, ".coding-agent"))

      File.write!(Path.join(fx.ws_root, ".coding-agent/config.toml"), "context_window = 400000\n")

      File.write!(Path.join(fx.ws_root, "AGENTS.md"), "WS-AGENTS\n")

      id = "multi-workspace-root-#{System.unique_integer([:positive])}"

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: fx.workspace,
          sandboxes: [fx.a, fx.b],
          test_mode: true
        )

      on_exit(fn -> Session.stop(id) end)

      {:ok, state} = Session.state(id)

      assert state.context_window == 400_000
      assert State.workspace_root(state) == Path.expand(fx.ws_root)
      assert State.root(state) == Path.expand(fx.a_root)

      [system | _] = ReqLLM.Context.to_list(state.context)
      prompt = Enum.map_join(system.content, "", &(&1.text || ""))
      assert prompt =~ "Workspace root: #{Path.expand(fx.ws_root)}"
      assert prompt =~ "WS-AGENTS"

      :ok = CodingAgent.Core.Session.Store.save(state)

      assert Enum.any?(CodingAgent.Core.Session.Store.list_in(fx.workspace), &(&1.id == id))
      assert CodingAgent.Core.Session.Store.list_in(fx.a) == []
      assert {:ok, export} = CodingAgent.Core.Session.Export.data(id)
      assert export.workspace_root == Path.expand(fx.ws_root)
    end

    test "gate resolves the explicit repo and refuses invalid targets with the sandbox list" do
      fx = workspace_fixture("multi-gate", ownership_b: "borrowed")
      id = "multi-gate-#{System.unique_integer([:positive])}"

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: fx.workspace,
          sandboxes: [fx.a, fx.b],
          model: "ollama:test-model",
          test_mode: true,
          interactive: true
        )

      on_exit(fn -> Session.stop(id) end)

      {:ok, state} = Session.state(id)

      assert State.sandbox(state, "beta").profile.shell_mode == :ro

      plan =
        Gate.classify_round("s", state, [
          call("missing", "write_file", %{"path" => "x", "content" => "1"}),
          call("unknown", "read_file", %{"repo" => "nope", "path" => "x"}),
          call("owned-write", "write_file", %{
            "repo" => "alpha",
            "path" => "x",
            "content" => "1"
          }),
          call("borrowed-write", "write_file", %{
            "repo" => "beta",
            "path" => "x",
            "content" => "1"
          }),
          call("owned-git-write", "git", %{
            "repo" => "alpha",
            "args" => ["commit", "-am", "x"]
          }),
          call("owned-git-read", "git", %{
            "repo" => "alpha",
            "args" => ["status"]
          }),
          call("borrowed-git-write", "git", %{
            "repo" => "beta",
            "args" => ["commit", "-am", "x"]
          }),
          call("borrowed-shell", "shell", %{"repo" => "beta", "command" => "ls"})
        ])

      assert Enum.map(plan.invalid, & &1.id) |> Enum.sort() == ["missing", "unknown"]
      assert plan.target_errors["missing"] =~ "alpha"
      assert plan.target_errors["missing"] =~ "beta"
      assert plan.target_errors["unknown"] =~ "unknown repo"

      # A git WRITE operation on an owned, writable sandbox does not ask
      # (ADR 015's gate rule); the borrowed sandbox still refuses it below.
      assert Enum.map(plan.auto, & &1.id) |> Enum.sort() == [
               "borrowed-shell",
               "owned-git-read",
               "owned-git-write",
               "owned-write"
             ]

      assert plan.pending == []

      assert Enum.map(plan.denied, & &1.id) |> Enum.sort() == [
               "borrowed-git-write",
               "borrowed-write"
             ]

      # The execution path gives the model the same list on a missing repo.
      :ok = Session.debug_gate(id, [call("bad", "read_file", %{"path" => "x"})])
      {:ok, after_gate} = Session.state(id)

      tool_text =
        after_gate.context
        |> ReqLLM.Context.to_list()
        |> List.last()
        |> then(fn msg -> Enum.map_join(msg.content, "", &(&1.text || "")) end)

      assert tool_text =~ "missing `repo`"
      assert tool_text =~ "alpha"
      assert tool_text =~ "beta"
    end
  end

  describe "bwrap workspace isolation" do
    test "binds the workspace root read-only and only the target sandbox writable" do
      fx = workspace_fixture("multi-bwrap")

      File.mkdir_p!(Path.join(fx.a_root, ".git"))
      File.mkdir_p!(Path.join(fx.b_root, ".git"))

      argv =
        Bwrap.argv(fx.a_root, {:shell, "echo hi"}, %{
          root: fx.a_root,
          workspace_root: fx.ws_root
        })

      assert triple_in?(argv, {"--ro-bind", fx.ws_root, fx.ws_root})
      assert triple_in?(argv, {"--bind", fx.a_root, fx.a_root})

      assert triple_in?(
               argv,
               {"--ro-bind", Path.join(fx.a_root, ".git"), Path.join(fx.a_root, ".git")}
             )

      refute triple_in?(argv, {"--bind", fx.b_root, fx.b_root})

      refute triple_in?(
               argv,
               {"--bind", Path.join(fx.b_root, ".git"), Path.join(fx.b_root, ".git")}
             )

      argv_vcs =
        Bwrap.argv(fx.a_root, {:exec, "git", ["commit"]}, %{
          root: fx.a_root,
          workspace_root: fx.ws_root,
          change_vcs: true
        })

      assert triple_in?(
               argv_vcs,
               {"--bind", Path.join(fx.a_root, ".git"), Path.join(fx.a_root, ".git")}
             )

      refute triple_in?(
               argv_vcs,
               {"--bind", Path.join(fx.b_root, ".git"), Path.join(fx.b_root, ".git")}
             )

      argv_ro =
        Bwrap.argv(fx.a_root, {:shell, "git log"}, %{
          root: fx.a_root,
          workspace_root: fx.ws_root,
          root_ro: true,
          change_vcs: true
        })

      assert triple_in?(argv_ro, {"--ro-bind", fx.a_root, fx.a_root})
      refute triple_in?(argv_ro, {"--bind", fx.a_root, fx.a_root})

      assert triple_in?(
               argv_ro,
               {"--ro-bind", Path.join(fx.a_root, ".git"), Path.join(fx.a_root, ".git")}
             )

      refute triple_in?(
               argv_ro,
               {"--bind", Path.join(fx.a_root, ".git"), Path.join(fx.a_root, ".git")}
             )
    end

    test "hides the Gitspace data/config paths from a sandbox profile" do
      data = root!("gitspace-data")
      File.write!(Path.join(data, "secret.txt"), "not for agents\n")
      old_data = System.get_env("GITSPACE_DATA")
      System.put_env("GITSPACE_DATA", data)

      on_exit(fn ->
        if old_data,
          do: System.put_env("GITSPACE_DATA", old_data),
          else: System.delete_env("GITSPACE_DATA")
      end)

      hidden = CodingAgent.Core.Sandbox.hidden_paths(%{hide: []})
      assert Path.expand(data) in hidden
    end

    test "real bwrap hides the Gitspace data directory" do
      previous = Application.get_env(:coding_agent, :sandbox)
      Application.put_env(:coding_agent, :sandbox, Bwrap)
      old_data = System.get_env("GITSPACE_DATA")
      data = root!("gitspace-hidden")
      File.write!(Path.join(data, "secret.txt"), "gitspace-secret\n")
      System.put_env("GITSPACE_DATA", data)

      on_exit(fn ->
        Application.put_env(:coding_agent, :sandbox, previous)

        if old_data,
          do: System.put_env("GITSPACE_DATA", old_data),
          else: System.delete_env("GITSPACE_DATA")
      end)

      repo = root!("gitspace-hidden-repo")
      profile = CodingAgent.Core.Tools.Shell.profile(%{root: repo, mounts: Mounts.empty()}, %{})

      {:ok, out, code} =
        CodingAgent.Core.Exec.run(
          {:shell, "cat #{Path.join(data, "secret.txt")}"},
          repo,
          15,
          profile
        )

      assert code != 0
      refute out =~ "gitspace-secret"
    end

    test "real bwrap cannot write the sibling sandbox or workspace root" do
      previous = Application.get_env(:coding_agent, :sandbox)
      Application.put_env(:coding_agent, :sandbox, Bwrap)
      on_exit(fn -> Application.put_env(:coding_agent, :sandbox, previous) end)

      fx = workspace_fixture("multi-bwrap-live")
      ws_file = Path.join(fx.ws_root, "workspace.txt")
      File.write!(ws_file, "workspace\n")

      profile =
        CodingAgent.Core.Tools.Shell.profile(
          %{
            root: fx.a_root,
            workspace_root: fx.ws_root,
            shell_mode: :rw,
            mounts: Mounts.empty()
          },
          %{}
        )

      run = fn cmd ->
        CodingAgent.Core.Exec.run({:shell, cmd}, fx.a_root, 15, profile)
      end

      {:ok, out, 0} = run.("cat #{ws_file}")
      assert out =~ "workspace"

      {:ok, _out, code} = run.("echo x > #{Path.join(fx.b_root, "evil.txt")}")
      assert code != 0
      refute File.exists?(Path.join(fx.b_root, "evil.txt"))

      {:ok, _out, code} = run.("echo x > #{ws_file}")
      assert code != 0

      {:ok, _out, 0} = run.("echo ok > target.txt")
      assert File.read!(Path.join(fx.a_root, "target.txt")) == "ok\n"
    end
  end

  describe "multi-sandbox lazy checkpoints and undo" do
    test "git reads do not create lazy checkpoints while shell stays conservative" do
      fx = workspace_fixture("multi-git-read-checkpoint")

      for root <- [fx.a_root, fx.b_root] do
        git!(root, ["init", "-q", "-b", "main"])
        git!(root, ["config", "user.email", "t@example.com"])
        git!(root, ["config", "user.name", "T"])
        File.write!(Path.join(root, "file.txt"), "before\n")
        git!(root, ["add", "-A"])
        git!(root, ["commit", "-qm", "init"])
      end

      id = "multi-git-read-#{System.unique_integer([:positive])}"

      runner = fn state ->
        {state, _results} =
          Session.debug_execute_tools(state, [
            call("g1", "git", %{"repo" => "alpha", "args" => ["status"]}),
            call("s1", "shell", %{"repo" => "beta", "command" => "ls"})
          ])

        state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
        {state, {:ok, state}}
      end

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: fx.workspace,
          sandboxes: [fx.a, fx.b],
          model: "openai:gpt-4o",
          test_mode: false,
          turn_runner: runner
        )

      on_exit(fn -> Session.stop(id) end)

      {:ok, _} = Session.run(id, "check status")
      {:ok, state} = Session.state(id)

      assert State.sandbox(state, "alpha").checkpoints == []
      assert length(State.sandbox(state, "beta").checkpoints) == 1
    end

    test "snapshots only the sandbox a turn mutates and undoes it per repo" do
      fx = workspace_fixture("multi-checkpoint")

      for root <- [fx.a_root, fx.b_root] do
        git!(root, ["init", "-q", "-b", "main"])
        git!(root, ["config", "user.email", "t@example.com"])
        git!(root, ["config", "user.name", "T"])
        File.write!(Path.join(root, "file.txt"), "before\n")
        git!(root, ["add", "-A"])
        git!(root, ["commit", "-qm", "init"])
      end

      id = "multi-cp-#{System.unique_integer([:positive])}"

      runner = fn state ->
        {state, _results} =
          Session.debug_execute_tools(state, [
            call("w1", "write_file", %{
              "repo" => "alpha",
              "path" => "file.txt",
              "content" => "after\n"
            })
          ])

        state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
        {state, {:ok, state}}
      end

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: fx.workspace,
          sandboxes: [fx.a, fx.b],
          model: "openai:gpt-4o",
          test_mode: false,
          turn_runner: runner
        )

      on_exit(fn -> Session.stop(id) end)

      {:ok, _} = Session.run(id, "edit alpha")
      {:ok, state} = Session.state(id)

      assert File.read!(Path.join(fx.a_root, "file.txt")) == "after\n"
      assert File.read!(Path.join(fx.b_root, "file.txt")) == "before\n"
      assert length(State.sandbox(state, "alpha").checkpoints) == 1
      assert State.sandbox(state, "beta").checkpoints == []

      assert {:ok, 0} = Session.undo(id)
      assert File.read!(Path.join(fx.a_root, "file.txt")) == "before\n"
      assert File.read!(Path.join(fx.b_root, "file.txt")) == "before\n"
      assert State.sandbox(Session.state(id) |> elem(1), "alpha").checkpoints == []
    end

    test "per-repo undo leaves the other sandbox's checkpoint intact" do
      fx = workspace_fixture("multi-undo")

      for root <- [fx.a_root, fx.b_root] do
        git!(root, ["init", "-q", "-b", "main"])
        git!(root, ["config", "user.email", "t@example.com"])
        git!(root, ["config", "user.name", "T"])
        File.write!(Path.join(root, "file.txt"), "before\n")
        git!(root, ["add", "-A"])
        git!(root, ["commit", "-qm", "init"])
      end

      id = "multi-undo-#{System.unique_integer([:positive])}"

      runner = fn state ->
        {state, _results} =
          Session.debug_execute_tools(state, [
            call("w1", "write_file", %{
              "repo" => "alpha",
              "path" => "file.txt",
              "content" => "alpha-after\n"
            }),
            call("w2", "write_file", %{
              "repo" => "beta",
              "path" => "file.txt",
              "content" => "beta-after\n"
            })
          ])

        state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
        {state, {:ok, state}}
      end

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: fx.workspace,
          sandboxes: [fx.a, fx.b],
          model: "openai:gpt-4o",
          test_mode: false,
          turn_runner: runner
        )

      on_exit(fn -> Session.stop(id) end)

      {:ok, _} = Session.run(id, "edit both")
      {:ok, state} = Session.state(id)

      assert length(State.sandbox(state, "alpha").checkpoints) == 1
      assert length(State.sandbox(state, "beta").checkpoints) == 1

      assert {:ok, 1} = Session.undo(id, repo: "alpha")
      assert File.read!(Path.join(fx.a_root, "file.txt")) == "before\n"
      assert File.read!(Path.join(fx.b_root, "file.txt")) == "beta-after\n"

      {:ok, state} = Session.state(id)
      assert State.sandbox(state, "alpha").checkpoints == []
      assert length(State.sandbox(state, "beta").checkpoints) == 1

      assert {:ok, 0} = Session.undo(id, repo: "beta")
      assert File.read!(Path.join(fx.b_root, "file.txt")) == "before\n"
    end

    test "reports partial success when one sandbox cannot restore" do
      fx = workspace_fixture("multi-undo-partial")

      for root <- [fx.a_root, fx.b_root] do
        git!(root, ["init", "-q", "-b", "main"])
        git!(root, ["config", "user.email", "t@example.com"])
        git!(root, ["config", "user.name", "T"])
        File.write!(Path.join(root, "file.txt"), "before\n")
        git!(root, ["add", "-A"])
        git!(root, ["commit", "-qm", "init"])
      end

      id = "multi-partial-#{System.unique_integer([:positive])}"

      runner = fn state ->
        {state, _results} =
          Session.debug_execute_tools(state, [
            call("w1", "write_file", %{
              "repo" => "alpha",
              "path" => "file.txt",
              "content" => "alpha-after\n"
            }),
            call("w2", "write_file", %{
              "repo" => "beta",
              "path" => "file.txt",
              "content" => "beta-after\n"
            })
          ])

        state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
        {state, {:ok, state}}
      end

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: fx.workspace,
          sandboxes: [fx.a, fx.b],
          model: "openai:gpt-4o",
          test_mode: false,
          turn_runner: runner
        )

      on_exit(fn -> Session.stop(id) end)

      {:ok, _} = Session.run(id, "edit both")
      :ok = Session.subscribe(id)

      # Break beta's repository after its checkpoint was taken: alpha can
      # still restore, beta cannot — the result and transcript name both.
      File.rm_rf!(Path.join(fx.b_root, ".git"))

      assert {:error, {:undo_partial, report}} = Session.undo(id)
      assert report.restored == ["alpha"]
      assert [{"beta", _reason}] = report.failed
      assert File.read!(Path.join(fx.a_root, "file.txt")) == "before\n"
      assert File.read!(Path.join(fx.b_root, "file.txt")) == "beta-after\n"

      assert_receive {:agent, ^id,
                      {:info, "· undid the last checkpoint for alpha (files restored)"}}

      assert_receive {:agent, ^id, {:info, failure}}
      assert failure =~ "undo failed for beta"
    end
  end
end
