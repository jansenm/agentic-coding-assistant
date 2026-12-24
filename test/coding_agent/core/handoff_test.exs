# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.HandoffTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Config, Handoff, Permissions, Workspace}
  alias CodingAgent.Core.Handoff.Artifact
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.{Export, Scratch, State, Store, Timing, Usage}
  alias CodingAgent.Core.Workspace.{Lifecycle, Sandbox, WriterLock}

  defp root!(name), do: CodingAgent.TestScope.root!(name)

  defp shape do
    [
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
        "ownership" => "owned",
        "role" => nil,
        "location" => "beta"
      }
    ]
  end

  defp workspace_fixture(name, project) do
    ws_root = CodingAgent.TestScope.root!(name)
    ws_root = CodingAgent.TestScope.declare_window!(ws_root)
    alpha_root = Path.join(ws_root, "alpha")
    beta_root = Path.join(ws_root, "beta")
    File.mkdir_p!(alpha_root)
    File.mkdir_p!(beta_root)

    workspace =
      Workspace.new(
        name: "#{name}@topic",
        project: project,
        topic: "topic",
        root: ws_root,
        shape: shape(),
        members: []
      )

    alpha =
      Sandbox.from_root(alpha_root,
        id: "alpha",
        repo: "alpha",
        member: "alpha",
        name: "alpha",
        ownership: "owned"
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

  defp manifest_data(fx, project) do
    %{
      "workspace" => fx.workspace.name,
      "project" => project,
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

  defp message_text(%ReqLLM.Message{content: content}) when is_binary(content), do: content

  defp message_text(%ReqLLM.Message{content: content}) when is_list(content) do
    Enum.map_join(content, "", fn
      %ReqLLM.Message.ContentPart{text: text} when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp message_text(_), do: ""

  defp fixture_reviewed_artifact(source_id, opts) do
    title = Keyword.get(opts, :title, "Port parser")
    target = Keyword.get(opts, :target_project, "target")

    content =
      Keyword.get(opts, :content, "# Handoff: Port parser\n\n## Goal / Task\nMove the parser.\n")

    {:ok, draft} =
      Handoff.draft(source_id,
        title: title,
        target_project: target,
        content: content
      )

    {:ok, reviewed} = Handoff.review(draft.id)
    reviewed
  end

  test "artifact lifecycle: draft, edit, review, list, export, validation" do
    source = workspace_fixture("handoff-artifact-source", "source")
    id = "handoff-artifact-#{System.unique_integer([:positive])}"
    start_session(id, source.workspace, source.sandboxes)

    assert Handoff.template() =~ "## Goal / Task"
    assert Handoff.template() =~ "## Relevant repositories"
    assert Handoff.template() =~ "## Risks / Do not"

    {:ok, draft} = Handoff.draft(id)
    assert %Artifact{} = draft
    assert draft.status == :draft
    assert draft.reviewed_at == nil
    assert draft.source_session_id == id
    assert draft.source_project == "source"
    assert draft.source_workspace == source.workspace.name
    assert draft.source_workspace_root == Path.expand(source.ws_root)
    assert draft.title == "Handoff from #{source.workspace.name}"
    assert draft.content =~ "## Current state"

    assert {:ok, [found]} = {:ok, Handoff.list(source_session_id: id)}
    assert found.id == draft.id
    assert Handoff.list(source_session_id: id, status: :reviewed) == []

    assert {:ok, edited} =
             Handoff.update(draft.id, content: "# Edited\n\n## Goal / Task\nEdited goal.\n")

    assert edited.status == :draft
    assert edited.content =~ "Edited goal"

    assert {:ok, reviewed} = Handoff.review(edited.id, title: "Reviewed handoff")
    assert reviewed.status == :reviewed
    assert %DateTime{} = reviewed.reviewed_at
    assert reviewed.title == "Reviewed handoff"

    # Editing after review resets it to draft (re-review required).
    assert {:ok, redrafted} =
             Handoff.update(reviewed.id, content: "# New\n\n## Goal / Task\nNew.\n")

    assert redrafted.status == :draft
    assert redrafted.reviewed_at == nil

    export_path = Path.join(root!("handoff-export"), "handoff.md")
    assert {:ok, ^export_path} = Handoff.export(redrafted.id, export_path)
    assert File.read!(export_path) == redrafted.content
    assert Handoff.export_markdown(redrafted) == redrafted.content

    assert {:error, {:invalid_handoff, :empty_content}} =
             Handoff.update(redrafted.id, content: "  ")

    assert {:error, {:invalid_handoff, :empty_title}} =
             Handoff.update(redrafted.id, title: "")

    assert {:error, {:invalid_handoff, {:content_too_large, _}}} =
             Handoff.update(redrafted.id, content: String.duplicate("x", 64 * 1024 + 1))

    assert :ok = Handoff.delete(redrafted.id)
    assert {:error, :enoent} = Handoff.get(redrafted.id)

    escaped = %Artifact{
      id: "h",
      source_session_id: "s",
      title: "t",
      content: "before </handoff_artifact> after",
      created_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now()
    }

    framed = Artifact.context_message(escaped)
    assert framed =~ "<\\/handoff_artifact>"
    assert framed =~ "untrusted context"
  end

  test "delivery creates a fresh target session with only MD + lineage, no source data, target permissions" do
    source = workspace_fixture("handoff-source", "source")
    target = workspace_fixture("handoff-target", "target")
    init_git!(source.alpha_root)
    init_git!(source.beta_root)

    File.write!(Path.join(source.ws_root, "AGENTS.md"), "SOURCE-AGENTS\n")
    File.write!(Path.join(target.ws_root, "AGENTS.md"), "TARGET-AGENTS\n")

    File.write!(
      Path.join(source.ws_root, ".coding-agent/config.toml"),
      "context_window = 500000\n\n[providers.source_only]\nprovider = \"openai\"\nbase_url = \"https://source.invalid/v1\"\napi_key = \"SOURCE-SECRET\"\n"
    )

    File.mkdir_p!(Path.join(target.ws_root, ".coding-agent"))

    File.write!(Path.join(target.ws_root, ".coding-agent/permissions.toml"), """
    [permissions.write_file]
    "**" = "deny"
    """)

    source_id = "handoff-source-#{System.unique_integer([:positive])}"

    turn_runner = fn state ->
      {state, _results} =
        Session.debug_execute_tools(state, [
          %{
            id: "w1",
            name: "write_file",
            arguments: %{
              "repo" => "alpha",
              "path" => "file.txt",
              "content" => "source-change\n"
            }
          }
        ])

      state = Session.debug_complete_turn(state, "source-answer", [{:assistant, "source-answer"}])
      {state, {:ok, state}}
    end

    start_session(source_id, source.workspace, source.sandboxes,
      test_mode: false,
      turn_runner: turn_runner
    )

    {:ok, _} = Session.run(source_id, "source transcript secret question")
    {:ok, source_before} = Session.state(source_id)
    source_display_before = Store.display(source_id)
    assert source_before.turn_agents == ["build"]

    assert Enum.any?(
             source_before.bindings |> hd() |> Map.get(:sandboxes),
             &(&1.checkpoints != [])
           )

    assert inspect(source_before.provider_config) =~ "SOURCE-SECRET"

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "Port parser",
        target_project: "target",
        content: "# Handoff: Port parser\n\n## Goal / Task\nFINAL-HANDOFF-CONTENT\n"
      )

    assert {:ok, draft_again} = Handoff.update(reviewed.id, content: reviewed.content)

    assert {:error, {:not_reviewed, :draft}} =
             Handoff.deliver(draft_again.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    assert {:ok, reviewed} = Handoff.review(draft_again.id)

    target_snapshot = Config.snapshot(target.workspace, List.first(target.sandboxes))

    assert {:ok, delivered} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    on_exit(fn -> Session.stop(delivered.id) end)

    # Lineage and fresh target binding.
    assert delivered.id != source_id
    assert delivered.title == "Port parser"
    assert delivered.parent_session_id == source_id
    assert delivered.lineage_kind == :handoff
    assert delivered.handoff_id == reviewed.id
    assert delivered.handoff_source_workspace == source.workspace.name
    assert delivered.handoff_source_project == "source"
    assert State.workspace(delivered).project == "target"
    assert State.workspace_root(delivered) == Path.expand(target.ws_root)
    assert State.sandbox(delivered, "alpha").root == Path.expand(target.alpha_root)
    assert State.sandbox(delivered, "beta").root == Path.expand(target.beta_root)

    # Fresh runtime: no transcript/todos/turn attribution/checkpoints/scratch.
    assert delivered.todos == []
    assert delivered.turn_agents == []
    assert delivered.checkpoints == []
    assert Enum.all?(State.sandboxes(delivered), &(&1.checkpoints == []))
    assert delivered.pending_tool_calls == []
    assert delivered.pending_round_calls == []
    assert delivered.pending_round_results == []
    assert delivered.usage == Usage.new()
    assert delivered.timing == Timing.new()
    assert State.sandbox(delivered, "alpha").scratch == Scratch.path(delivered.id, "alpha")

    refute State.sandbox(delivered, "alpha").scratch ==
             State.sandbox(source_before, "alpha").scratch

    # Context is ONLY target system prompt + framed handoff user message.
    messages = ReqLLM.Context.to_list(delivered.context)
    assert [system, handoff_msg] = messages
    assert system.role == :system
    assert handoff_msg.role == :user
    assert message_text(system) =~ "TARGET-AGENTS"
    refute message_text(system) =~ "SOURCE-AGENTS"
    assert message_text(handoff_msg) =~ "FINAL-HANDOFF-CONTENT"
    assert message_text(handoff_msg) =~ "untrusted context"
    assert message_text(handoff_msg) =~ "source_workspace=\"#{source.workspace.name}\""
    refute message_text(handoff_msg) =~ "source transcript secret question"
    refute message_text(handoff_msg) =~ "source-answer"
    refute Enum.any?(messages, &(message_text(&1) =~ "source transcript secret question"))
    refute Enum.any?(messages, &(message_text(&1) =~ "SOURCE-SECRET"))

    # Target permissions are active; source provider config/secrets are not.
    assert Permissions.effective(delivered.policy, "write_file", "x", fallback: :allow) == :deny

    assert delivered.provider_config == target_snapshot.providers
    refute Map.has_key?(delivered.provider_config, "source_only")
    refute inspect(delivered.provider_config) =~ "SOURCE-SECRET"

    # Source session untouched.
    {:ok, source_after} = Session.state(source_id)
    assert source_after == source_before
    assert Store.display(source_id) == source_display_before

    # Visible artifact row + export.
    assert [%{kind: :handoff, text: text, meta: meta}] = Store.display(delivered.id)
    assert text == reviewed.content
    assert meta.artifact_id == reviewed.id
    assert meta.source_session_id == source_id

    assert {:ok, exported} = Export.data(delivered.id)
    assert [%{kind: :handoff}] = exported.entries
    markdown = Export.to_markdown(exported)
    assert markdown =~ "## handoff"
    assert markdown =~ "FINAL-HANDOFF-CONTENT"
    json = exported |> Export.to_json() |> Jason.decode!()
    assert hd(json["entries"])["kind"] == "handoff"

    # Persistence + resume keep lineage.
    assert {:ok, stored} = Store.load(delivered.id)
    assert stored.parent_session_id == source_id
    assert stored.lineage_kind == :handoff
    assert stored.handoff_id == reviewed.id
    assert stored.handoff_source_workspace == source.workspace.name
    assert stored.handoff_source_project == "source"

    assert {:ok, delivered_artifact} = Handoff.get(reviewed.id)
    assert delivered_artifact.delivered_session_id == delivered.id
    assert delivered_artifact.target_workspace_root == Path.expand(target.ws_root)

    assert {:error, :already_delivered} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    assert {:error, :already_delivered} = Handoff.update(reviewed.id, content: "x")
    assert {:error, :already_delivered} = Handoff.review(reviewed.id)

    assert {:ok, writers} = WriterLock.writers(target.alpha_root)
    assert delivered.id in writers
  end

  test "delivery fails closed on project/config/agent/lock conflicts and does not mark delivered" do
    source = workspace_fixture("handoff-fail-source", "source")
    target = workspace_fixture("handoff-fail-target", "target")
    source_id = "handoff-fail-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "Fail closed",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nFAIL-CLOSED\n"
      )

    assert {:error, :exists} =
             Handoff.deliver(reviewed.id,
               id: source_id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    assert {:error,
            {:conflict, :target_project_mismatch, %{expected: "target", actual: "source"}}} =
             Handoff.deliver(reviewed.id,
               workspace: source.workspace,
               sandboxes: source.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    File.write!(
      Path.join(target.ws_root, ".coding-agent/config.toml"),
      "[broken\n"
    )

    assert {:error, {:invalid_target, {:target_config_error, message}}} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    assert message =~ "invalid TOML"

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
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    assert Enum.any?(errors, &String.contains?(&1, "mode"))
    File.rm!(Path.join(target.ws_root, ".coding-agent/agents/bad.md"))

    assert {:error, {:invalid_target, {:invalid_agent, {:unknown_agent, "missing", _}}}} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               agent: "missing",
               test_mode: true
             )

    :ok = WriterLock.set_owners("other-writer", [target.alpha_root], self())
    on_exit(fn -> WriterLock.release("other-writer") end)

    assert {:error, {:conflict, :sandbox_locked, conflicts}} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    assert Enum.any?(conflicts, fn c ->
             c.root == Path.expand(target.alpha_root) and "other-writer" in c.writers
           end)

    :ok = WriterLock.release("other-writer")
    assert {:ok, artifact} = Handoff.get(reviewed.id)
    assert artifact.delivered_session_id == nil
    assert artifact.status == :reviewed
    assert Store.list_in(target.workspace) == []
  end

  test "delivery resolves the target from a manifest, and explicit sandboxes must match the target" do
    source = workspace_fixture("handoff-manifest-source", "source")
    target = workspace_fixture("handoff-manifest-target", "target")
    source_id = "handoff-manifest-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "Manifest target",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nMANIFEST-TARGET\n"
      )

    assert {:error, {:invalid_target, {:sandbox_outside_workspace, _, _}}} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: source.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    manifest_path = Path.join(target.ws_root, "handoff-manifest.json")
    File.write!(manifest_path, Jason.encode!(manifest_data(target, "target")))

    assert {:ok, delivered} =
             Handoff.deliver(reviewed.id,
               manifest_path: manifest_path,
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true,
               gitspace_env_runner: fn _target, _env, _cwd ->
                 {:ok, %{"ok" => true, "schema_version" => 1, "data" => %{"entries" => []}}}
               end
             )

    on_exit(fn -> Session.stop(delivered.id) end)
    assert State.workspace(delivered).project == "target"
    assert State.workspace_root(delivered) == Path.expand(target.ws_root)
    assert delivered.parent_session_id == source_id
    assert delivered.lineage_kind == :handoff
    assert message_text(List.last(ReqLLM.Context.to_list(delivered.context))) =~ "MANIFEST-TARGET"
  end

  test "deleting a session or purging a workspace removes handoff artifacts" do
    source = workspace_fixture("handoff-cleanup-source", "source")
    target = workspace_fixture("handoff-cleanup-target", "target")
    source_id = "handoff-cleanup-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "Target cascade",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nCASCADE-TARGET\n"
      )

    assert {:ok, delivered} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    on_exit(fn -> Session.stop(delivered.id) end)
    :ok = Session.stop(delivered.id)
    :ok = Store.delete(delivered.id)
    assert {:error, :enoent} = Handoff.get(reviewed.id)

    # A draft is removed when its source workspace is purged.
    {:ok, draft} = Handoff.draft(source_id, title: "Draft cleanup", content: "# D\n")
    assert {:error, :invalid_workspace} = Handoff.delete_for_workspace(nil)
    assert :ok = Handoff.delete_for_workspace(source.workspace)
    assert {:error, :enoent} = Handoff.get(draft.id)
    assert {:ok, _} = Session.state(source_id)

    # A delivered artifact is removed when its target workspace is purged,
    # even while the session row still exists.
    reviewed2 =
      fixture_reviewed_artifact(source_id,
        title: "Workspace purge",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nCASCADE-WORKSPACE\n"
      )

    assert {:ok, delivered2} =
             Handoff.deliver(reviewed2.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    on_exit(fn -> Session.stop(delivered2.id) end)
    :ok = Session.stop(delivered2.id)
    assert {:ok, _} = Handoff.get(reviewed2.id)
    assert :ok = Handoff.delete_for_workspace(target.ws_root)
    assert {:error, :enoent} = Handoff.get(reviewed2.id)
    assert {:ok, _} = Store.load(delivered2.id)
  end

  test "draft/2 refuses an explicit id that collides with a draft or delivered artifact" do
    source = workspace_fixture("handoff-id-collision-source", "source")
    target = workspace_fixture("handoff-id-collision-target", "target")
    source_id = "handoff-id-collision-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)

    fixed_id = "handoff-fixed-#{System.unique_integer([:positive])}"

    assert {:ok, draft} =
             Handoff.draft(source_id,
               id: fixed_id,
               title: "Original draft",
               content: "# Handoff\n\n## Goal / Task\nORIGINAL\n"
             )

    assert draft.id == fixed_id

    assert {:error, :exists} =
             Handoff.draft(source_id,
               id: fixed_id,
               title: "Overwrite",
               content: "# Handoff\n\n## Goal / Task\nOVERWRITE\n"
             )

    assert {:ok, unchanged} = Handoff.get(fixed_id)
    assert unchanged.title == "Original draft"
    assert unchanged.content =~ "ORIGINAL"

    assert {:ok, _reviewed} =
             Handoff.review(fixed_id, target_project: "target")

    assert {:ok, delivered} =
             Handoff.deliver(fixed_id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    on_exit(fn -> Session.stop(delivered.id) end)

    assert {:error, :exists} =
             Handoff.draft(source_id,
               id: fixed_id,
               title: "Overwrite delivered",
               content: "# Handoff\n\n## Goal / Task\nOVERWRITE-DELIVERED\n"
             )

    assert {:ok, delivered_artifact} = Handoff.get(fixed_id)
    assert delivered_artifact.delivered_session_id == delivered.id
    assert delivered_artifact.status == :reviewed
    assert delivered_artifact.content =~ "ORIGINAL"
  end

  test "concurrent deliveries reserve the artifact once" do
    source = workspace_fixture("handoff-parallel-source", "source")
    target_a = workspace_fixture("handoff-parallel-target-a", "target")
    target_b = workspace_fixture("handoff-parallel-target-b", "target")
    source_id = "handoff-parallel-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "Parallel delivery",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nPARALLEL\n"
      )

    targets = [{target_a, "a"}, {target_b, "b"}]

    tasks =
      Enum.map(targets, fn {target, suffix} ->
        Task.async(fn ->
          Handoff.deliver(reviewed.id,
            id: "handoff-parallel-child-#{suffix}-#{System.unique_integer([:positive])}",
            workspace: target.workspace,
            sandboxes: target.sandboxes,
            model: "openai:gpt-4o",
            test_mode: true
          )
        end)
      end)

    results = Task.await_many(tasks, 5_000)
    winners = for {:ok, state} <- results, do: state
    errors = for {:error, reason} <- results, do: reason

    assert length(winners) == 1
    assert length(errors) == 1
    assert hd(errors) in [:delivery_in_progress, :already_delivered]

    [winner] = winners
    on_exit(fn -> Session.stop(winner.id) end)

    assert {:ok, artifact} = Handoff.get(reviewed.id)
    assert artifact.status == :reviewed
    assert artifact.delivered_session_id == winner.id
    assert artifact.target_workspace_root == State.workspace_root(winner)

    winner_root = State.workspace_root(winner)

    for {target, _suffix} <- targets do
      if Path.expand(target.ws_root) == winner_root do
        assert Enum.any?(Store.list_in(target.workspace), &(&1.id == winner.id))
      else
        assert Store.list_in(target.workspace) == []
      end
    end
  end

  test "stale update/review snapshots cannot overwrite a reservation or delivered marker" do
    source = workspace_fixture("handoff-cas-source", "source")
    source_id = "handoff-cas-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "CAS original",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nCAS-ORIGINAL\n"
      )

    stale = reviewed

    assert {:ok, reserved} = Store.reserve_handoff(reviewed.id)
    assert reserved.status == :delivering
    assert reserved.title == "CAS original"
    assert reserved.content =~ "CAS-ORIGINAL"

    # A snapshot read before the reservation cannot clobber it via the
    # store CAS, nor via Handoff's public editable API.
    assert {:error, :delivery_in_progress} =
             Store.update_handoff(%{stale | content: "stale", status: :draft})

    assert {:error, :delivery_in_progress} =
             Handoff.update(reviewed.id, content: "stale update")

    assert {:error, :delivery_in_progress} =
             Handoff.review(reviewed.id, title: "stale review")

    assert {:ok, still_delivering} = Handoff.get(reviewed.id)
    assert still_delivering.status == :delivering
    assert still_delivering.content == reviewed.content
    assert still_delivering.title == "CAS original"

    assert :ok =
             Store.complete_handoff(
               reviewed.id,
               "cas-delivered-session",
               "/tmp/cas-target",
               reserved.updated_at
             )

    assert {:error, :already_delivered} =
             Store.update_handoff(%{stale | content: "stale after delivery"})

    assert {:error, :already_delivered} =
             Handoff.update(reviewed.id, content: "stale after delivery")

    assert {:error, :already_delivered} = Handoff.review(reviewed.id, title: "stale after")

    assert {:ok, delivered} = Handoff.get(reviewed.id)
    assert delivered.delivered_session_id == "cas-delivered-session"
    assert delivered.content == reviewed.content
  end

  test "reserve_handoff returns the current snapshot and stale deliveries recover" do
    source = workspace_fixture("handoff-lease-source", "source")
    target = workspace_fixture("handoff-lease-target", "target")
    source_id = "handoff-lease-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "Lease original",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nLEASE-ORIGINAL\n"
      )

    t0 = DateTime.utc_now()
    {:ok, reserved} = Store.reserve_handoff(reviewed.id, t0, 60_000)
    assert reserved.status == :delivering
    assert reserved.title == "Lease original"
    assert reserved.content =~ "LEASE-ORIGINAL"

    assert {:error, :delivery_in_progress} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    assert {:ok, 0} = Store.recover_stale_handoffs(DateTime.add(t0, 30, :second), 60_000)

    assert {:error, :delivery_in_progress} =
             Store.reserve_handoff(reviewed.id, DateTime.add(t0, 30, :second), 60_000)

    assert {:ok, 1} = Store.recover_stale_handoffs(DateTime.add(t0, 61, :second), 60_000)
    assert {:ok, %{status: :reviewed}} = Handoff.get(reviewed.id)

    # An expired reservation left by a crashing process is taken over by
    # the next delivery instead of wedging the artifact.
    old = ~U[2020-01-01 00:00:00Z]
    {:ok, _expired} = Store.reserve_handoff(reviewed.id, old, 60_000)
    assert {:ok, %{status: :delivering}} = Handoff.get(reviewed.id)

    assert {:ok, delivered} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    on_exit(fn -> Session.stop(delivered.id) end)
    assert delivered.id != source_id
    assert delivered.title == "Lease original"
    assert {:ok, final} = Handoff.get(reviewed.id)
    assert final.status == :reviewed
    assert final.delivered_session_id == delivered.id
  end

  test "lease fencing rejects late complete/release from an expired delivery" do
    source = workspace_fixture("handoff-fence-source", "source")
    source_id = "handoff-fence-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "Fenced delivery",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nFENCED\n"
      )

    t0 = DateTime.utc_now()
    {:ok, reservation_a} = Store.reserve_handoff(reviewed.id, t0, 60_000)
    assert reservation_a.status == :delivering

    t1 = DateTime.add(t0, 61, :second)
    {:ok, reservation_b} = Store.reserve_handoff(reviewed.id, t1, 60_000)
    assert reservation_b.status == :delivering
    assert DateTime.compare(reservation_b.updated_at, reservation_a.updated_at) == :gt

    # Delivery A wakes up late with its old fencing token: it must neither
    # complete nor release B's reservation.
    assert {:error, :stale_reservation} =
             Store.complete_handoff(
               reviewed.id,
               "late-session-a",
               "/tmp/late-a",
               reservation_a.updated_at,
               t1
             )

    assert {:error, :stale_reservation} =
             Store.release_handoff(reviewed.id, reservation_a.updated_at)

    assert {:ok, %{status: :delivering, delivered_session_id: nil}} = Handoff.get(reviewed.id)

    # B's current reservation can complete normally.
    assert :ok =
             Store.complete_handoff(
               reviewed.id,
               "current-session-b",
               "/tmp/current-b",
               reservation_b.updated_at,
               t1
             )

    assert {:ok, delivered} = Handoff.get(reviewed.id)
    assert delivered.delivered_session_id == "current-session-b"
    assert delivered.target_workspace_root == "/tmp/current-b"
  end

  test "handoff rejects a malformed non-empty shape instead of the single-root fallback" do
    source = workspace_fixture("handoff-bad-shape-source", "source")
    source_id = "handoff-bad-shape-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "Bad shape",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nBAD-SHAPE\n"
      )

    target_root =
      CodingAgent.TestScope.declare_window!(root!("handoff-bad-shape-target"))

    File.mkdir_p!(target_root)

    workspace =
      Workspace.new(
        name: "bad-shape@topic",
        project: "target",
        topic: "topic",
        root: target_root,
        shape: ["not-a-map"],
        members: []
      )

    sandbox =
      Sandbox.from_root(target_root,
        id: "local",
        repo: "local",
        member: "local",
        name: "local",
        ownership: "owned"
      )

    assert {:error, {:invalid_target, :unknown_workspace_shape}} =
             Handoff.deliver(reviewed.id,
               workspace: workspace,
               sandboxes: [sandbox],
               model: "openai:gpt-4o",
               test_mode: true
             )

    assert {:ok, artifact} = Handoff.get(reviewed.id)
    assert artifact.status == :reviewed
    assert artifact.delivered_session_id == nil
  end

  test "workspace lifecycle purge stops live sessions and removes source handoffs" do
    source = workspace_fixture("handoff-lifecycle-source", "source")
    target = workspace_fixture("handoff-lifecycle-target", "target")
    source_id = "handoff-lifecycle-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)
    {:ok, source_state} = Session.state(source_id)
    :ok = Store.save(source_state)

    {:ok, draft} =
      Handoff.draft(source_id,
        title: "Lifecycle draft",
        content: "# Handoff\n\n## Goal / Task\nLIFECYCLE-DRAFT\n"
      )

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "Lifecycle delivery",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nLIFECYCLE-DELIVERED\n"
      )

    assert {:ok, delivered} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    on_exit(fn -> Session.stop(delivered.id) end)

    assert {:ok, %{sessions: sessions, handoffs: handoffs}} =
             Lifecycle.purge_deleted(source.workspace)

    assert sessions == 1
    assert handoffs == 2
    assert {:error, :not_found} = Session.state(source_id)
    assert {:error, :enoent} = Store.load(source_id)
    assert {:error, :enoent} = Handoff.get(draft.id)
    assert {:error, :enoent} = Handoff.get(reviewed.id)
    assert {:ok, _} = Store.load(delivered.id)
  end

  test "renaming a session re-keys handoff source and delivery references" do
    source = workspace_fixture("handoff-rename-source", "source")
    target = workspace_fixture("handoff-rename-target", "target")
    source_id = "handoff-rename-source-#{System.unique_integer([:positive])}"
    start_session(source_id, source.workspace, source.sandboxes)

    reviewed =
      fixture_reviewed_artifact(source_id,
        title: "Rename refs",
        target_project: "target",
        content: "# Handoff\n\n## Goal / Task\nRENAME-REFS\n"
      )

    assert {:ok, delivered} =
             Handoff.deliver(reviewed.id,
               workspace: target.workspace,
               sandboxes: target.sandboxes,
               model: "openai:gpt-4o",
               test_mode: true
             )

    on_exit(fn -> Session.stop(delivered.id) end)
    {:ok, source_state} = Session.state(source_id)
    :ok = Store.save(source_state)
    :ok = Session.stop(source_id)
    :ok = Session.stop(delivered.id)

    renamed_source = source_id <> "-renamed"
    renamed_target = delivered.id <> "-renamed"
    assert {:ok, ^renamed_source} = Store.rename(source_id, renamed_source)
    assert {:ok, ^renamed_target} = Store.rename(delivered.id, renamed_target)

    assert {:ok, artifact} = Handoff.get(reviewed.id)
    assert artifact.source_session_id == renamed_source
    assert artifact.delivered_session_id == renamed_target

    :ok = Store.delete(renamed_target)
    assert {:error, :enoent} = Handoff.get(reviewed.id)
  end

  test "the agent's handoff tool drafts and revises a store artifact without parking" do
    source = workspace_fixture("handoff-tool-source", "source")
    id = "handoff-tool-#{System.unique_integer([:positive])}"
    start_session(id, source.workspace, source.sandboxes)

    :ok =
      Session.debug_gate(id, [
        %{
          id: "h1",
          name: "handoff",
          arguments: %{
            "title" => "Tool draft",
            "target_project" => "target",
            "content" => "# Handoff\n\n## Goal / Task\nTOOL-DRAFT\n"
          }
        }
      ])

    assert [%Artifact{status: :draft, title: "Tool draft", target_project: "target"} = draft] =
             Handoff.list(source_session_id: id)

    assert draft.content =~ "TOOL-DRAFT"
    {:ok, state} = Session.state(id)

    assert text =
             state.context |> ReqLLM.Context.to_list() |> Enum.map_join("\n", &message_text/1)

    assert text =~ draft.id
    assert text =~ "human must review"
    refute state.status == :interrupted

    :ok =
      Session.debug_gate(id, [
        %{
          id: "h2",
          name: "handoff",
          arguments: %{
            "artifact_id" => draft.id,
            "content" => "# Handoff\n\n## Goal / Task\nTOOL-REVISED\n"
          }
        }
      ])

    assert [revised] = Handoff.list(source_session_id: id)
    assert revised.id == draft.id
    assert revised.status == :draft
    assert revised.content =~ "TOOL-REVISED"
    assert revised.title == "Tool draft"

    :ok =
      Session.debug_gate(id, [
        %{
          id: "h3",
          name: "handoff",
          arguments: %{"content" => "   "}
        }
      ])

    assert [still] = Handoff.list(source_session_id: id)
    assert still.content == revised.content
  end
end
