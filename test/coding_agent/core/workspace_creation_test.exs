# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.WorkspaceCreationTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Core.{Control, Workspace}
  alias CodingAgent.Core.Workspace.Creation
  alias CodingAgent.Core.Workspace.Creation.{Error, Project, Result}

  @creation_spec %{
    project: "app",
    topic: "feature-x",
    base: "main",
    branch: "feature/x",
    members: ["api", "web"]
  }

  test "builds the gitspace workspace new argv in a stable order" do
    assert {:ok, args} =
             Creation.command(@creation_spec,
               dry_run: true
             )

    assert args == [
             "workspace",
             "new",
             "app@feature-x",
             "--own",
             "api",
             "--own",
             "web",
             "--base",
             "main",
             "--branch",
             "feature/x",
             "--dry-run",
             "--json"
           ]

    assert {:ok, create_args} = Creation.command(@creation_spec)
    refute "--dry-run" in create_args

    assert Creation.command_line(@creation_spec) ==
             "gitspace workspace new app@feature-x --own api --own web --base main --branch feature/x --json"
  end

  test "from workspace maps to the Gitspace --from flag" do
    spec = Map.put(@creation_spec, :from, "app@existing")

    assert {:ok, args} =
             Creation.command(%{spec | base: nil}, dry_run: true)

    assert args == [
             "workspace",
             "new",
             "app@feature-x",
             "--own",
             "api",
             "--own",
             "web",
             "--from",
             "app@existing",
             "--branch",
             "feature/x",
             "--dry-run",
             "--json"
           ]

    assert Creation.command_line(%{spec | base: nil}) =~ "--from app@existing"
  end

  test "lists Gitspace workspaces with their member branches" do
    runner = fn args, _env, _cwd ->
      assert args == ["workspace", "ls", "--json", "--all"]

      {:ok,
       %{
         "schema_version" => 1,
         "ok" => true,
         "data" => %{
           "workspaces" => [
             %{
               "name" => "app@existing",
               "project" => "app",
               "topic" => "existing",
               "path" => "/projects/app/existing",
               "labels" => ["jira"],
               "member_details" => [
                 %{
                   "name" => "api",
                   "repo" => "api",
                   "ownership" => "owned",
                   "branch" => "feature/api",
                   "path" => "/projects/app/existing/api"
                 },
                 %{
                   "name" => "web",
                   "repo" => "web",
                   "ownership" => "owned",
                   "branch" => "feature/web",
                   "path" => "/projects/app/existing/web"
                 }
               ]
             }
           ]
         }
       }}
    end

    assert {:ok, [%Creation.Source{} = workspace]} =
             Control.list_gitspace_workspaces(runner: runner, cwd: "/work")

    assert workspace.name == "app@existing"
    assert workspace.project == "app"
    assert workspace.topic == "existing"
    assert workspace.labels == ["jira"]

    assert Enum.map(workspace.members, &{&1.name, &1.branch}) ==
             [{"api", "feature/api"}, {"web", "feature/web"}]
  end

  test "rejects incomplete creation specs with readable errors" do
    assert {:error, %Error{code: "usage", message: "topic is required"}} =
             Creation.command(%{project: "app", topic: " ", members: ["api"]})

    assert {:error, %Error{message: "topic must not contain @"}} =
             Creation.command(%{project: "app", topic: "a@b", members: ["api"]})

    assert {:error, %Error{message: "select at least one member repository"}} =
             Creation.command(%{project: "app", topic: "x", members: []})

    assert {:error, %Error{message: "project is required"}} =
             Creation.command(%{project: nil, topic: "x", members: ["api"]})
  end

  test "lists gitspace projects with resolvable member repositories" do
    parent = self()

    runner = fn args, env, cwd ->
      send(parent, {:runner, args, env, cwd})

      {:ok,
       %{
         "schema_version" => 1,
         "ok" => true,
         "data" => %{
           "projects" => [
             %{
               "name" => "app",
               "path" => "/projects/app",
               "description" => "Application",
               "branch_template" => "feature/{topic}",
               "default_ref" => "main",
               "repos" => [
                 %{"slug" => "api", "remote_key" => "api", "missing" => false},
                 %{"slug" => nil, "remote_key" => "gone", "missing" => true}
               ],
               "workspaces" => 2
             }
           ]
         }
       }}
    end

    assert {:ok, [project]} =
             Control.list_gitspace_projects(
               runner: runner,
               env: %{"GITSPACE_CONFIG" => "/cfg"},
               cwd: "/work"
             )

    assert %Project{
             name: "app",
             path: "/projects/app",
             description: "Application",
             branch_template: "feature/{topic}",
             default_ref: "main",
             repos: ["api"],
             missing_repos: ["gone"],
             workspaces: 2
           } = project

    assert_receive {:runner, ["project", "ls", "--json"], %{"GITSPACE_CONFIG" => "/cfg"}, "/work"}
  end

  test "preview runs workspace new with --dry-run and normalizes the planned members" do
    parent = self()

    runner = fn args, _env, _cwd ->
      send(parent, {:args, args})

      {:ok,
       %{
         "schema_version" => 1,
         "ok" => true,
         "data" => %{
           "workspace" => "app@feature-x",
           "project" => "app",
           "topic" => "feature-x",
           "path" => "/projects/app/feature-x",
           "marker_path" => "/projects/app/feature-x/.gitspace.json",
           "created" => true,
           "dry_run" => true,
           "base" => "main",
           "labels" => ["jira"],
           "members" => [
             %{
               "repo" => "api",
               "name" => "api",
               "ownership" => "owned",
               "branch" => "feature/x",
               "action" => "create",
               "path" => "/projects/app/feature-x/api"
             }
           ]
         }
       }}
    end

    assert {:ok, %Result{dry_run: true, created: true} = result} =
             Control.preview_workspace_creation(@creation_spec, runner: runner)

    assert result.workspace == "app@feature-x"
    assert [%Creation.Member{repo: "api", branch: "feature/x", action: "create"}] = result.members
    assert_receive {:args, args}
    assert "--dry-run" in args
    assert "--json" in args
  end

  test "create runs without --dry-run and surfaces gitspace error envelopes" do
    parent = self()

    runner = fn args, _env, _cwd ->
      send(parent, {:args, args})

      {:ok,
       %{
         "schema_version" => 1,
         "ok" => false,
         "error" => %{
           "code" => "conflict",
           "message" => "branch 'feature/x' is already checked out",
           "hint" => "use --detach, --branch <new-name>, or --borrow",
           "details" => %{"repo" => "api"}
         }
       }}
    end

    assert {:error, %Error{code: "conflict", message: message, hint: hint, details: details}} =
             Creation.create(@creation_spec, runner: runner)

    assert message =~ "already checked out"
    assert hint =~ "--detach"
    assert details == %{"repo" => "api"}
    assert_receive {:args, args}
    refute "--dry-run" in args
  end

  test "partial dry-run keeps the plan and the error together" do
    runner = fn _args, _env, _cwd ->
      {:ok,
       %{
         "schema_version" => 1,
         "ok" => false,
         "partial" => true,
         "data" => %{
           "workspace" => "app@feature-x",
           "project" => "app",
           "topic" => "feature-x",
           "created" => true,
           "dry_run" => true,
           "members" => [%{"repo" => "api", "action" => "create"}]
         },
         "error" => %{
           "code" => "partial",
           "message" =>
             "app@feature-x could not be planned completely: 1 of 2 member(s) failed: web",
           "details" => %{"failures" => [%{"repo" => "web", "reason" => "missing ref"}]}
         }
       }}
    end

    assert {:error,
            {:partial, %Result{workspace: "app@feature-x", members: [member]}, %Error{} = error}} =
             Creation.preview(@creation_spec, runner: runner)

    assert member.repo == "api"
    assert error.code == "partial"
    assert [%{"repo" => "web"}] = error.details["failures"]
  end

  test "runner failures become normalized errors" do
    assert {:error, %Error{code: "unavailable", message: "gitspace CLI unavailable"}} =
             Creation.list_projects(
               runner: fn _args, _env, _cwd -> {:error, :gitspace_unavailable} end
             )

    assert {:error, %Error{message: "gitspace returned invalid JSON"}} =
             Creation.preview(@creation_spec,
               runner: fn _args, _env, _cwd -> {:ok, "not json"} end
             )
  end

  test "control facade exposes the creation contract" do
    assert {:ok, args} = Control.workspace_creation_command(@creation_spec)
    assert "workspace" in args
    assert function_exported?(Workspace.Creation, :preview, 2)
  end

  test "creation result maps directly to a multi-sandbox workspace context" do
    root = CodingAgent.TestScope.root!("creation-context")
    root = CodingAgent.TestScope.declare_window!(root)
    api_root = Path.join(root, "api")
    web_root = Path.join(root, "web")
    File.mkdir_p!(api_root)
    File.mkdir_p!(web_root)

    result = %Result{
      workspace: "app@feature-x",
      project: "app",
      topic: "feature-x",
      path: root,
      marker_path: Path.join(root, ".gitspace.json"),
      created: true,
      labels: ["jira"],
      description: "Demo",
      members: [
        %Creation.Member{
          repo: "api",
          remote_key: "github.com/example/api",
          name: "api",
          ownership: "owned",
          branch: "feature/x",
          ref: "feature/x",
          head: String.duplicate("a", 40),
          action: "created",
          path: api_root
        },
        %Creation.Member{
          repo: "web",
          remote_key: "github.com/example/web",
          name: "web",
          ownership: "owned",
          branch: "feature/x",
          ref: "feature/x",
          head: String.duplicate("b", 40),
          action: "created",
          path: web_root
        }
      ]
    }

    assert {:ok, resolved} = Control.resolve_workspace_creation_context(result)
    assert resolved.source == :creation
    assert resolved.env == %{}

    assert %Workspace{} = workspace = resolved.workspace
    assert workspace.name == "app@feature-x"
    assert workspace.project == "app"
    assert workspace.topic == "feature-x"
    assert workspace.root == Path.expand(root)
    assert workspace.labels == ["jira"]
    assert workspace.gitspace?
    assert length(workspace.members) == 2
    assert length(workspace.shape) == 2
    assert Enum.all?(workspace.shape, &(is_binary(&1["name"]) and is_binary(&1["repo_identity"])))

    assert Enum.find(workspace.shape, &(&1["name"] == "api"))["repo_identity"] ==
             "github.com/example/api"

    assert [api, web] = Enum.sort_by(resolved.sandboxes, & &1.name)
    assert api.name == "api"
    assert api.repo == "api"
    assert api.root == Path.expand(api_root)
    assert api.branch == "feature/x"
    assert api.ref == "feature/x"
    assert api.head_sha == String.duplicate("a", 40)
    assert web.root == Path.expand(web_root)
  end

  test "creation context rejects results without a path or members" do
    assert {:error, %Error{message: message}} =
             Creation.to_context(%Result{workspace: "app@topic", members: []})

    assert message =~ "has no path"

    assert {:error, %Error{message: message}} =
             Creation.to_context(%Result{workspace: "app@topic", path: "/tmp/x", members: []})

    assert message =~ "has no members"
  end
end
