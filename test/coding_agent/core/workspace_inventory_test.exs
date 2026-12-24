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
