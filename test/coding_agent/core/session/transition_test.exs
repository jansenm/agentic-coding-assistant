# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.TransitionTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Permissions, Workspace}
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.{Scratch, State, Store, Timing, Transition, Usage}
  alias CodingAgent.Core.Workspace.{Sandbox, WriterLock}

  defp root!(name), do: CodingAgent.TestScope.root!(name)

  defp shape(role \\ nil) do
    [
      %{
        "name" => "alpha",
        "repo_identity" => "github.com/example/alpha",
        "ownership" => "owned",
        "role" => role,
        "location" => "alpha"
      },
      %{
        "name" => "beta",
        "repo_identity" => "github.com/example/beta",
        "ownership" => "owned",
        "role" => nil,
        "location" => "beta"
      }
    ]
  end

  defp workspace_fixture(name, opts \\ []) do
    ws_root = root!(name)
    ws_root = CodingAgent.TestScope.declare_window!(ws_root)
    alpha_root = Path.join(ws_root, "alpha")
    beta_root = Path.join(ws_root, "beta")
    File.mkdir_p!(alpha_root)
    File.mkdir_p!(beta_root)

    workspace =
      Workspace.new(
        name: Keyword.get(opts, :workspace_name, name <> "@topic"),
        project: Keyword.get(opts, :project, "demo"),
        topic: "topic",
        root: ws_root,
        shape: Keyword.get(opts, :shape, shape()),
        members: []
      )

    alpha =
      Sandbox.from_root(alpha_root,
        id: "alpha",
        repo: "alpha",
        member: "alpha",
        name: "alpha",
        ownership: "owned",
        role: Keyword.get(opts, :role)
      )

    beta =
      Sandbox.from_root(beta_root,
        id: "beta",
        repo: "beta",
        member: "beta",
        name: "beta",
        ownership: "owned"
      )

    %{
      workspace: workspace,
      sandboxes: [alpha, beta],
      ws_root: ws_root,
      alpha_root: alpha_root,
      beta_root: beta_root
    }
  end

  defp manifest_data(fx, opts \\ []) do
    %{
      "workspace" => Keyword.get(opts, :workspace_name, fx.workspace.name),
      "project" => "demo",
      "topic" => "topic",
      "path" => fx.ws_root,
      "labels" => [],
      "members" => [
        %{
          "name" => "alpha",
          "repo" => "alpha",
          "ownership" => "owned",
          "role" => nil,
          "path" => fx.alpha_root
        },
        %{
          "name" => "beta",
          "repo" => "beta",
          "ownership" => "owned",
          "role" => nil,
          "path" => fx.beta_root
        }
      ],
      "shape" => fx.workspace.shape
    }
  end

  defp assert_writer(root, id) do
    assert {:ok, writers} = WriterLock.writers(root)
    assert id in writers
  end

  defp refute_writer(root, id) do
    assert {:ok, writers} = WriterLock.writers(root)
    refute id in writers
  end

  defp wait_until(fun, attempts \\ 100)
  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      wait_until(fun, attempts - 1)
    end
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp init_git!(dir) do
    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["config", "user.email", "t@example.com"])
    git!(dir, ["config", "user.name", "T"])
    File.write!(Path.join(dir, "file.txt"), "before\n")
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-qm", "init"])
  end

  defp start_session(id, workspace, sandboxes, opts \\ []) do
    {:ok, _} =
      Session.Supervisor.start_session(
        Keyword.merge(
          [
            id: id,
            workspace: workspace,
            sandboxes: sandboxes,
            model: "openai:gpt-4o",
            test_mode: true,
            agent: "build"
          ],
          opts
        )
      )

    on_exit(fn -> Session.stop(id) end)
  end

  test "a dirty BORROWED member does not trip the dirty gate" do
    source = workspace_fixture("borrowed-source", workspace_name: "source@topic")
    target = workspace_fixture("borrowed-target", workspace_name: "target@topic")
    init_git!(source.alpha_root)
    init_git!(source.beta_root)

    # `beta` is borrowed on BOTH sides: a symlink target that belongs to
    # another workspace. Its uncommitted changes stay there whatever this
    # session does, so the human has nothing to decide.
    shape_with_borrow = [
      %{
        "name" => "alpha",
        "repo_identity" => "github.com/example/alpha",
        "ownership" => "owned",
        "role" => nil,
        "location" => "alpha"
      },
      %{
        "name" => "beta",
        "repo_identity" => "github.com/example/beta",
        "ownership" => "borrowed",
        "role" => nil,
        "location" => Path.expand(source.beta_root)
      }
    ]

    source_ws = %{
      source.workspace
      | shape: shape_with_borrow,
        members: [
          %{name: "alpha", ownership: "owned", path: "alpha"},
          %{name: "beta", ownership: "borrowed", path: Path.expand(source.beta_root)}
        ]
    }

    target_ws = %{
      target.workspace
      | shape: [
          %{
            "name" => "alpha",
            "repo_identity" => "github.com/example/alpha",
            "ownership" => "owned",
            "role" => nil,
            "location" => "alpha"
          },
          %{
            "name" => "beta",
            "repo_identity" => "github.com/example/beta",
            "ownership" => "borrowed",
            "role" => nil,
            "location" => Path.expand(target.beta_root)
          }
        ],
        members: [
          %{name: "alpha", ownership: "owned", path: "alpha"},
          %{name: "beta", ownership: "borrowed", path: Path.expand(target.beta_root)}
        ]
    }

    borrowed = fn root ->
      Sandbox.from_root(root,
        id: "beta",
        repo: "beta",
        member: "beta",
        name: "beta",
        ownership: "borrowed"
      )
    end

    source_sandboxes = [hd(source.sandboxes), borrowed.(source.beta_root)]
    target_sandboxes = [hd(target.sandboxes), borrowed.(target.beta_root)]

    id = "borrowed-dirty-#{System.unique_integer([:positive])}"
    start_session(id, source_ws, source_sandboxes)

    # dirty in the borrowed checkout only
    File.write!(Path.join(source.beta_root, "file.txt"), "borrowed-dirty\n")

    assert {:ok, moved} =
             Session.move(id,
               workspace: target_ws,
               sandboxes: target_sandboxes
             )

    assert State.workspace(moved).name == "target@topic"

    # the borrowed checkout itself is untouched by the move
    assert File.read!(Path.join(source.beta_root, "file.txt")) == "borrowed-dirty\n"
  end

  test "move archives the old binding, reloads target config/prompt and keeps checkpoints" do
    source = workspace_fixture("move-source", workspace_name: "source@topic")
    target = workspace_fixture("move-target", workspace_name: "target@topic")
    init_git!(source.alpha_root)
    init_git!(source.beta_root)

    File.write!(Path.join(source.ws_root, "AGENTS.md"), "SOURCE-AGENTS\n")
    File.write!(Path.join(target.ws_root, "AGENTS.md"), "TARGET-AGENTS\n")
    File.mkdir_p!(Path.join(target.ws_root, ".coding-agent"))

    File.write!(Path.join(target.ws_root, ".coding-agent/permissions.toml"), """
    [permissions.write_file]
    "**" = "deny"
    """)

    id = "move-session-#{System.unique_integer([:positive])}"

    turn_runner = fn state ->
      {state, _results} =
        Session.debug_execute_tools(state, [
          %{
            id: "w1",
            name: "write_file",
            arguments: %{
              "repo" => "alpha",
              "path" => "file.txt",
              "content" => "changed\n"
            }
          }
        ])

      state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
      {state, {:ok, state}}
    end

    start_session(id, source.workspace, source.sandboxes,
      test_mode: false,
      turn_runner: turn_runner
    )

    {:ok, _} = Session.run(id, "hello")
    :ok = Session.subscribe(id)
    {:ok, before} = Session.state(id)
    assert_writer(source.alpha_root, id)

    assert [old_binding] = before.bindings
    assert [%{checkpoints: [_]}] = old_binding.sandboxes |> Enum.filter(&(&1.id == "alpha"))

    assert {:ok, moved} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    assert moved.id == id
    assert moved.model == "openai:gpt-4o"
    assert moved.agent.name == "build"
    assert [archived, current] = moved.bindings
    assert archived.id == old_binding.id
    assert %DateTime{} = archived.closed_at
    assert archived.reason == "moved"
    assert current.id == moved.current_binding_id
    assert current.id != old_binding.id
    assert State.workspace(moved).name == "target@topic"
    assert State.workspace_root(moved) == Path.expand(target.ws_root)

    old_alpha = Enum.find(old_binding.sandboxes, &(&1.id == "alpha"))
    archived_alpha = Enum.find(archived.sandboxes, &(&1.id == "alpha"))
    moved_alpha = State.sandbox(moved, "alpha")

    assert length(old_alpha.checkpoints) == 1
    assert archived_alpha.checkpoints == old_alpha.checkpoints
    assert moved_alpha.checkpoints == []
    assert moved.checkpoints == []
    assert moved_alpha.scratch != old_alpha.scratch
    assert String.contains?(moved_alpha.scratch, current.id)

    assert Permissions.effective(moved.policy, "write_file", "x", fallback: :allow) == :deny

    messages = ReqLLM.Context.to_list(moved.context)
    assert Enum.any?(messages, &(&1.role == :user and message_text(&1) == "hello"))
    assert Enum.any?(messages, &(&1.role == :assistant and message_text(&1) == "done"))

    [system | _] = messages
    assert message_text(system) =~ "TARGET-AGENTS"
    refute message_text(system) =~ "SOURCE-AGENTS"

    # Files did not move; the confirmed dirty change stays in the source.
    assert File.read!(Path.join(source.alpha_root, "file.txt")) == "changed\n"
    refute File.exists?(Path.join(target.alpha_root, "file.txt"))

    assert_receive {:agent, ^id, {:binding_changed, meta}}, 1_000
    assert meta.to_binding_id == current.id
    assert meta.workspace == "target@topic"

    assert {:ok, stored} = Store.load(id)
    assert stored.current_binding_id == current.id
    assert length(stored.bindings) == 2
    assert Enum.any?(Store.list_in(target.workspace), &(&1.id == id))
    refute Enum.any?(Store.list_in(source.workspace), &(&1.id == id))
    refute_writer(source.alpha_root, id)
    assert_writer(target.alpha_root, id)
  end

  test "move/fork conflicts: shape mismatch, different project, dirty, target missing, locked" do
    source = workspace_fixture("conflict-source")
    target = workspace_fixture("conflict-target")
    init_git!(source.alpha_root)
    init_git!(source.beta_root)

    id = "conflict-session-#{System.unique_integer([:positive])}"
    start_session(id, source.workspace, source.sandboxes)

    mismatch = workspace_fixture("conflict-mismatch", shape: shape("research"))

    assert {:error, {:conflict, :workspace_shape_mismatch, [diff]}} =
             Session.move(id, workspace: mismatch.workspace, sandboxes: mismatch.sandboxes)

    assert diff.name == "alpha"
    assert diff.source.role == nil
    assert diff.target.role == "research"

    other_project =
      workspace_fixture("conflict-project", project: "other")

    assert {:error, {:conflict, :different_project, %{source: "demo", target: "other"}}} =
             Session.fork(id,
               workspace: other_project.workspace,
               sandboxes: other_project.sandboxes
             )

    assert {:error, {:invalid_option, :on_dirty, :confirm}} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :confirm
             )

    assert {:error, {:invalid_option, :on_dirty, true}} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: true
             )

    assert {:error, {:invalid_target, {:sandbox_outside_workspace, _, _}}} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: source.sandboxes,
               on_dirty: :allow
             )

    wrong_alpha =
      Sandbox.from_root(target.alpha_root,
        id: "alpha",
        repo: "alpha",
        member: "alpha",
        name: "alpha",
        ownership: "borrowed"
      )

    assert {:error, {:invalid_target, {:sandbox_metadata_mismatch, "alpha", :ownership, _, _}}} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: [wrong_alpha | tl(target.sandboxes)],
               on_dirty: :allow
             )

    wrong_role =
      Sandbox.from_root(target.alpha_root,
        id: "alpha",
        repo: "alpha",
        member: "alpha",
        name: "alpha",
        ownership: "owned",
        role: "research"
      )

    assert {:error, {:invalid_target, {:sandbox_metadata_mismatch, "alpha", :role, _, _}}} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: [wrong_role | tl(target.sandboxes)],
               on_dirty: :allow
             )

    nil_root = Sandbox.from_map(%{id: "alpha", name: "alpha"})

    assert {:error, {:invalid_target, {:missing_sandbox_root, "alpha"}}} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: [nil_root],
               on_dirty: :allow
             )

    unknown_project = workspace_fixture("unknown-project-target", project: nil)

    assert {:error, {:conflict, :unknown_project, %{source: "demo", target: nil}}} =
             Session.move(id,
               workspace: unknown_project.workspace,
               sandboxes: unknown_project.sandboxes,
               on_dirty: :allow
             )

    unknown_shape = workspace_fixture("unknown-shape-target", shape: [])

    assert {:error, {:conflict, :unknown_workspace_shape, %{source: _, target: []}}} =
             Session.move(id,
               workspace: unknown_shape.workspace,
               sandboxes: unknown_shape.sandboxes,
               on_dirty: :allow
             )

    File.write!(Path.join(source.alpha_root, "file.txt"), "dirty\n")

    assert {:error, {:conflict, :dirty, [dirty]}} =
             Session.move(id, workspace: target.workspace, sandboxes: target.sandboxes)

    assert dirty.sandbox == "alpha"
    assert dirty.root == Path.expand(source.alpha_root)
    assert Enum.any?(dirty.status, &String.contains?(&1, "file.txt"))

    missing_root = Path.join(root!("missing"), "gone")

    missing_workspace =
      Workspace.new(name: "missing@topic", project: "demo", root: missing_root, shape: shape())

    missing_sandbox =
      Sandbox.from_root(missing_root, id: "alpha", repo: "alpha", member: "alpha", name: "alpha")

    assert {:error, {:target_not_found, ^missing_root}} =
             Session.move(id,
               workspace: missing_workspace,
               sandboxes: [missing_sandbox],
               on_dirty: :allow
             )

    WriterLock.set_owners("other-writer", [target.alpha_root], self())
    on_exit(fn -> WriterLock.release("other-writer") end)

    assert {:error, {:conflict, :sandbox_locked, conflicts}} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    assert Enum.any?(conflicts, fn c ->
             c.root == Path.expand(target.alpha_root) and "other-writer" in c.writers
           end)
  end

  test "fork copies conversation/state with lineage, no checkpoints, source unchanged" do
    source = workspace_fixture("fork-source", workspace_name: "source@topic")
    target = workspace_fixture("fork-target", workspace_name: "target@topic")
    init_git!(source.alpha_root)
    init_git!(source.beta_root)

    File.write!(Path.join(target.ws_root, "AGENTS.md"), "FORK-TARGET-AGENTS\n")

    id = "fork-source-#{System.unique_integer([:positive])}"
    todos = [%{"content" => "carry me", "status" => "in_progress"}]

    turn_runner = fn state ->
      {state, _results} =
        Session.debug_execute_tools(state, [
          %{
            id: "w1",
            name: "write_file",
            arguments: %{
              "repo" => "alpha",
              "path" => "file.txt",
              "content" => "changed\n"
            }
          }
        ])

      state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
      state = %{state | usage: %Usage{input_tokens: 99}, timing: Timing.begin_turn(state.timing)}
      {state, {:ok, state}}
    end

    start_session(id, source.workspace, source.sandboxes,
      test_mode: false,
      todos: todos,
      turn_runner: turn_runner
    )

    {:ok, _} = Session.run(id, "hello")
    {:ok, source_before} = Session.state(id)
    source_display = Store.display(id)
    assert source_display != []

    assert {:ok, forked} =
             Session.fork(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    on_exit(fn -> Session.stop(forked.id) end)

    assert forked.id != id
    assert forked.parent_session_id == id
    assert forked.lineage_kind == :fork
    assert forked.forked_workspace == "source@topic"
    assert forked.model == source_before.model
    assert forked.agent.name == source_before.agent.name
    assert forked.todos == todos
    assert State.workspace(forked).name == "target@topic"
    assert [binding] = forked.bindings
    assert binding.id == forked.current_binding_id
    assert Enum.all?(binding.sandboxes, &(&1.checkpoints == []))
    assert forked.checkpoints == []
    assert forked.pending_tool_calls == []
    assert forked.pending_round_calls == []
    assert forked.pending_round_results == []
    assert forked.budget_pause == nil
    assert forked.usage == Usage.new()
    assert forked.timing == Timing.new()

    source_alpha = State.sandbox(source_before, "alpha")
    fork_alpha = State.sandbox(forked, "alpha")
    assert fork_alpha.scratch != source_alpha.scratch
    assert fork_alpha.checkpoints == []

    fork_messages = ReqLLM.Context.to_list(forked.context)
    assert Enum.any?(fork_messages, &(&1.role == :user and message_text(&1) == "hello"))
    assert Enum.any?(fork_messages, &(&1.role == :assistant and message_text(&1) == "done"))

    [fork_system | _] = fork_messages
    assert message_text(fork_system) =~ "FORK-TARGET-AGENTS"

    # The source session's state and display remain unchanged; it keeps its
    # checkpoint and dirty file.
    {:ok, source_after} = Session.state(id)
    assert source_after == source_before
    assert Store.display(id) == source_display

    assert [%{checkpoints: [_]}] =
             source_after.bindings
             |> hd()
             |> Map.get(:sandboxes)
             |> Enum.filter(&(&1.id == "alpha"))

    assert File.read!(Path.join(source.alpha_root, "file.txt")) == "changed\n"
    assert Store.display(forked.id) == source_display

    assert {:ok, stored_fork} = Store.load(forked.id)
    assert stored_fork.parent_session_id == id
    assert stored_fork.lineage_kind == :fork
    assert Enum.any?(Store.list_in(target.workspace), &(&1.id == forked.id))
    assert_writer(source.alpha_root, id)
    assert_writer(target.alpha_root, forked.id)
  end

  test "turn_agents survives fork, move, resume and offline lifecycle" do
    source = workspace_fixture("offline-source", workspace_name: "source@topic")
    target = workspace_fixture("offline-target", workspace_name: "target@topic")
    target2 = workspace_fixture("offline-target2", workspace_name: "target2@topic")
    init_git!(source.alpha_root)
    init_git!(source.beta_root)

    id = "offline-source-#{System.unique_integer([:positive])}"

    turn_runner = fn state ->
      state = Session.debug_complete_turn(state, "done", [{:assistant, "done"}])
      {state, {:ok, state}}
    end

    start_session(id, source.workspace, source.sandboxes,
      test_mode: false,
      turn_runner: turn_runner
    )

    {:ok, _} = Session.run(id, "hello")
    {:ok, source_live} = Session.state(id)
    assert source_live.turn_agents == ["build"]

    :ok = Session.stop(id)

    assert {:ok, moved} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    assert moved.turn_agents == ["build"]
    assert State.workspace(moved).name == "target@topic"
    assert length(moved.bindings) == 2
    refute_writer(target.alpha_root, id)

    # Resume after Move, then move again: turn attribution and binding
    # history survive, and each later binding gets non-nested scratch.
    {:ok, _pid} = Session.resume(moved, test_mode: true)
    on_exit(fn -> Session.stop(id) end)
    {:ok, resumed} = Session.state(id)
    assert resumed.turn_agents == ["build"]
    assert State.workspace(resumed).name == "target@topic"

    assert {:ok, moved_again} =
             Session.move(id,
               workspace: target2.workspace,
               sandboxes: target2.sandboxes,
               on_dirty: :allow
             )

    assert moved_again.turn_agents == ["build"]
    assert length(moved_again.bindings) == 3
    assert Enum.map(moved_again.bindings, & &1.reason) == ["moved", "moved", nil]

    scratch = State.sandbox(moved_again, "alpha").scratch

    assert String.starts_with?(
             scratch,
             Path.join([Scratch.base_dir(), ".bindings", id])
           )

    refute String.starts_with?(scratch, Scratch.path(id) <> "/")

    :ok = Session.stop(id)

    # Offline fork: creates and starts a new persisted session with lineage
    # and a copied display, while the source state remains untouched.
    {:ok, source_offline} = Store.load(id)

    assert {:ok, forked} =
             Session.fork(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    on_exit(fn -> Session.stop(forked.id) end)
    assert forked.turn_agents == ["build"]
    assert forked.parent_session_id == id
    assert forked.lineage_kind == :fork
    assert Store.display(forked.id) == Store.display(id)
    assert_writer(target.alpha_root, forked.id)
    {:ok, source_after_offline_fork} = Store.load(id)
    assert source_after_offline_fork.id == source_offline.id
    assert source_after_offline_fork.bindings == source_offline.bindings

    # Offline fork against an existing persisted id refuses and releases the
    # target reservation; the existing row is not touched.
    :ok = Session.stop(forked.id)

    assert {:error, :exists} =
             Session.fork(id,
               id: forked.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    refute_writer(target.alpha_root, forked.id)
    assert {:ok, _existing} = Store.load(forked.id)
  end

  test "target resolution accepts explicit manifests and rejects nil/empty/invalid ones" do
    source = workspace_fixture("manifest-source", workspace_name: "source-m@topic")
    target = workspace_fixture("manifest-target", workspace_name: "target-m@topic")
    id = "manifest-transition-#{System.unique_integer([:positive])}"

    start_session(id, source.workspace, source.sandboxes)

    env_runner = fn _target, _env, _cwd ->
      {:ok,
       %{
         "ok" => true,
         "schema_version" => 1,
         "data" => %{"entries" => [%{"key" => "MOVA", "value" => "yes"}]}
       }}
    end

    assert {:ok, moved} =
             Session.move(id,
               manifest: manifest_data(target),
               on_dirty: :allow,
               gitspace_env_runner: env_runner
             )

    assert CodingAgent.Core.Workspace.Environment.runtime_env(id)["alpha"] == %{"MOVA" => "yes"}
    refute Map.has_key?(moved, :runtime_env)

    assert moved.id == id
    assert State.workspace(moved).name == "target-m@topic"
    assert State.workspace_root(moved) == Path.expand(target.ws_root)
    assert_writer(target.alpha_root, id)

    manifest_path = Path.join(source.ws_root, "source-manifest.json")
    File.write!(manifest_path, Jason.encode!(manifest_data(source)))

    assert {:ok, forked} =
             Session.fork(id,
               manifest_path: manifest_path,
               on_dirty: :allow,
               gitspace_env_runner: env_runner
             )

    on_exit(fn -> Session.stop(forked.id) end)
    assert State.workspace(forked).name == "source-m@topic"
    assert State.workspace_root(forked) == Path.expand(source.ws_root)
    assert_writer(source.alpha_root, forked.id)

    assert {:error, {:invalid_target, :missing_manifest}} =
             Session.move(id, manifest: nil, on_dirty: :allow)

    assert {:error, {:invalid_target, :missing_manifest}} =
             Session.move(id, manifest_path: nil, on_dirty: :allow)

    assert {:error, {:invalid_target, _reason}} =
             Session.move(id, manifest: %{}, on_dirty: :allow)

    missing_path = Path.join(root!("manifest-missing"), "nope.json")

    assert {:error, {:invalid_target, %{code: :manifest_unreadable}}} =
             Session.move(id, manifest_path: missing_path, on_dirty: :allow)

    # The live session survived every rejected transition.
    assert {:ok, current} = Session.state(id)
    assert State.workspace(current).name == "target-m@topic"
    assert_writer(target.alpha_root, id)
  end

  test "invalid target config/agents are rejected without killing the live session" do
    source = workspace_fixture("bad-target-source")
    target = workspace_fixture("bad-target-target")
    id = "bad-target-#{System.unique_integer([:positive])}"
    start_session(id, source.workspace, source.sandboxes)
    {:ok, before} = Session.state(id)

    File.write!(Path.join(target.ws_root, ".coding-agent/config.toml"), "[broken\n")

    assert {:error, {:invalid_target, {:target_config_error, message}}} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    assert message =~ "invalid TOML"

    assert {:ok, still_alive} = Session.state(id)
    assert still_alive.id == before.id
    assert still_alive.bindings == before.bindings
    assert_writer(source.alpha_root, id)
    refute_writer(target.alpha_root, id)

    # A broken agent definition fails closed too.
    File.write!(
      Path.join(target.ws_root, ".coding-agent/config.toml"),
      "context_window = 500000\n"
    )

    File.mkdir_p!(Path.join(target.ws_root, ".coding-agent/agents"))

    File.write!(
      Path.join(target.ws_root, ".coding-agent/agents/bad.md"),
      "---\nname: bad\ndescription: bad\nmode: bogus\n---\nbody\n"
    )

    assert {:error, {:invalid_target, {:invalid_agents, errors}}} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    assert Enum.any?(errors, &String.contains?(&1, "mode"))

    # A target definition that is no longer selectable falls back to no
    # agent, consistent with resume, instead of carrying the old struct.
    File.rm!(Path.join(target.ws_root, ".coding-agent/agents/bad.md"))

    File.write!(
      Path.join(target.ws_root, ".coding-agent/agents/build.md"),
      "---\nname: build\ndescription: replaced\nmode: subagent\n---\nbody\n"
    )

    assert {:ok, moved} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    assert moved.agent == nil
  end

  test "move resets workspace-dependent warning/backoff flags and uses non-nested scratch" do
    source = workspace_fixture("flags-source")
    target = workspace_fixture("flags-target")
    id = "flags-session-#{System.unique_integer([:positive])}"
    start_session(id, source.workspace, source.sandboxes)
    {:ok, state} = Session.state(id)
    :ok = Session.stop(id)

    dirty_state = %{
      state
      | compaction_warned: true,
        compaction_pin_dropped: :too_small,
        checkpoint_warned: true,
        compaction_backoff: 3,
        last_error: "old-workspace-error"
    }

    assert {:ok, moved, _meta} =
             Transition.move(dirty_state,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    on_exit(fn -> WriterLock.release(id) end)

    assert moved.compaction_warned == false
    assert moved.compaction_pin_dropped == nil
    assert moved.checkpoint_warned == false
    assert moved.compaction_backoff == 0
    assert moved.window_warned == false
    assert moved.last_error == nil

    scratch = State.sandbox(moved, "alpha").scratch

    assert String.starts_with?(
             scratch,
             Path.join([Scratch.base_dir(), ".bindings", id])
           )

    refute String.starts_with?(scratch, Scratch.path(id) <> "/")
  end

  test "move and fork refuse while a turn is in flight" do
    source = workspace_fixture("busy-source")
    target = workspace_fixture("busy-target")
    test_pid = self()

    turn_runner = fn state ->
      send(test_pid, {:worker_started, self()})

      receive do
        :release ->
          {Session.debug_complete_turn(state, "done", [{:assistant, "done"}]), {:ok, state}}
      after
        5_000 -> {state, {:error, :never_released}}
      end
    end

    id = "busy-transition-#{System.unique_integer([:positive])}"

    start_session(id, source.workspace, source.sandboxes,
      test_mode: false,
      turn_runner: turn_runner
    )

    task = Task.async(fn -> Session.run(id, "hold") end)
    assert_receive {:worker_started, worker}, 1_000

    assert {:error, :busy} =
             Session.move(id, workspace: target.workspace, sandboxes: target.sandboxes)

    assert {:error, :busy} =
             Session.fork(id, workspace: target.workspace, sandboxes: target.sandboxes)

    assert {:error, :busy} = Session.undo(id)

    send(worker, :release)
    assert {:ok, _} = Task.await(task, 2_000)
  end

  test "writer lock reports/releases conflicts and follows process monitors" do
    root = root!("writer-lock")
    on_exit(fn -> WriterLock.release("lock-test") end)

    :ok = WriterLock.set_owners("lock-test", [root])
    assert {:ok, ["lock-test"]} = WriterLock.writers(root)

    assert {:ok, [%{root: expanded, writers: ["lock-test"]}]} =
             WriterLock.conflicts([root], except: nil)

    assert expanded == Path.expand(root)

    assert {:ok, []} = WriterLock.conflicts([root], except: "lock-test")

    :ok = WriterLock.release("lock-test")
    assert {:ok, []} = WriterLock.writers(root)
  end

  test "writer lock claim is atomic and replacing a pid replaces its monitor" do
    root = root!("writer-lock-claim-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      WriterLock.release("claim-a")
      WriterLock.release("claim-b")
    end)

    parent = self()

    spawn_claimer = fn id ->
      Task.async(fn ->
        receive do
          :go -> :ok
        end

        result = WriterLock.claim(id, [root], self())
        send(parent, {:claim_result, self(), result})

        receive do
          :release -> result
        end
      end)
    end

    a = spawn_claimer.("claim-a")
    b = spawn_claimer.("claim-b")

    send(a.pid, :go)
    send(b.pid, :go)

    assert_receive {:claim_result, a_pid, a_result}, 2_000
    assert_receive {:claim_result, b_pid, b_result}, 2_000
    results = [a_result, b_result]
    assert Enum.count(results, &(&1 == :ok)) == 1

    assert Enum.any?(results, fn
             {:error, {:conflict, [%{root: ^root, writers: [_]}]}} -> true
             _ -> false
           end)

    send(a_pid, :release)
    send(b_pid, :release)
    Task.await(a, 2_000)
    Task.await(b, 2_000)

    # A reservation promoted to a new process replaces the old monitor.
    p1 = spawn(fn -> receive do: (:stop -> :ok) end)
    p2 = spawn(fn -> receive do: (:stop -> :ok) end)

    on_exit(fn ->
      send(p1, :stop)
      send(p2, :stop)
    end)

    root2 = root!("writer-lock-pid")
    on_exit(fn -> WriterLock.release("pid-owner") end)

    :ok = WriterLock.set_owners("pid-owner", [root2], p1)
    :ok = WriterLock.set_owners("pid-owner", [root2], p2)

    Process.exit(p1, :kill)
    Process.sleep(50)
    assert {:ok, ["pid-owner"]} = WriterLock.writers(root2)
  end

  test "writer lock recovers registrations after restart and fails closed when stopped" do
    root = root!("writer-lock-recovery-#{System.unique_integer([:positive])}")
    on_exit(fn -> WriterLock.release("recover-test") end)
    :ok = WriterLock.set_owners("recover-test", [root], self())

    old_pid = Process.whereis(WriterLock)
    ref = Process.monitor(old_pid)
    Process.exit(old_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old_pid, _reason}, 2_000
    assert wait_until(fn -> Process.whereis(WriterLock) not in [nil, old_pid] end)
    assert wait_until(fn -> WriterLock.writers(root) == {:ok, ["recover-test"]} end)

    :ok = Supervisor.terminate_child(CodingAgent.Supervisor, WriterLock)

    try do
      assert {:error, :not_running} = WriterLock.writers(root)
      assert {:error, :not_running} = WriterLock.conflicts([root])
      assert {:error, :not_running} = WriterLock.claim("nobody", [root], self())
      assert {:error, :not_running} = WriterLock.set_owners("nobody", [root], self())
    after
      {:ok, _pid} = Supervisor.restart_child(CodingAgent.Supervisor, WriterLock)
    end

    assert wait_until(fn -> WriterLock.writers(root) == {:ok, ["recover-test"]} end)
  end

  test "move refuses fail-closed when the writer lock registry is unavailable" do
    source = workspace_fixture("lock-down-source")
    target = workspace_fixture("lock-down-target")
    id = "lock-down-#{System.unique_integer([:positive])}"
    start_session(id, source.workspace, source.sandboxes)

    :ok = Supervisor.terminate_child(CodingAgent.Supervisor, WriterLock)

    try do
      assert {:error, :writer_lock_unavailable} =
               Session.move(id,
                 workspace: target.workspace,
                 sandboxes: target.sandboxes,
                 on_dirty: :allow
               )
    after
      {:ok, _pid} = Supervisor.restart_child(CodingAgent.Supervisor, WriterLock)
    end

    assert {:ok, current} = Session.state(id)
    assert length(current.bindings) == 1
    assert_writer(source.alpha_root, id)
    refute_writer(target.alpha_root, id)
  end

  test "move accepts a borrowed member outside the workspace root when the shape matches" do
    source_root = CodingAgent.TestScope.declare_window!(root!("borrowed-source"))
    target_root = CodingAgent.TestScope.declare_window!(root!("borrowed-target"))
    ext_root = root!("borrowed-ext")
    File.mkdir_p!(Path.join(source_root, "owned"))
    File.mkdir_p!(Path.join(target_root, "owned"))
    File.mkdir_p!(ext_root)

    borrowed_shape = [
      %{
        "name" => "owned",
        "repo_identity" => "github.com/example/owned",
        "ownership" => "owned",
        "role" => nil,
        "location" => "owned"
      },
      %{
        "name" => "ext",
        "repo_identity" => "github.com/example/ext",
        "ownership" => "borrowed",
        "role" => nil,
        "location" => Path.expand(ext_root)
      }
    ]

    source_workspace =
      Workspace.new(
        name: "borrowed-source@topic",
        project: "demo",
        topic: "topic",
        root: source_root,
        shape: borrowed_shape,
        members: []
      )

    target_workspace =
      Workspace.new(
        name: "borrowed-target@topic",
        project: "demo",
        topic: "topic",
        root: target_root,
        shape: borrowed_shape,
        members: []
      )

    source_sandboxes = [
      Sandbox.from_root(Path.join(source_root, "owned"),
        id: "owned",
        repo: "owned",
        member: "owned",
        name: "owned",
        ownership: "owned"
      ),
      Sandbox.from_root(ext_root,
        id: "ext",
        repo: "ext",
        member: "ext",
        name: "ext",
        ownership: "borrowed"
      )
    ]

    target_sandboxes = [
      Sandbox.from_root(Path.join(target_root, "owned"),
        id: "owned",
        repo: "owned",
        member: "owned",
        name: "owned",
        ownership: "owned"
      ),
      hd(tl(source_sandboxes))
    ]

    id = "borrowed-move-#{System.unique_integer([:positive])}"
    start_session(id, source_workspace, source_sandboxes)

    assert {:ok, moved} =
             Session.move(id,
               workspace: target_workspace,
               sandboxes: target_sandboxes,
               on_dirty: :allow
             )

    assert State.workspace_root(moved) == Path.expand(target_root)
    assert State.sandbox(moved, "ext").root == Path.expand(ext_root)
    assert State.sandbox(moved, "ext").ownership == "borrowed"

    :ok = Session.stop(id)

    assert {:ok, forked} =
             Session.fork(id,
               workspace: source_workspace,
               sandboxes: source_sandboxes,
               on_dirty: :allow
             )

    on_exit(fn -> Session.stop(forked.id) end)
    assert State.sandbox(forked, "ext").root == Path.expand(ext_root)
  end

  test "live fork id collision preserves source and existing session writer locks" do
    source = workspace_fixture("fork-live-collision-source")
    target = workspace_fixture("fork-live-collision-target")
    other = workspace_fixture("fork-live-collision-other")
    id = "fork-collision-source-#{System.unique_integer([:positive])}"
    existing = "fork-collision-existing-#{System.unique_integer([:positive])}"
    start_session(id, source.workspace, source.sandboxes)
    start_session(existing, other.workspace, other.sandboxes)

    assert_writer(source.alpha_root, id)
    assert_writer(other.alpha_root, existing)

    assert {:error, :exists} =
             Session.fork(id,
               id: existing,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    assert_writer(source.alpha_root, id)
    assert_writer(other.alpha_root, existing)
    refute_writer(target.alpha_root, existing)
    refute_writer(target.alpha_root, id)
    assert {:ok, _} = Session.state(id)
    assert {:ok, _} = Session.state(existing)

    assert {:error, :exists} =
             Session.fork(id,
               id: id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    assert_writer(source.alpha_root, id)
    refute_writer(target.alpha_root, id)
  end

  test "fork cleanup stops/deletes a fork when its boundary task is killed mid-fork" do
    source = workspace_fixture("fork-kill-source")
    target = workspace_fixture("fork-kill-target")
    id = "fork-kill-source-#{System.unique_integer([:positive])}"
    fork_id = "fork-kill-child-#{System.unique_integer([:positive])}"
    start_session(id, source.workspace, source.sandboxes)

    {:ok, state} = Session.state(id)

    assert {:ok, fork_state, _meta} =
             Transition.fork(state,
               id: fork_id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    on_exit(fn ->
      WriterLock.release(fork_id)
      Session.stop(fork_id)
    end)

    assert_writer(target.alpha_root, fork_id)
    parent = self()

    slow_copy = fn _, _ ->
      send(parent, {:fork_finalizing, self()})

      receive do
        :release -> :ok
      after
        10_000 -> :ok
      end
    end

    {task, ref} = spawn_monitor(fn -> Session.debug_persist_fork(fork_state, id, slow_copy) end)
    assert_receive {:fork_finalizing, ^task}, 2_000
    assert {:ok, _} = Session.state(fork_id)
    assert {:ok, _} = Store.load(fork_id)

    Process.exit(task, :kill)
    assert_receive {:DOWN, ^ref, :process, ^task, :killed}, 1_000

    assert wait_until(fn -> Session.state(fork_id) == {:error, :not_found} end)
    assert wait_until(fn -> Store.load(fork_id) == {:error, :enoent} end)

    assert wait_until(fn ->
             case WriterLock.writers(target.alpha_root) do
               {:ok, writers} -> fork_id not in writers
               _ -> false
             end
           end)
  end

  test "fork cleanup stops a started process when an exception happens after resume" do
    source = workspace_fixture("fork-late-error-source")
    target = workspace_fixture("fork-late-error-target")
    id = "fork-late-error-source-#{System.unique_integer([:positive])}"
    fork_id = "fork-late-error-child-#{System.unique_integer([:positive])}"
    start_session(id, source.workspace, source.sandboxes)

    {:ok, state} = Session.state(id)

    assert {:ok, fork_state, _meta} =
             Transition.fork(state,
               id: fork_id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    on_exit(fn ->
      WriterLock.release(fork_id)
      Session.stop(fork_id)
    end)

    assert_writer(target.alpha_root, fork_id)

    assert {:error, {:fork_failed, "boom"}} =
             Session.debug_persist_fork(fork_state, id, fn _, _ -> raise "boom" end)

    assert {:error, :enoent} = Store.load(fork_id)
    assert {:error, :not_found} = Session.state(fork_id)
    refute_writer(target.alpha_root, fork_id)
  end

  test "store rename/delete carries binding-scoped scratch after a move" do
    source = workspace_fixture("rename-binding-scratch-source")
    target = workspace_fixture("rename-binding-scratch-target")
    id = "rename-binding-#{System.unique_integer([:positive])}"
    new_id = id <> "-renamed"
    start_session(id, source.workspace, source.sandboxes)

    assert {:ok, moved} =
             Session.move(id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               on_dirty: :allow
             )

    old_scratch = State.sandbox(moved, "alpha").scratch
    on_exit(fn -> Scratch.remove_session(new_id) end)
    File.mkdir_p!(old_scratch)
    :ok = Session.stop(id)

    assert {:ok, ^new_id} = Store.rename(id, new_id)
    assert {:ok, stored} = Store.load(new_id)
    new_scratch = State.sandbox(stored, "alpha").scratch
    assert new_scratch != old_scratch
    assert File.dir?(new_scratch)
    refute File.dir?(old_scratch)

    :ok = Store.delete(new_id)
    refute File.dir?(new_scratch)
  end

  test "writer lock table restart repopulates its mirror from the running registry" do
    root = root!("writer-lock-table-#{System.unique_integer([:positive])}")
    on_exit(fn -> WriterLock.release("table-recover") end)
    :ok = WriterLock.set_owners("table-recover", [root], self())

    table = CodingAgent.Core.Workspace.WriterLock.Table
    old_table = Process.whereis(table)
    ref = Process.monitor(old_table)
    Process.exit(old_table, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old_table, _reason}, 2_000
    assert wait_until(fn -> Process.whereis(table) not in [nil, old_table] end)

    assert wait_until(fn ->
             :ets.lookup(WriterLock.Table.table(), "table-recover") != []
           end)

    old_lock = Process.whereis(WriterLock)
    lock_ref = Process.monitor(old_lock)
    Process.exit(old_lock, :kill)
    assert_receive {:DOWN, ^lock_ref, :process, ^old_lock, _reason}, 2_000
    assert wait_until(fn -> Process.whereis(WriterLock) not in [nil, old_lock] end)
    assert wait_until(fn -> WriterLock.writers(root) == {:ok, ["table-recover"]} end)
  end

  defp message_text(%ReqLLM.Message{content: content}) when is_binary(content), do: content

  defp message_text(%ReqLLM.Message{content: content}) when is_list(content) do
    content
    |> Enum.map(fn
      %ReqLLM.Message.ContentPart{text: t} when is_binary(t) -> t
      _ -> ""
    end)
    |> Enum.join("")
  end

  defp message_text(_), do: ""
end
