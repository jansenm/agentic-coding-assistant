# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.WorkspaceManifestTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.Config
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.{State, Store, ToolRunner}
  alias CodingAgent.Core.Tools
  alias CodingAgent.Core.Workspace.{Manifest, Resolver}
  alias CodingAgent.Core.Workspace.Sandbox

  setup do
    root =
      System.tmp_dir!()
      |> Path.join("workspace-manifest-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
  end

  defp manifest_data(root) do
    alpha = Path.join(root, "alpha")
    beta = Path.join(root, "beta")
    alpha_git = Path.join(root, "git-alpha")
    alpha_common = Path.join(root, "common-alpha")
    beta_git = Path.join(root, "git-beta")
    beta_common = Path.join(root, "common-beta")

    for dir <- [alpha, beta, alpha_git, alpha_common, beta_git, beta_common] do
      File.mkdir_p!(dir)
    end

    File.write!(Path.join(alpha, "file.txt"), "alpha\n")
    File.write!(Path.join(beta, "file.txt"), "beta\n")

    %{
      "workspace" => "demo@topic",
      "project" => "demo",
      "topic" => "topic",
      "path" => root,
      "marker_path" => Path.join(root, ".gitspace.json"),
      "labels" => ["alpha", "zeta"],
      "description" => "Demo workspace",
      "members" => [
        %{
          "name" => "alpha",
          "repo" => "demo-repo",
          "remote_key" => "github.com/example/demo",
          "ownership" => "owned",
          "role" => "implementation",
          "rel_path" => "alpha",
          "path" => alpha,
          "branch" => "feature/x",
          "ref" => "main",
          "base" => "origin/main",
          "head_sha" => String.duplicate("a", 40),
          "git_dir" => alpha_git,
          "git_common_dir" => alpha_common
        },
        %{
          "name" => "beta",
          "repo" => "other-repo",
          "remote_key" => "github.com/example/other",
          "ownership" => "borrowed",
          "role" => nil,
          "rel_path" => nil,
          "path" => beta,
          "branch" => "main",
          "ref" => "main",
          "base" => nil,
          "head_sha" => String.duplicate("b", 40),
          "git_dir" => beta_git,
          "git_common_dir" => beta_common
        }
      ],
      "shape" => [
        %{
          "name" => "alpha",
          "repo_identity" => "github.com/example/demo",
          "ownership" => "owned",
          "role" => "implementation",
          "location" => "alpha"
        },
        %{
          "name" => "beta",
          "repo_identity" => "github.com/example/other",
          "ownership" => "borrowed",
          "role" => nil,
          "location" => Path.expand(beta)
        }
      ]
    }
  end

  defp envelope(data) do
    Jason.encode!(%{"schema_version" => 1, "ok" => true, "data" => data})
  end

  defp env_runner(entries \\ %{"DEMO_ENV" => "resolved"}) do
    fn target, _env, _cwd ->
      assert is_binary(target)

      {:ok,
       %{
         "schema_version" => 1,
         "ok" => true,
         "data" => %{
           "entries" =>
             Enum.map(entries, fn {key, value} -> %{"key" => key, "value" => value} end)
         }
       }}
    end
  end

  describe "manifest parsing" do
    test "maps the Gitspace manifest into workspace and sandboxes", %{root: root} do
      data = manifest_data(root)

      assert {:ok, %{workspace: workspace, sandboxes: [alpha, beta]}} =
               Manifest.from_json(envelope(data))

      assert workspace.name == "demo@topic"
      assert workspace.project == "demo"
      assert workspace.topic == "topic"
      assert workspace.root == Path.expand(root)
      assert workspace.marker_path == Path.join(root, ".gitspace.json")
      assert workspace.labels == ["alpha", "zeta"]
      assert workspace.description == "Demo workspace"
      assert workspace.members == data["members"]
      assert workspace.shape == data["shape"]
      assert workspace.manifest_hash =~ ~r/^[0-9a-f]{64}$/

      assert alpha.id == "alpha"
      assert alpha.repo == "demo-repo"
      # the repository IDENTITY travels with the member: grants and the
      # prompt key on it, so a fork over the same repos needs no re-approval
      assert alpha.remote_key == "github.com/example/demo"
      assert alpha.ownership == "owned"
      assert alpha.role == "implementation"
      assert alpha.branch == "feature/x"
      assert alpha.ref == "main"
      assert alpha.base == "origin/main"
      assert alpha.git_dir == Path.join(root, "git-alpha")
      assert alpha.git_common_dir == Path.join(root, "common-alpha")
      refute Sandbox.read_only?(alpha)

      assert beta.id == "beta"
      assert beta.repo == "other-repo"
      assert beta.remote_key == "github.com/example/other"
      assert beta.ownership == "borrowed"
      assert Sandbox.read_only?(beta)
    end

    test "manifest_hash is stable across JSON key order", %{root: root} do
      data = manifest_data(root)
      {:ok, a} = Manifest.from_map(%{"schema_version" => 1, "ok" => true, "data" => data})

      reordered =
        data
        |> Map.new(fn {key, value} -> {key, value} end)
        |> reverse_maps()

      {:ok, b} = Manifest.from_map(%{"schema_version" => 1, "ok" => true, "data" => reordered})
      assert a.workspace.manifest_hash == b.workspace.manifest_hash
    end

    test "rejects invalid envelopes, versions and members" do
      error_envelope = %{
        "schema_version" => 1,
        "ok" => false,
        "error" => %{
          "code" => "not_found",
          "message" => "workspace not found",
          "hint" => "run `gitspace doctor reindex`"
        }
      }

      assert {:error, %{code: "not_found", hint: hint}} = Manifest.from_map(error_envelope)
      assert hint =~ "gitspace doctor reindex"

      assert {:error, %{code: :unsupported_manifest_version}} =
               Manifest.from_map(%{"schema_version" => 2, "ok" => true, "data" => %{}})

      assert {:error, %{code: :invalid_manifest}} = Manifest.from_json("not json")

      data = manifest_data(System.tmp_dir!())

      bad_member =
        put_in(data, ["members", Access.at(0), "path"], nil)

      assert {:error, %{code: :invalid_manifest, message: message}} =
               Manifest.from_map(%{"schema_version" => 1, "ok" => true, "data" => bad_member})

      assert message =~ "missing `path`"

      bad_ownership =
        put_in(data, ["members", Access.at(0), "ownership"], "strange")

      assert {:error, %{code: :invalid_manifest, message: ownership_message}} =
               Manifest.from_map(%{
                 "schema_version" => 1,
                 "ok" => true,
                 "data" => bad_ownership
               })

      assert ownership_message =~ "ownership"
    end

    test "compare_shape accepts equal shapes and reports member diffs", %{root: root} do
      a = manifest_data(root)
      b = manifest_data(root)

      assert :ok = Manifest.compare_shape(a["shape"], b["shape"])

      changed = put_in(b, ["shape", Access.at(0), "role"], "research")

      assert {:error, {:workspace_shape_mismatch, [diff]}} =
               Manifest.compare_shape(a["shape"], changed["shape"])

      assert diff.name == "alpha"
      assert diff.source.role == "implementation"
      assert diff.target.role == "research"
    end

    test "a borrowed member is compared by existence and kind" do
      # A borrowed member is a symlink into ANOTHER workspace's checkout: the
      # target decides which directory is borrowed there, so identity spelling
      # and path are not the moving session's business.
      borrowed = fn identity, location ->
        [
          %{
            "name" => "breeze",
            "repo_identity" => identity,
            "ownership" => "borrowed",
            "role" => nil,
            "location" => location
          }
        ]
      end

      source = borrowed.("github.com/Gazler/breeze", "/home/u/breeze/ws/breeze")
      target = borrowed.("breeze", "/home/u/other-topic/breeze")

      assert :ok = Manifest.compare_shape(source, target)

      # …but it must still EXIST on both sides.
      assert {:error, {:workspace_shape_mismatch, [diff]}} =
               Manifest.compare_shape(source, [])

      assert diff.name == "breeze"
      assert diff.target == nil

      # …and owned vs borrowed is still a real difference.
      assert {:error, {:workspace_shape_mismatch, [diff]}} =
               Manifest.compare_shape(source, [
                 %{
                   "name" => "breeze",
                   "repo_identity" => "github.com/Gazler/breeze",
                   "ownership" => "owned",
                   "role" => nil,
                   "location" => "breeze"
                 }
               ])

      assert diff.source.ownership == "borrowed"
      assert diff.target.ownership == "owned"
    end

    test "an owned member is compared on every field" do
      owned = fn identity ->
        [
          %{
            "name" => "gitspace",
            "repo_identity" => identity,
            "ownership" => "owned",
            "role" => nil,
            "location" => "gitspace"
          }
        ]
      end

      # The same checkout path is not enough: an owned member is a worktree
      # this workspace created, and its identity says WHICH repository.
      assert {:error, {:workspace_shape_mismatch, [diff]}} =
               Manifest.compare_shape(
                 owned.("github.com/jansenm/gitspace"),
                 owned.("gitspace")
               )

      assert diff.name == "gitspace"
    end

    test "a borrowed member the SOURCE snapshot predates is not a difference" do
      # The source side is the shape the session captured when it started. A
      # workspace that gained a borrowed member afterwards leaves a stale
      # snapshot behind, and a move must not be refused for a member the
      # session never had — the borrow is read-only and stays where it is.
      only_owned = [
        %{
          "name" => "gitspace",
          "repo_identity" => "github.com/jansenm/gitspace",
          "ownership" => "owned",
          "role" => nil,
          "location" => "gitspace"
        }
      ]

      with_borrow =
        only_owned ++
          [
            %{
              "name" => "breeze",
              "repo_identity" => "github.com/Gazler/breeze",
              "ownership" => "borrowed",
              "role" => nil,
              "location" => "/home/u/breeze/ws/breeze"
            }
          ]

      assert :ok = Manifest.compare_shape(only_owned, with_borrow)

      # The mirror image is a real difference: the target lacks a member the
      # session could see, so that checkout would be gone after the move.
      assert {:error, {:workspace_shape_mismatch, [diff]}} =
               Manifest.compare_shape(with_borrow, only_owned)

      assert diff.name == "breeze"
      assert diff.target == nil

      # An OWNED member missing from the snapshot is still a difference: that
      # is the session's own worktree, not someone else's borrow.
      owned_extra =
        only_owned ++
          [
            %{
              "name" => "extra",
              "repo_identity" => "github.com/example/extra",
              "ownership" => "owned",
              "role" => nil,
              "location" => "extra"
            }
          ]

      assert {:error, {:workspace_shape_mismatch, [diff]}} =
               Manifest.compare_shape(only_owned, owned_extra)

      assert diff.name == "extra"
      assert diff.source == nil
    end
  end

  defp reverse_maps(map) when is_map(map) do
    Map.new(Enum.reverse(Map.to_list(map)), fn {key, value} ->
      {key, reverse_maps(value)}
    end)
  end

  defp reverse_maps(list) when is_list(list), do: Enum.map(list, &reverse_maps/1)
  defp reverse_maps(other), do: other

  describe "resolver" do
    test "uses an explicit manifest map, JSON string or file", %{root: root} do
      data = manifest_data(root)
      json = envelope(data)

      path = Path.join(root, "manifest.json")
      File.write!(path, json)

      assert {:ok, %{source: :manifest, workspace: workspace, sandboxes: [_, _]}} =
               Resolver.resolve(
                 manifest: data,
                 cwd: root,
                 auto_detect: false,
                 gitspace_env_runner: env_runner()
               )

      assert workspace.name == "demo@topic"

      assert {:ok, %{source: :manifest, workspace: ^workspace}} =
               Resolver.resolve(
                 manifest: json,
                 cwd: root,
                 auto_detect: false,
                 gitspace_env_runner: env_runner()
               )

      assert {:ok, %{source: :manifest, workspace: ^workspace}} =
               Resolver.resolve(
                 manifest_path: path,
                 cwd: root,
                 auto_detect: false,
                 gitspace_env_runner: env_runner()
               )

      assert {:ok, %{source: :manifest, workspace: ^workspace}} =
               Resolver.resolve(
                 manifest: path,
                 cwd: root,
                 auto_detect: false,
                 gitspace_env_runner: env_runner()
               )

      assert {:ok, %{source: :manifest, workspace: ^workspace}} =
               Resolver.resolve(
                 env: %{"CODING_AGENT_WORKSPACE_MANIFEST" => path},
                 cwd: root,
                 auto_detect: false,
                 gitspace_env_runner: env_runner()
               )
    end

    test "auto-detects through the host manifest runner", %{root: root} do
      json = envelope(manifest_data(root))

      runner = fn env, cwd ->
        assert cwd == Path.expand(root)
        assert env["GITSPACE_PROJECT"] == "demo"
        {:ok, json}
      end

      assert {:ok, %{source: :manifest, workspace: workspace, sandboxes: [_, _]}} =
               Resolver.resolve(
                 cwd: root,
                 env: %{"GITSPACE_PROJECT" => "demo"},
                 gitspace_runner: runner,
                 gitspace_env_runner: env_runner()
               )

      assert workspace.name == "demo@topic"
    end

    test "falls back to a single-directory session outside Gitspace", %{root: root} do
      runner = fn _env, _cwd -> {:error, :gitspace_unavailable} end

      assert {:ok, %{source: :fallback, workspace: workspace, sandboxes: [sandbox]}} =
               Resolver.resolve(cwd: root, env: %{}, gitspace_runner: runner)

      assert workspace.root == Path.expand(root)
      assert workspace.name == Path.basename(root)
      assert sandbox.root == Path.expand(root)
      assert sandbox.id == "local"

      # An error envelope outside a known Gitspace context also falls back.
      error_runner = fn _env, _cwd ->
        {:ok,
         Jason.encode!(%{
           "schema_version" => 1,
           "ok" => false,
           "error" => %{"code" => "not_found", "message" => "not a workspace"}
         })}
      end

      assert {:ok, %{source: :fallback, workspace: fallback}} =
               Resolver.resolve(cwd: root, env: %{}, gitspace_runner: error_runner)

      assert fallback.root == Path.expand(root)
    end

    test "falls back to GITSPACE_* env context when the manifest CLI is unavailable", %{
      root: root
    } do
      ws_root = Path.join(root, "ws")
      member = Path.join(ws_root, "agent")
      File.mkdir_p!(member)

      env = %{
        "GITSPACE_PROJECT" => "demo",
        "GITSPACE_TOPIC" => "topic",
        "GITSPACE_WORKSPACE" => "demo@topic",
        "GITSPACE_WORKSPACE_PATH" => ws_root,
        "GITSPACE_PATH" => member,
        "GITSPACE_MEMBER" => "agent",
        "GITSPACE_REPO" => "agent-repo",
        "GITSPACE_BRANCH" => "feature/x",
        "GITSPACE_BASE" => "main",
        "GITSPACE_LABELS" => ~s(["zeta","role:implementation","alpha"])
      }

      runner = fn _env, _cwd -> {:error, :gitspace_unavailable} end

      assert {:ok, %{source: :env, workspace: workspace, sandboxes: [sandbox], env: env_map}} =
               Resolver.resolve(
                 cwd: ws_root,
                 env: env,
                 gitspace_runner: runner,
                 gitspace_env_runner: fn _target, _env, _cwd ->
                   flunk("source :env must not resolve gitspace env again")
                 end
               )

      assert env_map == %{}

      assert workspace.name == "demo@topic"
      assert workspace.project == "demo"
      assert workspace.topic == "topic"
      assert workspace.root == Path.expand(ws_root)
      assert workspace.labels == ["alpha", "role:implementation", "zeta"]

      assert sandbox.id == "agent"
      assert sandbox.repo == "agent-repo"
      assert sandbox.root == Path.expand(member)
      assert sandbox.branch == "feature/x"
      assert sandbox.base == "main"
      assert sandbox.role == "implementation"
    end

    test "default host runner consumes the JSON printed by a gitspace executable", %{root: root} do
      data = manifest_data(root)
      manifest_path = Path.join(root, "manifest.json")
      File.write!(manifest_path, envelope(data))

      bin = Path.join(root, "bin")
      File.mkdir_p!(bin)
      shim = Path.join(bin, "gitspace")

      File.write!(
        shim,
        "#!/bin/sh\n" <>
          "if [ \"$1\" = \"env\" ]; then\n" <>
          "  printf '{\"ok\":true,\"schema_version\":1,\"data\":{\"entries\":[{\"key\":\"DEMO_ENV\",\"value\":\"from-cli\"}]}}'\n" <>
          "else\n" <>
          "  cat #{manifest_path}\n" <>
          "fi\n"
      )

      File.chmod!(shim, 0o755)

      old_path = System.get_env("PATH")
      System.put_env("PATH", bin <> ":" <> (old_path || ""))

      on_exit(fn ->
        if old_path,
          do: System.put_env("PATH", old_path),
          else: System.delete_env("PATH")
      end)

      assert {:ok, %{source: :manifest, workspace: workspace, sandboxes: [_, _], env: env_map}} =
               Resolver.resolve(cwd: root, env: System.get_env())

      assert workspace.name == "demo@topic"
      assert env_map["alpha"] == %{"DEMO_ENV" => "from-cli"}

      assert {:ok, %{source: :manifest, workspace: ^workspace}} =
               CodingAgent.CLI.resolve_workspace(workspace_manifest: manifest_path)
    end

    test "surfaces a Gitspace manifest error when the env puts us in a workspace", %{root: root} do
      env = %{"GITSPACE_WORKSPACE" => "demo@topic", "GITSPACE_WORKSPACE_PATH" => root}

      runner = fn _env, _cwd ->
        {:ok,
         Jason.encode!(%{
           "schema_version" => 1,
           "ok" => false,
           "error" => %{
             "code" => "not_found",
             "message" => "gitspace index is not initialized",
             "hint" => "run `gitspace doctor reindex`"
           }
         })}
      end

      assert {:error, %{code: "not_found", hint: hint}} =
               Resolver.resolve(cwd: root, env: env, gitspace_runner: runner)

      assert hint =~ "gitspace doctor reindex"
    end
  end

  describe "end-to-end manifest session" do
    test "manifest becomes the workspace, sandboxes, prompt, listing and tool targets" do
      # Real session: its root must outlive the test (TestScope rule).
      root = CodingAgent.TestScope.root!("manifest-session-root")
      CodingAgent.TestScope.declare_window!(root)
      data = manifest_data(root)
      id = "manifest-session-#{System.unique_integer([:positive])}"

      assert {:ok, %{workspace: workspace, sandboxes: sandboxes, env: env_map}} =
               Resolver.resolve(
                 manifest: envelope(data),
                 cwd: root,
                 auto_detect: false,
                 gitspace_env_runner: env_runner()
               )

      assert env_map["alpha"] == %{"DEMO_ENV" => "resolved"}

      {:ok, _} =
        Session.Supervisor.start_session(
          id: id,
          workspace: workspace,
          sandboxes: sandboxes,
          model: "ollama:test-model",
          test_mode: true
        )

      on_exit(fn -> Session.stop(id) end)

      {:ok, state} = Session.state(id)
      assert State.workspace(state).name == "demo@topic"
      assert State.workspace(state).shape == data["shape"]
      assert Enum.map(State.sandboxes(state), & &1.id) == ["alpha", "beta"]
      assert State.root(state) == Path.expand(Path.join(root, "alpha"))
      assert State.sandbox(state, "beta").ownership == "borrowed"
      assert State.sandbox(state, "beta").profile.shell_mode == :ro

      assert Config.snapshot(State.workspace(state), State.sandbox(state, "alpha")).config[
               "context_window"
             ] == 500_000

      scope = ToolRunner.session_scope(state)
      assert {:ok, alpha, alpha_scope} = Tools.resolve_repo(scope, %{"repo" => "alpha"})
      assert alpha.id == "alpha"
      assert alpha_scope.root == Path.expand(Path.join(root, "alpha"))

      read = Enum.find(Tools.all(scope), &(&1.name == "read_file"))

      assert {:ok, "alpha\n"} =
               ReqLLM.Tool.execute(read, %{"repo" => "alpha", "path" => "file.txt"})

      assert {:ok, "beta\n"} =
               ReqLLM.Tool.execute(read, %{"repo" => "beta", "path" => "file.txt"})

      :ok = Store.save(state)

      assert Enum.any?(Store.list_in(workspace), &(&1.id == id))
      assert Store.list_in(Path.join(root, "alpha")) == []

      [system | _] = ReqLLM.Context.to_list(state.context)
      prompt = Enum.map_join(system.content, "", &(&1.text || ""))
      assert prompt =~ "Workspace: demo@topic"
      assert prompt =~ "repo: alpha"
      assert prompt =~ "repo: beta"
      assert prompt =~ "ownership: borrowed"
    end

    test "consumes a real Gitspace workspace manifest when the sibling source is available" do
      sibling = Path.expand(Path.join(File.cwd!(), "../gitspace"))

      if File.dir?(sibling) and File.exists?(Path.join(sibling, "lib/gitspace/manifest.ex")) do
        {output, status} =
          System.cmd(
            "mix",
            [
              "run",
              "--no-compile",
              "-e",
              ~S|Gitspace.CLI.main(["workspace", "manifest", "--json"])|
            ],
            cd: sibling,
            stderr_to_stdout: true
          )

        if status == 0 and String.starts_with?(String.trim(output), "{") do
          assert {:ok, %{workspace: workspace, sandboxes: sandboxes}} =
                   Manifest.from_json(output)

          assert is_binary(workspace.name) and workspace.name != ""
          assert is_binary(workspace.root)
          assert workspace.members != []
          assert length(sandboxes) == length(workspace.members)
          assert workspace.shape != []

          assert Enum.all?(sandboxes, fn sandbox ->
                   is_binary(sandbox.root) and is_binary(sandbox.git_dir) and
                     is_binary(sandbox.git_common_dir)
                 end)

          assert :ok = Manifest.compare_shape(workspace.shape, workspace.shape)
        end
      end
    end
  end
end
