# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.WorkspaceInventoryTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Control, Session, Workspace}
  alias CodingAgent.Core.Workspace.Inventory

  test "merges gitspace workspace JSON with session-index workspaces and current" do
    root = CodingAgent.TestScope.root!("inventory-merge")
    root = CodingAgent.TestScope.declare_window!(root)
    beta_root = Path.join(root, "beta-work")
    File.mkdir_p!(beta_root)

    beta_workspace =
      Workspace.new(name: "beta@topic", project: "beta", topic: "topic", root: beta_root)

    beta_sandbox = CodingAgent.Core.Workspace.Sandbox.from_root(beta_root, repo: "beta")

    assert {:ok, state} =
             Control.create_session(beta_workspace,
               sandboxes: [beta_sandbox],
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    on_exit(fn ->
      Session.stop(state.id)
      CodingAgent.Core.Session.Store.delete(state.id)
    end)

    json = %{
      "schema_version" => 1,
      "ok" => true,
      "data" => %{
        "workspaces" => [
          %{
            "name" => "alpha@topic",
            "project" => "alpha",
            "topic" => "topic",
            "path" => Path.join(root, "alpha-work"),
            "labels" => ["backend", "owned"],
            "members" => 2,
            "dirty" => 1
          }
        ]
      }
    }

    runner = fn _env, cwd ->
      assert cwd == root
      {:ok, json}
    end

    current = Workspace.new(name: "current@topic", root: Path.join(root, "current-work"))

    entries =
      Control.list_workspace_inventory(
        gitspace_runner: runner,
        cwd: root,
        current: current
      )

    alpha = Enum.find(entries, &(&1.name == "alpha@topic"))
    assert %Inventory.Entry{source: :gitspace, labels: ["backend", "owned"]} = alpha
    assert alpha.member_count == 2
    assert alpha.dirty == 1
    assert alpha.root == Path.expand(Path.join(root, "alpha-work"))

    detailed =
      Inventory.list(
        gitspace_runner: fn _env, _cwd ->
          {:ok,
           %{
             "schema_version" => 1,
             "ok" => true,
             "data" => %{
               "workspaces" => [
                 %{
                   "name" => "alpha@topic",
                   "project" => "alpha",
                   "topic" => "topic",
                   "path" => Path.join(root, "alpha-work"),
                   "members" => 1,
                   "member_details" => [
                     %{
                       "name" => "alpha",
                       "repo" => "alpha",
                       "ownership" => "owned",
                       "branch" => "main",
                       "path" => Path.join(root, "alpha-work/alpha")
                     }
                   ]
                 }
               ]
             }
           }}
        end,
        cwd: root,
        current: nil,
        include_sessions: false,
        include_current: false
      )

    assert [%Inventory.Entry{members: [%{"name" => "alpha"}]}] = detailed

    beta = Enum.find(entries, &(&1.name == "beta@topic"))
    assert %Inventory.Entry{project: "beta", topic: "topic", source: :sessions} = beta
    assert beta.root == Path.expand(beta_root)

    current_entry = Enum.find(entries, &(&1.name == "current@topic"))
    assert %Inventory.Entry{project: "current", topic: "topic", source: :current} = current_entry

    ours =
      entries
      |> Enum.filter(fn entry ->
        is_binary(entry.root) and String.starts_with?(entry.root, Path.expand(root))
      end)
      |> Enum.map(& &1.name)

    assert ours == ["alpha@topic", "beta@topic", "current@topic"]
  end

  test "falls back to session-index workspaces when gitspace is unavailable" do
    root = CodingAgent.TestScope.root!("inventory-fallback")
    root = CodingAgent.TestScope.declare_window!(root)

    entries =
      Inventory.list(
        gitspace_runner: fn _env, _cwd -> {:error, :gitspace_unavailable} end,
        current: Workspace.new(name: "fallback@topic", root: root)
      )

    assert Enum.any?(entries, &(&1.name == "fallback@topic" and &1.source == :current))
  end

  test "can exclude session-index and current entries for the Gitspace workspace navigator" do
    root = CodingAgent.TestScope.root!("inventory-gitspace-only")
    root = CodingAgent.TestScope.declare_window!(root)

    json = %{
      "schema_version" => 1,
      "ok" => true,
      "data" => %{
        "workspaces" => [
          %{
            "name" => "alpha@topic",
            "project" => "alpha",
            "topic" => "topic",
            "path" => Path.join(root, "alpha-work"),
            "members" => 1
          }
        ]
      }
    }

    snapshot =
      Inventory.snapshot(
        gitspace_runner: fn _env, _cwd -> {:ok, json} end,
        cwd: root,
        current: Workspace.new(name: "current@topic", root: root),
        include_sessions: false,
        include_current: false
      )

    assert [%Inventory.Entry{name: "alpha@topic", source: :gitspace}] = snapshot.entries
    assert snapshot.warning == nil

    missing =
      Inventory.snapshot(
        gitspace_runner: fn _env, _cwd -> {:error, :gitspace_unavailable} end,
        cwd: root,
        current: Workspace.new(name: "current@topic", root: root),
        include_sessions: false,
        include_current: false
      )

    assert missing.entries == []
    assert missing.warning =~ "no Gitspace workspaces"
    refute missing.warning =~ "session workspaces"
  end

  test "snapshot surfaces a warning when gitspace is unavailable" do
    root = CodingAgent.TestScope.root!("inventory-warning")
    root = CodingAgent.TestScope.declare_window!(root)

    snapshot =
      Inventory.snapshot(
        gitspace_runner: fn _env, _cwd -> {:error, :gitspace_unavailable} end,
        cwd: root
      )

    assert is_list(snapshot.entries)
    assert snapshot.warning =~ "gitspace CLI unavailable"

    timed_out =
      Inventory.snapshot(
        gitspace_runner: fn _env, _cwd -> {:error, :gitspace_timeout} end,
        cwd: root
      )

    assert timed_out.warning =~ "timed out"
  end

  test "default runner times out a hung gitspace executable" do
    root = CodingAgent.TestScope.root!("inventory-timeout")
    root = CodingAgent.TestScope.declare_window!(root)
    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)
    shim = Path.join(bin, "gitspace")
    File.write!(shim, "#!/bin/sh\nexec sleep 2\n")
    File.chmod!(shim, 0o755)
    old_path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> (old_path || ""))

    on_exit(fn ->
      if old_path,
        do: System.put_env("PATH", old_path),
        else: System.delete_env("PATH")
    end)

    assert {:error, :gitspace_timeout} = Inventory.default_gitspace_runner(%{}, root, 50)
  end

  test "resolve_workspace_context preserves persisted workspace identity and sandboxes" do
    root = CodingAgent.TestScope.root!("inventory-context")
    root = CodingAgent.TestScope.declare_window!(root)
    alpha_root = Path.join(root, "alpha")
    beta_root = Path.join(root, "beta")
    File.mkdir_p!(alpha_root)
    File.mkdir_p!(beta_root)

    workspace =
      Workspace.new(
        name: "ctx@topic",
        project: "ctx",
        topic: "topic",
        root: root,
        gitspace?: true
      )

    sandboxes = [
      CodingAgent.Core.Workspace.Sandbox.from_root(alpha_root,
        id: "alpha",
        repo: "alpha",
        member: "alpha",
        name: "alpha"
      ),
      CodingAgent.Core.Workspace.Sandbox.from_root(beta_root,
        id: "beta",
        repo: "beta",
        member: "beta",
        name: "beta"
      )
    ]

    assert {:ok, state} =
             Control.create_session(workspace,
               sandboxes: sandboxes,
               runtime_env: %{},
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    on_exit(fn ->
      Session.stop(state.id)
      CodingAgent.Core.Session.Store.delete(state.id)
    end)

    entry = %Inventory.Entry{
      name: "ctx@topic",
      project: "ctx",
      topic: "topic",
      root: root,
      member_count: 2,
      source: :sessions
    }

    runner = fn _env, _cwd -> {:error, :gitspace_unavailable} end

    assert {:ok, resolved} =
             Control.resolve_workspace_context(entry,
               env: %{},
               gitspace_runner: runner
             )

    assert resolved.workspace.name == "ctx@topic"
    assert resolved.workspace.project == "ctx"
    assert resolved.workspace.topic == "topic"
    assert length(resolved.sandboxes) == 2
    assert resolved.env == %{}
  end

  test "resolve_workspace_context uses inventory member_details when manifest is unavailable" do
    root = CodingAgent.TestScope.root!("inventory-member-fallback")
    root = CodingAgent.TestScope.declare_window!(root)
    alpha_root = Path.join(root, "alpha")
    beta_root = Path.join(root, "beta")
    File.mkdir_p!(alpha_root)
    File.mkdir_p!(beta_root)

    entry = %Inventory.Entry{
      name: "ctx@topic",
      project: "ctx",
      topic: "topic",
      root: root,
      member_count: 2,
      source: :gitspace,
      members: [
        %{
          "name" => "alpha",
          "repo" => "alpha",
          "ownership" => "owned",
          "branch" => "feature/topic",
          "path" => alpha_root,
          "head_sha" => "aaa"
        },
        %{
          "name" => "beta",
          "repo" => "beta",
          "ownership" => "owned",
          "branch" => "feature/topic",
          "path" => beta_root,
          "head_sha" => "bbb"
        }
      ]
    }

    runner = fn _env, _cwd -> {:error, :gitspace_unavailable} end

    assert {:ok, resolved} =
             Control.resolve_workspace_context(entry, env: %{}, gitspace_runner: runner)

    assert resolved.source == :fallback
    assert resolved.workspace.name == "ctx@topic"
    assert resolved.workspace.project == "ctx"
    assert resolved.workspace.topic == "topic"
    assert length(resolved.workspace.shape) == 2
    assert Enum.map(resolved.sandboxes, & &1.name) |> Enum.sort() == ["alpha", "beta"]

    assert Enum.map(resolved.sandboxes, &Path.expand(&1.root)) |> Enum.sort() == [
             alpha_root,
             beta_root
           ]

    assert Enum.all?(resolved.sandboxes, &(&1.branch == "feature/topic"))
  end

  test "resolve_workspace_context rejects missing roots and unresolvable multi-sandbox shapes" do
    no_root = %Inventory.Entry{name: "ghost@topic", root: nil, source: :gitspace}

    assert {:error, {:missing_workspace_root, "ghost@topic"}} =
             Control.resolve_workspace_context(no_root)

    root = CodingAgent.TestScope.root!("inventory-context-missing")
    root = CodingAgent.TestScope.declare_window!(root)
    File.mkdir_p!(root)

    multi = %Inventory.Entry{
      name: "multi@topic",
      project: "multi",
      topic: "topic",
      root: root,
      member_count: 2,
      source: :gitspace
    }

    runner = fn _env, _cwd -> {:error, :gitspace_unavailable} end

    assert {:error,
            {:workspace_context_unavailable,
             %{name: "multi@topic", expected_sandboxes: 2, found_sandboxes: 1}}} =
             Control.resolve_workspace_context(multi, env: %{}, gitspace_runner: runner)

    plain = %Inventory.Entry{
      name: "plain@topic",
      project: "plain",
      topic: "topic",
      root: root,
      member_count: 1,
      source: :gitspace
    }

    assert {:ok, resolved} =
             Control.resolve_workspace_context(plain, env: %{}, gitspace_runner: runner)

    assert resolved.workspace.name == "plain@topic"
    assert resolved.workspace.project == "plain"
    assert resolved.workspace.topic == "topic"
    assert length(resolved.sandboxes) == 1
  end

  test "a gitspace error envelope yields no gitspace entries" do
    root = CodingAgent.TestScope.root!("inventory-error")
    root = CodingAgent.TestScope.declare_window!(root)

    runner = fn _env, _cwd ->
      {:ok, %{"schema_version" => 1, "ok" => false, "error" => %{"code" => "not_found"}}}
    end

    assert Inventory.list(gitspace_runner: runner, cwd: root, current: nil) == [] or
             Enum.all?(
               Inventory.list(gitspace_runner: runner, cwd: root, current: nil),
               fn entry ->
                 entry.source != :gitspace
               end
             )
  end
end
