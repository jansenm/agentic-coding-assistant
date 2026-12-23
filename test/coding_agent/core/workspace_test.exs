# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.WorkspaceTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Core.{Binding, Config, ProjectMemory, Tools, UserConfig, Workspace}
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.State
  alias CodingAgent.Core.Workspace.Sandbox

  setup do
    root =
      System.tmp_dir!()
      |> Path.join("workspace-model-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
  end

  describe "workspace fallback" do
    test "from_root/1 names the directory and is not a Gitspace marker parser", %{root: root} do
      workspace = Workspace.from_root(root)

      assert workspace.name == Path.basename(root)
      assert workspace.root == Path.expand(root)
      assert workspace.project == nil
      assert workspace.topic == nil
      assert workspace.marker_path == nil
      assert workspace.labels == []
      assert workspace.members == []

      marker = Path.join(root, ".gitspace.json")
      File.write!(marker, "{}")

      assert Workspace.from_root(root).marker_path == marker
    end

    test "root/1 resolves workspace, sandbox, binding and legacy path contexts", %{root: root} do
      workspace = Workspace.from_root(root)
      sandbox = Sandbox.from_root(root)
      binding = Binding.new(workspace, [sandbox])

      assert Workspace.root(workspace) == Path.expand(root)
      assert Workspace.root(sandbox) == Path.expand(root)
      assert Workspace.root(binding) == Path.expand(root)
      assert Workspace.root(%{root: root}) == Path.expand(root)
      assert Workspace.root(%{root: nil}) == nil
      assert Workspace.root(root) == Path.expand(root)
      assert Workspace.root(nil) == nil
    end
  end

  describe "member sandbox" do
    test "from_root/1 builds the single-sandbox fallback and resolves .git", %{root: root} do
      git_dir = Path.join(root, ".git")
      File.mkdir_p!(git_dir)

      sandbox = Sandbox.from_root(root)

      assert sandbox.id == "local"
      assert sandbox.repo == Path.basename(root)
      assert sandbox.member == Path.basename(root)
      assert sandbox.name == Path.basename(root)
      assert sandbox.root == Path.expand(root)
      assert sandbox.ownership == "owned"
      assert sandbox.git_dir == Path.expand(git_dir)
      assert sandbox.git_common_dir == Path.expand(git_dir)
      assert sandbox.profile == nil
      assert sandbox.policy == nil
      assert sandbox.scratch == nil
      assert sandbox.checkpoints == []
    end

    test "a worktree gitfile and commondir resolve without invoking git", %{root: root} do
      wt_git = Path.join(root, "worktrees" <> "demo")
      common = Path.join(root, "common")
      File.mkdir_p!(wt_git)
      File.mkdir_p!(common)
      File.write!(Path.join(wt_git, "commondir"), "../common\n")
      File.write!(Path.join(root, ".git"), "gitdir: #{wt_git}\n")

      sandbox = Sandbox.from_root(root)

      assert sandbox.git_dir == Path.expand(wt_git)
      assert sandbox.git_common_dir == Path.expand(common)
    end

    test "from_manifest_member/1 maps the Gitspace manifest shape" do
      sandbox =
        Sandbox.from_manifest_member(%{
          "name" => "agent",
          "repo" => "agentic-coding-assistant",
          "ownership" => "owned",
          "role" => "implementation",
          "path" => "/work/agent",
          "branch" => "feature/x",
          "ref" => "devel",
          "base" => "devel",
          "head_sha" => "abc123",
          "git_dir" => "/git/wt",
          "git_common_dir" => "/git/common"
        })

      assert sandbox.id == "agent"
      assert sandbox.member == "agent"
      assert sandbox.repo == "agentic-coding-assistant"
      assert sandbox.ownership == "owned"
      assert sandbox.role == "implementation"
      assert sandbox.root == "/work/agent"
      assert sandbox.branch == "feature/x"
      assert sandbox.ref == "devel"
      assert sandbox.base == "devel"
      assert sandbox.head_sha == "abc123"
      assert sandbox.git_dir == "/git/wt"
      assert sandbox.git_common_dir == "/git/common"
    end

    test "from_map/1 keeps recorded git metadata without re-reading the checkout", %{root: root} do
      git_dir = Path.join(root, ".git")
      File.mkdir_p!(git_dir)
      sandbox = Sandbox.from_root(root)

      assert sandbox.git_dir == Path.expand(git_dir)
      File.rm_rf!(git_dir)

      healed = Sandbox.from_map(sandbox)
      assert healed.git_dir == Path.expand(git_dir)
      assert healed.git_common_dir == Path.expand(git_dir)
    end

    test "new/1 keeps supplied git metadata instead of re-reading the checkout", %{root: root} do
      File.mkdir_p!(Path.join(root, ".git"))

      sandbox =
        Sandbox.new(
          id: "supplied",
          root: root,
          git_dir: "/git/wt",
          git_common_dir: "/git/common"
        )

      assert sandbox.git_dir == "/git/wt"
      assert sandbox.git_common_dir == "/git/common"
    end

    test "Tools.resolve_repo reuses sandbox structs without git re-reads", %{root: root} do
      git_dir = Path.join(root, ".git")
      File.mkdir_p!(git_dir)
      sandbox = Sandbox.from_root(root, id: "repo-a", repo: "alpha")
      scope = %{root: sandbox.root, sandboxes: [sandbox]}

      assert {:ok, ^sandbox, _scope} = Tools.resolve_repo(scope, %{"repo" => "alpha"})
      File.rm_rf!(git_dir)

      for _ <- 1..3 do
        assert {:ok, resolved, _scope} = Tools.resolve_repo(scope, %{"repo" => "alpha"})
        assert resolved.git_dir == Path.expand(git_dir)
      end
    end
  end

  describe "binding" do
    test "new/3 copies the workspace identity and keeps history", %{root: root} do
      workspace =
        Workspace.new(
          name: "demo@topic",
          project: "demo",
          topic: "topic",
          root: root,
          labels: ["one"]
        )

      sandbox = Sandbox.from_root(root, id: "repo-a")
      first = Binding.new(workspace, [sandbox], id: "b1")
      second = Binding.new(workspace, [sandbox], id: "b2")

      assert first.id == "b1"
      assert first.workspace_name == "demo@topic"
      assert first.project == "demo"
      assert first.root == Path.expand(root)
      assert first.workspace == workspace
      assert [%Sandbox{id: "repo-a"}] = first.sandboxes
      assert %DateTime{} = first.created_at
      assert first.closed_at == nil

      closed = %{first | closed_at: DateTime.utc_now(), reason: "moved"}
      assert Binding.active([first, second], "b1").id == "b1"
      assert Binding.active([closed, second], nil).id == "b2"
      assert Binding.sandbox(first).id == "repo-a"
      assert Binding.sandbox(first, "repo-a").id == "repo-a"
      assert Binding.sandbox(first, "missing") == nil
      assert Binding.sandbox_root(first) == Path.expand(root)
    end
  end

  describe "config and memory context" do
    test "UserConfig/Config/ProjectMemory accept a Workspace struct", %{root: root} do
      File.mkdir_p!(Path.join(root, ".coding-agent"))
      File.write!(Path.join([root, ".coding-agent", "config.toml"]), "model = \"p:m\"\n")
      File.write!(Path.join(root, "AGENTS.md"), "workspace conventions\n")

      workspace = Workspace.from_root(root)

      assert UserConfig.project_dir(workspace) == Path.join(root, ".coding-agent")
      assert UserConfig.load(workspace).config["model"] == "p:m"
      snapshot = Config.snapshot(workspace)
      assert snapshot.root == Path.expand(root)
      assert snapshot.config["model"] == "p:m"
      assert ProjectMemory.load(workspace) =~ "workspace conventions"
    end
  end

  describe "state bindings" do
    test "State.new/1 bridges a legacy scope_root into one binding", %{root: root} do
      state =
        State.new(
          id: "state-compat",
          context: ReqLLM.Context.new(),
          model: "m",
          status: :idle,
          scope_root: root
        )

      assert [%Binding{} = binding] = state.bindings
      assert state.current_binding_id == binding.id
      assert State.workspace(state).root == Path.expand(root)
      assert [%Sandbox{} = sandbox] = State.sandboxes(state)
      assert State.sandbox(state) == sandbox
      assert State.root(state) == Path.expand(root)
      assert State.workspace_root(state) == Path.expand(root)
      refute Map.has_key?(state, :scope_root)
    end

    test "repeated State root lookups do not re-read git metadata", %{root: root} do
      git_dir = Path.join(root, ".git")
      File.mkdir_p!(git_dir)

      state =
        State.new(
          id: "state-stable-git",
          context: ReqLLM.Context.new(),
          model: "m",
          status: :idle,
          scope_root: root
        )

      assert State.sandbox(state).git_dir == Path.expand(git_dir)
      File.rm_rf!(git_dir)

      for _ <- 1..3 do
        assert State.root(state) == Path.expand(root)
        assert State.workspace(state).root == Path.expand(root)
        assert State.sandbox(state).git_dir == Path.expand(git_dir)
        assert State.sandbox(state, "missing") == nil
      end
    end

    test "State.restore/1 heals a v2 snapshot with policy, mounts and scratch", %{root: root} do
      policy = %{CodingAgent.Core.Permissions.load(nil, nil) | shell_mode: :ro}
      base_policy = CodingAgent.Core.Permissions.load(nil, nil)
      mounts = %{rw: ["/tmp/extra"], ro: ["/srv/data"], hide: []}

      state =
        State.new(
          id: "state-v2-fields",
          context: ReqLLM.Context.new(),
          model: "m",
          status: :idle,
          scope_root: root,
          policy: policy,
          base_policy: base_policy,
          mounts: mounts
        )

      old =
        state
        |> Map.from_struct()
        |> Map.drop([:bindings, :current_binding_id])
        |> Map.put(:scope_root, root)
        |> Map.put(:__struct__, State)

      assert {:ok, restored} = State.restore(old)
      [sandbox] = State.sandboxes(restored)

      assert sandbox.policy == policy
      assert sandbox.base_policy == base_policy
      assert sandbox.profile.mounts == mounts
      assert sandbox.profile.shell_mode == :ro
      assert sandbox.scratch == Session.Scratch.path("state-v2-fields")
    end

    test "State.new/1 preserves an explicit workspace and sandbox list", %{root: root} do
      other = Path.join(root, "other")
      File.mkdir_p!(other)

      workspace = Workspace.new(name: "demo", project: "demo", root: root)
      a = Sandbox.from_root(root, id: "a")
      b = Sandbox.from_root(other, id: "b")

      state =
        State.new(
          id: "state-structured",
          context: ReqLLM.Context.new(),
          model: "m",
          status: :idle,
          workspace: workspace,
          sandboxes: [a, b]
        )

      assert %Binding{workspace: ^workspace, sandboxes: [%Sandbox{id: "a"}, %Sandbox{id: "b"}]} =
               State.active_binding(state)

      assert State.root(state) == Path.expand(root)
      assert State.sandbox(state, "b").root == Path.expand(other)
    end

    test "starting a session with a structured workspace fills the active sandbox" do
      root = CodingAgent.TestScope.root!("workspace-start")
      CodingAgent.TestScope.declare_window!(root)
      id = "workspace-start-#{System.unique_integer([:positive])}"

      workspace =
        Workspace.new(
          name: "demo@topic",
          project: "demo",
          topic: "topic",
          root: root,
          labels: ["one"]
        )

      sandbox = Sandbox.from_root(root, id: "repo-a", repo: "demo", member: "repo-a")

      {:ok, _pid} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          workspace: workspace,
          sandboxes: [sandbox],
          model: "ollama:test-model",
          test_mode: true
        )

      on_exit(fn -> Session.stop(id) end)

      assert {:ok, state} = Session.state(id)
      assert [%Binding{} = binding] = state.bindings
      assert state.current_binding_id == binding.id
      assert State.workspace(state).name == "demo@topic"
      assert State.workspace(state).labels == ["one"]

      active = State.sandbox(state)
      assert active.id == "repo-a"
      assert active.root == Path.expand(root)
      assert active.policy == state.policy
      assert active.profile.mounts == state.mounts
      assert active.profile.shell_mode == :rw
      assert active.scratch == Session.Scratch.path(id, "repo-a")
      assert State.root(state) == Path.expand(root)

      # Single-sandbox bridge: repo is optional in the schema and the prompt
      # states that exception explicitly.
      scope = CodingAgent.Core.Session.ToolRunner.session_scope(state)
      read = Enum.find(Tools.all(scope), &(&1.name == "read_file"))
      assert read.parameter_schema[:repo][:required] == false

      [system | _] = ReqLLM.Context.to_list(state.context)
      prompt = Enum.map_join(system.content, "", &(&1.text || ""))
      assert prompt =~ "may omit `repo`"
    end

    test "put_sandbox/update_sandbox upsert by id and mirror active checkpoints", %{root: root} do
      workspace = Workspace.from_root(root)
      a = Sandbox.from_root(root, id: "a")
      b = Sandbox.from_root(root, id: "b")

      state =
        State.new(
          id: "state-upsert",
          context: ReqLLM.Context.new(),
          model: "m",
          status: :idle,
          workspace: workspace,
          sandboxes: [a, b]
        )

      cp = %{
        ref: "refs/coding-agent/checkpoints/s/s/" <> String.duplicate("a", 40),
        commit: String.duplicate("a", 40),
        tree: String.duplicate("b", 40),
        staged_tree: nil,
        untracked: [],
        at: 1
      }

      state = State.put_sandbox(state, %{b | role: "impl", checkpoints: [cp]})
      assert Enum.map(State.sandboxes(state), & &1.id) == ["a", "b"]
      assert State.sandbox(state, "b").role == "impl"
      assert State.sandbox(state, "b").checkpoints == [cp]
      assert state.checkpoints == []

      state = State.put_sandbox(state, Sandbox.from_root(root, id: "c"))
      assert Enum.map(State.sandboxes(state), & &1.id) == ["a", "b", "c"]

      state = State.put_sandbox(state, %{a | checkpoints: [cp]})
      assert state.checkpoints == [cp]

      updated =
        state
        |> State.update_sandbox("c", fn sandbox -> %{sandbox | role: "new"} end)
        |> State.update_sandbox(fn sandbox -> %{sandbox | role: "active"} end)

      assert State.sandbox(updated, "a").role == "active"
      assert State.sandbox(updated, "c").role == "new"
      assert State.update_sandbox(updated, "missing", fn _ -> raise "unexpected" end) == updated

      empty = Binding.new(workspace, [])

      empty_state =
        State.new(
          id: "state-empty-binding",
          context: ReqLLM.Context.new(),
          model: "m",
          status: :idle,
          binding: empty
        )

      assert State.sandboxes(empty_state) == []

      added =
        State.put_sandbox(empty_state, %{Sandbox.from_root(root, id: "s1") | checkpoints: [cp]})

      assert Enum.map(State.sandboxes(added), & &1.id) == ["s1"]
      assert added.checkpoints == [cp]
    end

    test "starting a session with bindings: [] and scope_root builds a binding", %{root: root} do
      root = CodingAgent.TestScope.declare_window!(root)
      id = "workspace-empty-bindings-#{System.unique_integer([:positive])}"

      {:ok, _pid} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          bindings: [],
          scope_root: root,
          model: "ollama:test-model",
          test_mode: true
        )

      on_exit(fn -> Session.stop(id) end)

      assert {:ok, state} = Session.state(id)
      assert [%Binding{} = binding] = state.bindings
      assert state.current_binding_id == binding.id
      assert State.root(state) == Path.expand(root)
      assert State.workspace_root(state) == Path.expand(root)
    end
  end
end
