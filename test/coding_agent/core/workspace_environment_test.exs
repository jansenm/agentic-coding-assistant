# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.WorkspaceEnvironmentTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Control, Workspace}
  alias CodingAgent.Core.Session.{Store, ToolRunner}
  alias CodingAgent.Core.Tools
  alias CodingAgent.Core.Workspace.{Environment, Sandbox}

  setup do
    root =
      System.tmp_dir!()
      |> Path.join("workspace-env-#{System.unique_integer([:positive])}")

    alpha = Path.join(root, "alpha")
    beta = Path.join(root, "beta")
    File.mkdir_p!(alpha)
    File.mkdir_p!(beta)

    workspace =
      Workspace.new(
        name: "demo@topic",
        project: "demo",
        topic: "topic",
        root: root,
        gitspace?: true,
        shape: [
          %{
            "name" => "alpha",
            "repo_identity" => "alpha",
            "ownership" => "owned",
            "location" => "alpha"
          },
          %{
            "name" => "beta",
            "repo_identity" => "beta",
            "ownership" => "owned",
            "location" => "beta"
          }
        ]
      )

    sandboxes = [
      Sandbox.from_root(alpha, id: "alpha", repo: "alpha", member: "alpha", name: "alpha"),
      Sandbox.from_root(beta, id: "beta", repo: "beta", member: "beta", name: "beta")
    ]

    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root, workspace: workspace, sandboxes: sandboxes, alpha: alpha, beta: beta}
  end

  defp env_payload(entries) do
    %{
      "ok" => true,
      "schema_version" => 1,
      "data" => %{
        "entries" => Enum.map(entries, fn {key, value} -> %{"key" => key, "value" => value} end)
      }
    }
  end

  test "resolves gitspace env per member and fails closed on errors", %{
    workspace: workspace,
    sandboxes: sandboxes
  } do
    parent = self()

    runner = fn target, _env, _cwd ->
      send(parent, {:env_target, target})

      {:ok, env_payload([{"WS_MEMBER", target}, {"GITSPACE_ROLE", "implementation"}])}
    end

    assert {:ok, env} =
             Environment.resolve_for_workspace(workspace, sandboxes, gitspace_env_runner: runner)

    assert_received {:env_target, "demo@topic:alpha"}
    assert_received {:env_target, "demo@topic:beta"}
    assert env["alpha"]["WS_MEMBER"] == "demo@topic:alpha"
    assert env["beta"]["WS_MEMBER"] == "demo@topic:beta"

    assert {:error, %{code: :gitspace_env_failed}} =
             Environment.resolve_for_workspace(workspace, sandboxes,
               gitspace_env_runner: fn _target, _env, _cwd -> {:error, :gitspace_unavailable} end
             )

    plain = Workspace.from_root(workspace.root)

    assert {:ok, %{}} =
             Environment.resolve_for_workspace(plain, sandboxes,
               gitspace_env_runner: fn _t, _e, _c ->
                 flunk("plain fallback must not resolve env")
               end
             )
  end

  test "entries gitspace reports from its own process env are not inherited", %{
    workspace: workspace,
    sandboxes: sandboxes
  } do
    runner = fn target, _env, _cwd ->
      {:ok,
       %{
         "ok" => true,
         "data" => %{
           "entries" => [
             %{"key" => "WS_MEMBER", "value" => target, "source" => "workspace .env"},
             %{"key" => "RELEASE_ROOT", "value" => "/opt/my_app", "source" => "process"},
             %{"key" => "ROOTDIR", "value" => "/opt/my_app", "source" => "process"},
             %{"key" => "GITSPACE_MEMBER", "value" => target, "source" => "gitspace"}
           ]
         }
       }}
    end

    assert {:ok, env} =
             Environment.resolve_for_workspace(workspace, sandboxes, gitspace_env_runner: runner)

    assert env["alpha"] == %{
             "WS_MEMBER" => "demo@topic:alpha",
             "GITSPACE_MEMBER" => "demo@topic:alpha"
           }

    assert env["beta"] == %{
             "WS_MEMBER" => "demo@topic:beta",
             "GITSPACE_MEMBER" => "demo@topic:beta"
           }
  end

  test "create_session with a direct Gitspace Workspace resolves runtime env", %{
    workspace: workspace,
    sandboxes: sandboxes
  } do
    parent = self()

    runner = fn target, _env, _cwd ->
      send(parent, {:env_target, target})
      {:ok, env_payload([{"WS_MEMBER", target}])}
    end

    assert {:ok, state} =
             Control.create_session(workspace,
               sandboxes: sandboxes,
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true,
               gitspace_env_runner: runner
             )

    on_exit(fn ->
      Control.stop_session(state.id)
      Store.delete(state.id)
    end)

    assert_received {:env_target, "demo@topic:alpha"}
    assert_received {:env_target, "demo@topic:beta"}
    assert Environment.runtime_env(state.id)["alpha"] == %{"WS_MEMBER" => "demo@topic:alpha"}
    assert Environment.runtime_env(state.id)["beta"] == %{"WS_MEMBER" => "demo@topic:beta"}
  end

  test "attach re-resolves the ephemeral env and stop clears it", %{
    workspace: workspace,
    sandboxes: sandboxes
  } do
    assert {:ok, state} =
             Control.create_session(
               %{workspace: workspace, sandboxes: sandboxes, env: %{}},
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    id = state.id
    on_exit(fn -> Control.stop_session(id) end)
    assert Environment.runtime_env(id) == %{}

    assert :ok = Control.stop_session(id)

    runner = fn target, _env, _cwd ->
      {:ok, env_payload([{"RESUMED", target}])}
    end

    assert {:ok, attached} =
             Control.attach(id,
               gitspace_env_runner: runner,
               test_mode: true
             )

    assert attached.id == id
    assert Environment.runtime_env(id)["alpha"] == %{"RESUMED" => "demo@topic:alpha"}
    assert Environment.runtime_env(id)["beta"] == %{"RESUMED" => "demo@topic:beta"}

    scope = ToolRunner.session_scope(attached)
    shell = Enum.find(Tools.all(scope), &(&1.name == "shell"))

    assert {:ok, out} =
             ReqLLM.Tool.execute(shell, %{
               "repo" => "alpha",
               "command" => "printf '%s' \"$RESUMED\""
             })

    assert out =~ "demo@topic:alpha"

    assert :ok = Control.stop_session(id)
    assert Environment.runtime_env(id) == %{}
  end

  test "env fallback workspaces skip env resolution on resolve/attach/resume", %{
    root: root,
    sandboxes: sandboxes
  } do
    workspace =
      Workspace.new(
        name: "envfb@topic",
        project: "envfb",
        topic: "topic",
        root: root,
        gitspace?: true,
        env_source: :env
      )

    [sandbox | _] = sandboxes
    flunk_runner = fn _target, _env, _cwd -> flunk("env fallback must not call gitspace env") end

    assert {:ok, %{}} =
             Environment.resolve_for_workspace(workspace, [sandbox],
               gitspace_env_runner: flunk_runner
             )

    resolved = %{workspace: workspace, sandboxes: [sandbox], source: :env, env: %{}}

    assert {:ok, %{}} =
             Environment.resolve(resolved, gitspace_env_runner: flunk_runner)

    assert {:ok, state} =
             Control.create_session(workspace,
               sandboxes: [sandbox],
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true,
               gitspace_env_runner: flunk_runner
             )

    id = state.id

    on_exit(fn ->
      Control.stop_session(id)
      Store.delete(id)
    end)

    assert Environment.runtime_env(id) == %{}
    assert :ok = Control.stop_session(id)

    assert {:ok, stored} = Store.load(id)

    assert {:ok, %{}} =
             CodingAgent.Core.Session.env_for_resume(stored,
               gitspace_env_runner: flunk_runner
             )

    assert {:ok, attached} =
             Control.attach(id, gitspace_env_runner: flunk_runner, test_mode: true)

    assert attached.id == id
    assert Environment.runtime_env(id) == %{}

    manifest_workspace = %{workspace | env_source: nil}

    assert {:ok, empty_state} =
             Control.create_session(manifest_workspace,
               sandboxes: [sandbox],
               runtime_env: %{},
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true,
               gitspace_env_runner: flunk_runner
             )

    on_exit(fn ->
      Control.stop_session(empty_state.id)
      Store.delete(empty_state.id)
    end)

    assert Environment.runtime_env(empty_state.id) == %{}
  end

  test "tools see per-sandbox env, and secrets are never persisted", %{
    workspace: workspace,
    sandboxes: sandboxes
  } do
    runtime_env = %{
      "alpha" => %{
        "WS_SECRET" => "alpha-secret-value",
        "GITSPACE_PROJECT" => "demo",
        "GITSPACE_MEMBER" => "alpha"
      },
      "beta" => %{
        "WS_SECRET" => "beta-secret-value",
        "GITSPACE_PROJECT" => "demo",
        "GITSPACE_MEMBER" => "beta"
      }
    }

    assert {:ok, state} =
             Control.create_session(
               %{workspace: workspace, sandboxes: sandboxes, env: runtime_env},
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    id = state.id

    on_exit(fn ->
      Control.stop_session(id)
      Store.delete(id)
    end)

    assert Environment.runtime_env(id) == runtime_env
    refute inspect(state) =~ "alpha-secret-value"
    scope = ToolRunner.session_scope(state)
    shell = Enum.find(Tools.all(scope), &(&1.name == "shell"))

    command = "printf '%s|%s|%s' \"$WS_SECRET\" \"$GITSPACE_MEMBER\" \"$GITSPACE_PROJECT\""

    assert {:ok, alpha_out} =
             ReqLLM.Tool.execute(shell, %{"repo" => "alpha", "command" => command})

    assert alpha_out =~ "alpha-secret-value|alpha|demo"

    assert {:ok, beta_out} = ReqLLM.Tool.execute(shell, %{"repo" => "beta", "command" => command})
    assert beta_out =~ "beta-secret-value|beta|demo"

    # Save through the Store: runtime_env must be stripped from the BLOB and
    # restored sessions must not inherit secret values from disk.
    assert :ok = Store.save(state)
    assert {:ok, loaded} = Store.load(id)
    refute inspect(loaded) =~ "alpha-secret-value"

    for file <- Path.wildcard(Store.path() <> "*") do
      data = File.read!(file)
      refute data =~ "alpha-secret-value"
      refute data =~ "beta-secret-value"
    end

    refute inspect(state.context) =~ "alpha-secret-value"
    refute inspect(Store.display(id)) =~ "alpha-secret-value"
  end
end
