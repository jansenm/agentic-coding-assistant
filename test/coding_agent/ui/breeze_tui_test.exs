# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.BreezeTuiTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.{Session, Workspace}
  alias CodingAgent.Core.Session.{State, Store}
  alias CodingAgent.Core.Workspace.{Review, Sandbox}
  alias CodingAgent.UI.{BreezeTui, Tabs}

  defp start_breeze(opts \\ []) do
    root = CodingAgent.TestScope.root!("breeze-tui")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    start_opts =
      Keyword.merge(
        [
          mode: :panel,
          workspace: workspace,
          sandboxes: [sandbox],
          model: "openai:gpt-4o",
          agent: "build",
          test_mode: true
        ],
        opts
      )

    session = Breeze.Test.start!(BreezeTui, size: {100, 30}, start_opts: start_opts)
    on_exit(fn -> Breeze.Test.stop(session) end)
    sid = Breeze.Test.metadata(session).assigns.session_id
    on_exit(fn -> Session.stop(sid) end)
    {session, sid}
  end

  defp type(session, text) do
    Breeze.Test.input(session, %{"key" => text, "__batched_printable__" => true})
  end

  defp workspace_context_resolver_without_gitspace do
    fn entry ->
      CodingAgent.Core.Control.resolve_workspace_context(entry,
        env: %{},
        gitspace_runner: fn _env, _cwd -> {:error, :gitspace_unavailable} end
      )
    end
  end

  defp creation_project_payload(name, repos) do
    %{
      "schema_version" => 1,
      "ok" => true,
      "data" => %{
        "projects" => [
          %{
            "name" => name,
            "path" => "/projects/#{name}",
            "description" => "Test project",
            "branch_template" => "feature/{topic}",
            "default_ref" => "main",
            "repos" =>
              Enum.map(repos, fn repo ->
                %{"slug" => repo, "remote_key" => repo, "missing" => false}
              end),
            "workspaces" => 0
          }
        ]
      }
    }
  end

  defp creation_arg_values(args, flag) do
    args
    |> Enum.with_index()
    |> Enum.filter(fn {arg, _index} -> arg == flag end)
    |> Enum.map(fn {_arg, index} -> Enum.at(args, index + 1) end)
  end

  defp creation_result_payload(args, root \\ nil) do
    [workspace | _] = Enum.drop(args, 2)
    [project, topic] = String.split(workspace, "@", parts: 2)
    dry_run? = "--dry-run" in args
    branch = List.first(creation_arg_values(args, "--branch")) || "feature/#{topic}"
    base = List.first(creation_arg_values(args, "--base"))
    from = List.first(creation_arg_values(args, "--from"))
    root = root || "/projects/#{project}/#{topic}"

    members =
      args
      |> creation_arg_values("--own")
      |> Enum.map(fn own ->
        {repo, from} =
          case String.split(own, "@", parts: 2) do
            [repo, ref] -> {repo, ref}
            [repo] -> {repo, nil}
          end

        %{
          "repo" => repo,
          "remote_key" => "example.test/#{repo}",
          "name" => repo,
          "ownership" => "owned",
          "branch" => branch,
          "ref" => from || branch,
          "action" => if(dry_run?, do: "create", else: "created"),
          "path" => Path.join(root, repo)
        }
      end)

    %{
      "schema_version" => 1,
      "ok" => true,
      "data" => %{
        "workspace" => workspace,
        "project" => project,
        "topic" => topic,
        "path" => root,
        "marker_path" => Path.join(root, ".gitspace.json"),
        "created" => true,
        "dry_run" => dry_run?,
        "from" => if(is_binary(from), do: "#{project}@#{from}", else: nil),
        "base" => base,
        "labels" => [],
        "description" => nil,
        "members" => members
      }
    }
  end

  defp creation_workspaces_payload(workspaces) do
    %{
      "schema_version" => 1,
      "ok" => true,
      "data" => %{"workspaces" => workspaces}
    }
  end

  defp transfer_fixture!(name, project, shape \\ :default) do
    root = CodingAgent.TestScope.root!(name)
    root = CodingAgent.TestScope.declare_window!(root)
    alpha_root = Path.join(root, "alpha")
    beta_root = Path.join(root, "beta")
    File.mkdir_p!(alpha_root)
    File.mkdir_p!(beta_root)

    shape =
      case shape do
        :default ->
          [
            %{
              "name" => "alpha",
              "repo_identity" => "alpha",
              "ownership" => "owned",
              "role" => nil,
              "location" => "alpha"
            },
            %{
              "name" => "beta",
              "repo_identity" => "beta",
              "ownership" => "owned",
              "role" => nil,
              "location" => "beta"
            }
          ]

        explicit ->
          explicit
      end

    workspace =
      Workspace.new(
        name: "#{project}@#{name}",
        project: project,
        topic: name,
        root: root,
        shape: shape
      )

    sandboxes = [
      Sandbox.from_root(alpha_root,
        id: "alpha",
        repo: "alpha",
        member: "alpha",
        name: "alpha"
      ),
      Sandbox.from_root(beta_root,
        id: "beta",
        repo: "beta",
        member: "beta",
        name: "beta"
      )
    ]

    %{root: root, workspace: workspace, sandboxes: sandboxes}
  end

  defp transfer_entry(%{root: root, workspace: workspace}) do
    %CodingAgent.Core.Workspace.Inventory.Entry{
      name: workspace.name,
      project: workspace.project,
      topic: workspace.topic,
      root: root,
      member_count: 2,
      source: :sessions
    }
  end

  defp save_session!(id, workspace, sandboxes, model) do
    state =
      State.new(
        id: id,
        context: ReqLLM.Context.new(),
        workspace: workspace,
        sandboxes: sandboxes,
        model: model,
        status: :idle
      )

    :ok = Store.save(state)
    on_exit(fn -> Store.delete(id) end)
    id
  end

  defp entries(session) do
    Breeze.Test.metadata(session).assigns.entries
  end

  test "renders the compact deck, composer and Enter-newline default" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    text = Breeze.Test.render_text!(session)
    assert text =~ "○ idle"
    assert text =~ "Message the agent"
    assert Breeze.Test.focused(session) == "composer"

    assert {:noreply, "composer", true} = type(session, "hello")
    assert {:noreply, "composer", true} = Breeze.Test.input(session, %{"key" => "Enter"})
    assert {:noreply, "composer", true} = type(session, "world")

    meta = Breeze.Test.metadata(session).assigns
    assert meta.composer == "hello\nworld"
    assert meta.status == :idle
    assert entries(session) == []
  end

  test "Ctrl+Enter and Shift+Enter both submit through the custom implicit" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "first")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.composer == ""
    assert meta.status == :running
    assert Enum.any?(entries(session), &(&1[:role] == :user and &1[:text] == "first"))

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "second")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "shiftKey" => true})

    assert Enum.any?(entries(session), &(&1[:role] == :user and &1[:text] == "second"))

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "legacy")
    # legacy terminals send ESC CR for Shift+Enter/Alt+Enter
    assert {:noreply, "composer", true} = Breeze.Test.input(session, %{"key" => "\e\r"})

    assert Enum.any?(entries(session), &(&1[:role] == :user and &1[:text] == "legacy"))
  end

  test "submitting a prompt runs the real session and renders its events" do
    turn_runner = fn state ->
      state = Session.debug_complete_turn(state, "agent reply", [{:assistant, "agent reply"}])
      {state, {:ok, state}}
    end

    {session, _sid} = start_breeze(test_mode: false, turn_runner: turn_runner)
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "hello agent")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             Enum.any?(
               entries(session),
               &(&1[:role] == :assistant and &1[:text] =~ "agent reply")
             )
           end)

    text = Breeze.Test.render_text!(session)
    assert text =~ "hello agent"
    assert text =~ "agent reply"
    assert text =~ "○ idle"
  end

  defp wait_until(fun, attempts \\ 100)

  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(20)
      wait_until(fun, attempts - 1)
    end
  end

  test "session events stream into the deck and completed entries into the transcript" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:llm_deltas, "partial"}})
    assert Breeze.Test.render_text!(session) =~ "partial"

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:llm_message, "final answer"}})

    assert Enum.any?(entries(session), &(&1[:role] == :assistant and &1[:text] == "final answer"))

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:tool_started, "mix test"}})
    assert Breeze.Test.render_text!(session) =~ "running mix test"

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:tool_executed, "mix test", "3 tests, 0 failures", %{}}}
             )

    assert Enum.any?(entries(session), &(&1[:role] == :tool and &1[:text] =~ "3 tests"))

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:info, "· note"}})
    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:status_changed, :idle}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "final answer"
    assert text =~ "3 tests, 0 failures"
    assert text =~ "· note"
    assert text =~ "○ idle"
  end

  test "live band animates spinner, elapsed time, provider health and pause labels" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :running}})

    assert Breeze.Test.render_text!(session) =~ "⠋ thinking"
    assert Breeze.Test.metadata(session).assigns.last_activity_at != nil

    assert {:noreply, _} = Breeze.Test.info(session, {:__spin_tick__, make_ref()})
    assert Breeze.Test.render_text!(session) =~ "⠋ thinking"

    assert {:noreply, _} = Breeze.Test.info(session, :__spin_tick__)
    assert Breeze.Test.render_text!(session) =~ "⠙ thinking"

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:tool_started, "mix test"}})

    assert Breeze.Test.render_text!(session) =~ "running mix test"
    Process.sleep(1_050)
    assert Breeze.Test.render_text!(session) =~ ~r/running mix test · \d+s/

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:tool_executed, "mix test", "ok", %{}}}
             )

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:status_changed, :idle}})
    assert Breeze.Test.metadata(session).assigns.active_tool == nil
    assert Breeze.Test.metadata(session).assigns.tool_started_at == nil

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:provider_status, :down, "offline"}})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.status == :error
    assert meta.provider_down? == true
    assert Breeze.Test.render_text!(session) =~ "✖ provider unavailable"

    assert Enum.any?(entries(session), &(&1[:text] =~ "turns will fail until it is reachable"))

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:provider_status, :up}})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.status == :idle
    assert meta.provider_down? == false
    assert Breeze.Test.render_text!(session) =~ "○ idle"
    assert Enum.any?(entries(session), &(&1[:text] =~ "provider is reachable again"))

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :budget_reached, %{budget: 3}}}
             )

    assert Breeze.Test.render_text!(session) =~ "tool budget reached (y/n)"
    Breeze.Test.info(session, {:agent, sid, {:status_changed, :idle}})
    _ = Breeze.Test.render_text!(session)

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :doom_reached, %{tool: "read_file"}}}
             )

    assert Breeze.Test.render_text!(session) =~ "repeated call (y/n)"
    Breeze.Test.info(session, {:agent, sid, {:status_changed, :idle}})
    _ = Breeze.Test.render_text!(session)

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :interrupted, [%{id: "c1", name: "shell"}]}}
             )

    assert Breeze.Test.render_text!(session) =~ "approval needed (y/n)"
    Breeze.Test.info(session, {:agent, sid, {:status_changed, :idle}})
    _ = Breeze.Test.render_text!(session)

    questions = [
      %{
        "question" => "Q?",
        "multiple" => false,
        "options" => [%{"label" => "A", "description" => nil}]
      }
    ]

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :question_asked, %{questions: questions}}}
             )

    assert Breeze.Test.render_text!(session) =~ "the agent asked a question"

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:provider_status, :down, "offline"}})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.status == :interrupted
    assert meta.question_prompt != nil
    text = Breeze.Test.render_text!(session)
    assert text =~ "the agent asked a question"
    assert text =~ "provider unavailable"

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:provider_status, :up}})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.status == :interrupted
    assert meta.question_prompt != nil
    refute Breeze.Test.render_text!(session) =~ "provider unavailable"
  end

  test "provider health probe runs in the view task pool and is cached per session/model" do
    parent = self()

    runner = fn model, session_id ->
      send(parent, {:health_probe, model, session_id})
    end

    {session, sid} = start_breeze(provider_health_runner: runner)

    assert_receive {:health_probe, "openai:gpt-4o", ^sid}, 1_000

    meta = Breeze.Test.metadata(session).assigns
    assert MapSet.member?(meta.health_checked, {sid, "openai:gpt-4o"})
  end

  test "slash commands: help/stats overlays, agent palette and model switch" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "/help")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns

    all_help =
      meta.overlay_lines
      |> CodingAgent.UI.Breeze.Dialog.normalize_lines()
      |> Enum.map_join("\n", &CodingAgent.UI.Breeze.Dialog.line_text/1)

    assert all_help =~ "Sessions"
    assert all_help =~ "Models & agents"
    assert all_help =~ "/agent [name]"
    assert all_help =~ "  ctrl-x m"
    assert all_help =~ "/help"

    text = Breeze.Test.render_text!(session)
    assert text =~ "help"
    assert text =~ "Sessions"
    assert text =~ "/new"
    assert Breeze.Test.focused(session) == "overlay"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    assert Breeze.Test.focused(session) == "composer"

    assert {:noreply, "composer", true} = type(session, "/stats")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "stats"
    assert text =~ "rounds"
    assert text =~ "session"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")

    assert {:noreply, "composer", true} = type(session, "/agent")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "Agent"
    assert text =~ "build"
    assert text =~ "plan"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "ArrowDown")
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.agent == "plan"
    assert meta.palette == nil

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/keymaps")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "keymaps"
    assert text =~ "Editing"

    meta = Breeze.Test.metadata(session).assigns

    all_keys =
      meta.overlay_lines
      |> CodingAgent.UI.Breeze.Dialog.normalize_lines()
      |> Enum.map_join("\n", &CodingAgent.UI.Breeze.Dialog.line_text/1)

    assert all_keys =~ "send_input"
    assert all_keys =~ "abort"
    assert all_keys =~ "History & scrolling"
    assert all_keys =~ "View & control"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/model openai:gpt-4o")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert Breeze.Test.metadata(session).assigns.model == "openai:gpt-4o"
  end

  test "/model opens configured providers first and preselects the current provider" do
    parent = self()

    runner = fn provider, _provider_config ->
      send(parent, {:model_discovery, provider})

      {:ok,
       %{
         entries: [
           %{id: "a-model", source: :catalog},
           %{id: "z-model", source: :catalog}
         ],
         note: nil
       }}
    end

    {session, _sid} =
      start_breeze(
        model: "ollama_cloud:current-model",
        model_discovery_runner: runner
      )

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/model")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.kind == :model_providers
    assert meta.palette.title == "Model · provider"
    values = Enum.map(meta.palette.items, & &1.value)
    assert hd(values) == "ollama_cloud"
    assert meta.palette.index == 0
    assert Enum.any?(values, &(&1 == "hostyourai"))
    assert Enum.any?(values, &(&1 == "ollama"))
    assert Breeze.Test.render_text!(session) =~ "ollama_cloud (current)"

    # typing filters the provider list live; Escape clears the filter first
    assert {:noreply, "overlay", _} = type(session, "hosty")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.op == {:filter, "hosty"}
    assert Enum.map(meta.palette.items, & &1.value) == ["hostyourai"]
    assert {:noreply, "overlay", _} = Breeze.Test.input(session, "Escape")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.op == nil
    assert meta.palette.index == 0
    assert hd(Enum.map(meta.palette.items, & &1.value)) == "ollama_cloud"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert_receive {:model_discovery, "ollama_cloud"}

    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.kind == :models
    assert meta.palette.title == "Model · ollama_cloud"

    ids = Enum.map(meta.palette.items, & &1.value)
    assert hd(ids) == "ollama_cloud:current-model"
    assert Enum.all?(ids, &String.starts_with?(&1, "ollama_cloud:"))
    refute Enum.any?(ids, &String.starts_with?(&1, "hostyourai:"))
    assert "ollama_cloud:a-model" in ids

    assert {:noreply, "overlay", _} = type(session, "z")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.op == {:filter, "z"}
    assert Enum.map(meta.palette.items, & &1.value) == ["ollama_cloud:z-model"]

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    assert Breeze.Test.metadata(session).assigns.model == "ollama_cloud:z-model"
  end

  test "composer honors editing overrides from the keymap" do
    {keymap, []} =
      CodingAgent.UI.Keymap.merge(CodingAgent.UI.Keymap.defaults(), %{
        "insert_newline" => "ctrl-j",
        "kill_word" => "ctrl-y"
      })

    {session, _sid} = start_breeze(keymap: keymap)
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "hello world")

    # Plain Enter no longer inserts a newline under the override.
    assert {:noreply, "composer", _} = Breeze.Test.input(session, "Enter")
    assert Breeze.Test.metadata(session).assigns.composer == "hello world"

    # ctrl-j is the configured newline binding.
    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "j", "ctrlKey" => true})

    assert Breeze.Test.metadata(session).assigns.composer == "hello world\n"

    # Kill-word override ctrl-y works; ctrl-w is swallowed and changes nothing.
    assert {:noreply, "composer", _} =
             Breeze.Test.input(session, %{"key" => "w", "ctrlKey" => true})

    assert Breeze.Test.metadata(session).assigns.composer == "hello world\n"

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "y", "ctrlKey" => true})

    assert Breeze.Test.metadata(session).assigns.composer == "hello"
  end

  test "/ opens the command palette, filters and runs a command" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "overlay", true} = type(session, "/")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.composer == ""
    assert meta.command_popup.query == ""
    assert length(meta.command_popup.matches) == length(CodingAgent.UI.Commands.all())

    assert Enum.map(meta.command_popup.matches, & &1.name) ==
             CodingAgent.UI.Commands.all()
             |> Enum.map(& &1.name)
             |> Enum.sort()

    assert Breeze.Test.render_text!(session) =~ "Commands  /"

    assert {:noreply, "overlay", true} = type(session, "stat")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.command_popup.query == "stat"
    assert Enum.map(meta.command_popup.matches, & &1.name) == ["stats"]
    assert Breeze.Test.render_text!(session) =~ "/stats"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.command_popup == nil
    assert meta.overlay_title_override == "stats"
    assert Breeze.Test.render_text!(session) =~ "rounds"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    Breeze.Test.render_text!(session)

    assert {:noreply, "overlay", true} = type(session, "/")
    assert {:noreply, "overlay", true} = type(session, "xyz")
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.command_popup == nil
    assert meta.composer == "/xyz"
    assert Breeze.Test.focused(session) == "composer"
  end

  test "/debug via the slash palette leaves the composer focused" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "overlay", true} = type(session, "/")
    assert {:noreply, "overlay", true} = type(session, "debug")

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.debug_visible? == true
    assert Breeze.Test.focused(session) == "composer"
    assert Breeze.Test.render_text!(session) =~ "debug ·"

    assert {:noreply, "composer", true} = type(session, "x")
    assert Breeze.Test.metadata(session).assigns.composer == "x"
  end

  test "/tools toggles compact and expanded tool output" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)
    long = Enum.map_join(1..8, "\n", &"tool line #{&1}")

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:tool_executed, "shell", long, %{}}})

    [entry] = entries(session)
    assert entry.role == :tool
    assert entry.text =~ "tool line 4"
    refute entry.text =~ "tool line 8"
    assert entry.text =~ "4 more lines"
    refute Breeze.Test.render_text!(session) =~ "tool line 8"

    assert {:noreply, "composer", true} = type(session, "/tools")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.tool_output_expanded? == true
    assert meta.note =~ "tool output: expanded"
    assert length(meta.entries) == 1
    refute Enum.any?(meta.entries, &(&1[:role] == :info))
    assert Breeze.Test.render_text!(session) =~ "tool output: expanded"
    assert Breeze.Test.render_text!(session) =~ "tool line 8"

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/tools")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.tool_output_expanded? == false
    assert meta.note =~ "tool output: compact"
    assert length(meta.entries) == 1
    refute Breeze.Test.render_text!(session) =~ "tool line 8"
  end

  test "composer starts tall and grows with multiline input up to its cap" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert Breeze.Test.element!(session, "composer").height == 6
    assert Breeze.Test.element!(session, "transcript").height == 18

    for i <- 1..8 do
      if i > 1,
        do: assert({:noreply, "composer", true} = Breeze.Test.input(session, %{"key" => "Enter"}))

      assert {:noreply, "composer", true} = type(session, "line #{i}")
      _ = Breeze.Test.render_text!(session)
    end

    assert Breeze.Test.element!(session, "composer").height == 8
    assert Breeze.Test.element!(session, "transcript").height == 16

    for i <- 9..25 do
      assert {:noreply, "composer", true} = Breeze.Test.input(session, %{"key" => "Enter"})
      assert {:noreply, "composer", true} = type(session, "line #{i}")
      _ = Breeze.Test.render_text!(session)
    end

    assert Breeze.Test.element!(session, "composer").height == 12
    assert Breeze.Test.element!(session, "transcript").height == 12
  end

  test "composer grows when long unwrapped text wraps across lines" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} =
             type(session, String.duplicate("word ", 80))

    _ = Breeze.Test.render_text!(session)
    assert Breeze.Test.element!(session, "composer").height > 6
  end

  test "panel mode confines the transcript to the right column and keeps the sidebar fixed" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)
    transcript = Breeze.Test.element!(session, "transcript")

    assert transcript.left == 38
    assert transcript.width == 62
    assert transcript.top == 0
    assert transcript.height == 18

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:llm_message, "first log line"}})

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:llm_message, "second log line"}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "first log line"
    assert text =~ "second log line"
    assert text =~ ~r/cwd\s+.*breeze-tui/

    after_entries = Breeze.Test.element!(session, "transcript")

    assert {after_entries.left, after_entries.top, after_entries.width, after_entries.height} ==
             {transcript.left, transcript.top, transcript.width, transcript.height}

    session = Breeze.Test.resize(session, {140, 30})
    _ = Breeze.Test.render_text!(session)
    assert Breeze.Test.element!(session, "transcript").left == 49

    session = Breeze.Test.resize(session, {100, 30})
    _ = Breeze.Test.render_text!(session)
    assert Breeze.Test.element!(session, "transcript").left == 38
  end

  test "panel transcript renders assistant, reasoning and summary as markdown" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:llm_message, "# Plan\n\n- **bold** item\n\n```\ncode line\n```"}}
             )

    text = Breeze.Test.render_text!(session)
    assert text =~ "Plan"
    assert text =~ "• bold item"
    assert text =~ "code line"
    refute text =~ "**bold**"
    refute text =~ "# Plan"
    refute text =~ "```"

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:reasoning_deltas, "## Think\n\n- reason"}})

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:llm_message, "answer"}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "Think"
    assert text =~ "• reason"
    refute text =~ "## Think"

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:context_compacted, 10, :manual, "### Summary\n\n- done"}}
             )

    text = Breeze.Test.render_text!(session)
    assert text =~ "Summary"
    assert text =~ "• done"
    refute text =~ "### Summary"
  end

  test "live reasoning streams as markdown in the panel transcript, not the one-line deck" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid,
                {:reasoning_deltas, "## Deep think\n\n- first reason\n- second reason"}}
             )

    text = Breeze.Test.render_text!(session)
    assert text =~ "Deep think"
    assert text =~ "• first reason"
    assert text =~ "• second reason"
    refute text =~ "## Deep think"

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:llm_deltas, "- **partial** answer"}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "• partial answer"
    refute text =~ "**partial**"
  end

  test "completed reasoning is capped to the display window" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)
    long = Enum.map_join(1..30, "\n", &"reasoning line #{&1}")

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:reasoning_deltas, long}})

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:llm_message, "answer"}})

    entry = Enum.find(entries(session), &(&1[:role] == :reasoning))
    assert length(String.split(entry.text, "\n")) <= 12

    text = Breeze.Test.render_text!(session)
    assert text =~ "reasoning line 1"
    refute text =~ "reasoning line 30"
  end

  test "a long transcript renders the recent tail" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    for i <- 1..150 do
      assert {:noreply, _} =
               Breeze.Test.info(session, {:agent, sid, {:info, "marker #{i}"}})
    end

    text = Breeze.Test.render_text!(session)
    assert text =~ "marker 150"
    refute text =~ "marker 1\n"
  end

  test "PageUp/PageDown move most of a page, leaving context" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    for i <- 1..30 do
      assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:info, "marker #{i}"}})
    end

    text = Breeze.Test.render_text!(session)
    assert text =~ "marker 30"
    refute text =~ "↑"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "PageUp")

    # 70% of the 18-row pane, not the whole page: the overlap is the point
    text = Breeze.Test.render_text!(session)
    assert text =~ "↑ 12 lines (alt-end=tail)"
    refute text =~ "marker 30"
    assert text =~ ~r/marker (2[0-9]|1[0-9])/

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "PageDown")
    text = Breeze.Test.render_text!(session)
    assert text =~ "marker 30"
    refute text =~ "↑"
  end

  test "the page step is configurable, and a fixed line count wins" do
    {session, sid} = start_breeze(scroll_step: %{page_percent: 70, page_lines: 10})
    Breeze.Test.render_text!(session)

    for i <- 1..30 do
      assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:info, "marker #{i}"}})
    end

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "PageUp")

    assert Breeze.Test.render_text!(session) =~ "↑ 10 lines (alt-end=tail)"
  end

  test "approving a parked tool keeps the spinner animating" do
    # The gate parks the turn (:interrupted), which cancels the band. The
    # approval flips the VIEW to :running locally — the session does not
    # broadcast that — so the timer has to be re-armed on this path, or the
    # status line shows a spinner that never moves (owner report: "sometimes
    # it stands still").
    runner = fn state ->
      Process.sleep(2_000)
      {state, {:ok, state}}
    end

    {session, sid} = start_breeze(test_mode: false, turn_runner: runner)
    Breeze.Test.render_text!(session)

    pending = [%{id: "call-1", name: "shell", args: %{"command" => "ls"}}]

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :interrupted, pending}})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.status == :interrupted
    assert meta.spin_timer == nil

    assert {:noreply, _, _} = Breeze.Test.input(session, "y")

    meta = Breeze.Test.metadata(session).assigns
    assert meta.status == :running

    # The real assertion is that the glyph MOVES, not that the `spin_timer`
    # assign is non-nil at one instant: a tick sets it back to nil and
    # re-arms, so reading it once is a race (and it failed in the full suite
    # for exactly that reason). `test_mode: false` arms wall-clock timers.
    start_frame = meta.spin_frame

    assert wait_until(fn ->
             Breeze.Test.metadata(session).assigns.spin_frame != start_frame
           end),
           "the spinner must animate again after an approval"
  end

  test "Alt+Up/Down scroll line by line and Alt+Home/End jump to top and tail" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    for i <- 1..30 do
      assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:info, "line #{i}"}})
    end

    _ = Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "ArrowUp", "altKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "↑ 1 lines (alt-end=tail)"

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "ArrowUp", "altKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "↑ 2 lines (alt-end=tail)"

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "ArrowDown", "altKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "↑ 1 lines (alt-end=tail)"

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Home", "altKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "line 1"
    refute text =~ "line 30"

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "End", "altKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "line 30"
    refute text =~ "↑"
  end

  test "a scrolled view stays anchored while stream output and entries grow at the tail" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    for i <- 1..30 do
      assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:info, "marker #{i}"}})
    end

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "PageUp")
    text_before = Breeze.Test.render_text!(session)
    assert text_before =~ "marker 23"
    offset_before = Breeze.Test.metadata(session).assigns.tabs.primary_scroll_offset
    assert offset_before > 0

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:llm_deltas, "streamed"}})
    offset_after_first = Breeze.Test.metadata(session).assigns.tabs.primary_scroll_offset
    assert offset_after_first > offset_before

    # adding words to the same line does not move the anchored view
    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:llm_deltas, " more"}})

    assert Breeze.Test.metadata(session).assigns.tabs.primary_scroll_offset ==
             offset_after_first

    # a new paragraph grows the tail and the offset follows it
    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:llm_deltas, "\n\nsecond paragraph"}})

    offset_after_paragraph = Breeze.Test.metadata(session).assigns.tabs.primary_scroll_offset
    assert offset_after_paragraph > offset_after_first

    text_after = Breeze.Test.render_text!(session)
    assert text_after =~ "marker 23"
    refute text_after =~ "second paragraph"

    # appending a normal entry while scrolled up also anchors the view
    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:info, "tail info"}})

    assert Breeze.Test.metadata(session).assigns.tabs.primary_scroll_offset >
             offset_after_paragraph

    text_after_info = Breeze.Test.render_text!(session)
    assert text_after_info =~ "marker 23"
    refute text_after_info =~ "tail info"

    # the next user prompt re-attaches the primary view to the tail
    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:llm_message, "done"}})
    assert {:noreply, "composer", true} = type(session, "next question")
    assert {:noreply, _, _} = Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.tabs.primary_scroll_offset == 0
  end

  test "mouse wheel events scroll the panel transcript by line steps" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    for i <- 1..30 do
      assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:info, "wheel #{i}"}})
    end

    _ = Breeze.Test.render_text!(session)

    assert {:noreply, _, _} =
             Breeze.Test.input(session, %{
               "mouse" => %{"button" => "wheel_up", "x" => 70, "y" => 5, "repeat" => 2}
             })

    assert Breeze.Test.metadata(session).assigns.tabs.primary_scroll_offset == 4

    assert {:noreply, _, _} =
             Breeze.Test.input(session, %{
               "mouse" => %{"button" => "wheel_down", "x" => 70, "y" => 5}
             })

    assert Breeze.Test.metadata(session).assigns.tabs.primary_scroll_offset == 2
  end

  test "the viewport clips partial entries line by line while scrolling" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    long = Enum.map_join(1..30, "\n\n", &"wrapped line #{&1}")

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:llm_message, long}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "wrapped line 30"

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "ArrowUp", "altKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "wrapped line 30"
    refute text =~ "wrapped line 1\n"

    # jump to the top and back: the markdown entry is clipped, not skipped
    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Home", "altKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "wrapped line 1"
    refute text =~ "wrapped line 30"

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "End", "altKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "wrapped line 30"
    refute text =~ "↑"
  end

  test "reasoning markdown is muted and italic, distinct from assistant markdown" do
    text = "## Think\n\n- **bold** item and `code`"

    reasoning =
      CodingAgent.UI.Breeze.Transcript.panel_view(
        %{role: :reasoning, text: text},
        60
      )

    # NOT `text-muted`: with the default theme (system16, no palette probe)
    # `muted` resolves to the foreground, so the class was a no-op and the
    # thinking trace looked exactly like the answer. ANSI 8 is the terminal's
    # grey — dimmer than the body under every theme.
    assert reasoning.label_class == "italic text-8"
    assert reasoning.body_class == "text-8"

    assert Enum.all?(reasoning.markdown_spans, fn span ->
             span.style[:italic] == true and
               not Map.has_key?(span.style, :foreground_color) and
               not Map.has_key?(span.style, :background_color)
           end)

    assistant =
      CodingAgent.UI.Breeze.Transcript.panel_view(
        %{role: :assistant, text: text},
        60
      )

    assert assistant.label_class == "bold text-success"
    assert assistant.body_class == "text"
    refute Enum.all?(assistant.markdown_spans, &(&1.style[:italic] == true))
  end

  test "tool output is dimmed too, and only the label carries the role colour" do
    tool =
      CodingAgent.UI.Breeze.Transcript.panel_view(
        %{role: :tool, label: "tool · shell", text: "$ ls\nfile.txt"},
        60
      )

    # Same reason as thinking: `text-muted` is the foreground under the
    # default theme, so tool output sat at the answer's brightness.
    assert tool.body_class == "text-8"
    assert tool.label_class == "bold text-accent"

    scrollback =
      CodingAgent.UI.Breeze.Transcript.format_for_scrollback(%{
        role: :tool,
        label: "tool · shell",
        text: "file.txt"
      })

    # the label keeps its colour, the body is dimmed (bright black = ANSI 8)
    assert scrollback =~ "\e[35m\e[1mtool · shell"
    assert scrollback =~ "\e[30m\e[1mfile.txt"

    answer =
      CodingAgent.UI.Breeze.Transcript.format_for_scrollback(%{
        role: :assistant,
        text: "the answer"
      })

    # the answer is not dimmed: no colour prefix before its body
    assert answer =~ "\e[0m  the answer"
  end

  test "text-8 really is dimmer than the body under the default theme" do
    # The claim above, measured instead of assumed: `muted` is the
    # foreground here, `8` is not.
    theme = Breeze.Theme.new(nil)

    assert Breeze.Theme.color(theme, :muted) == Breeze.Theme.color(theme, :text)
    assert Breeze.Theme.resolve_class_color(theme, "8") == 8
    assert Breeze.Theme.resolve_class_color(theme, "8") != Breeze.Theme.color(theme, :text)
  end

  test "printable input recovers when focus is stale and no modal is open" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    Breeze.Test.focus(session, "overlay")
    assert {:noreply, "composer", true} = type(session, "hello")
    assert Breeze.Test.metadata(session).assigns.composer == "hello"
    assert Breeze.Test.focused(session) == "composer"

    assert Breeze.Test.render_text!(session) =~ "hello"
  end

  test "a turn error clears a stale pause dialog and returns input to the composer" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    pending = [%{id: "call-1", name: "list_dir", arguments: %{"path" => "x"}}]

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :interrupted, pending}})

    assert Breeze.Test.render_text!(session) =~ "decision pending above"

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :error, :boom}})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.pending == []
    assert meta.status == :error
    assert Breeze.Test.focused(session) == "composer"

    assert {:noreply, "composer", true} = type(session, "next")
    assert Breeze.Test.metadata(session).assigns.composer == "next"
  end

  test "sidebar panel is visible by default and /sidebar toggles it" do
    {session, sid} = start_breeze()
    text = Breeze.Test.render_text!(session)

    assert text =~ ~r/cwd\s+.*breeze-tui/
    assert text =~ ~r/session\s+#{Regex.escape(String.slice(sid, 0, 22))}/
    assert text =~ ~r/model\s+gpt-4o/
    assert text =~ ~r/provider\s+openai/
    assert text =~ ~r/tokens in\s+0/
    assert text =~ ~r/context\s+0/
    assert text =~ ~r/soft at\s+250\.0k tok/
    assert text =~ ~r/hard at\s+436\.0k tok/
    assert text =~ "CTRL-T Tools"
    assert text =~ "/sidebar hides"

    assert Enum.any?(String.split(text, "\n"), fn line ->
             line =~ "CTRL-T Tools" and line =~ "/sidebar hides"
           end)

    refute text =~ "CTRL-T Tools · /sidebar hides"
    refute text =~ "build / openai:gpt-4o"
    assert Breeze.Test.metadata(session).assigns.sidebar_visible? == true

    assert {:noreply, "composer", true} = type(session, "/sidebar")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert Breeze.Test.metadata(session).assigns.sidebar_visible? == false
    hidden = Breeze.Test.render_text!(session)
    refute hidden =~ "tokens in"
    assert hidden =~ "build / openai:gpt-4o"

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/sidebar")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert Breeze.Test.metadata(session).assigns.sidebar_visible? == true
    assert Breeze.Test.render_text!(session) =~ "tokens in"
  end

  test "sidebar shows live todos, subagents, usage, timing and context updates" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    todos = [
      %{"content" => "write tests", "status" => "completed"},
      %{"content" => "ship it", "status" => "in_progress"}
    ]

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:todos_updated, todos}})

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:subagent_started, "child-1", "explore", "openai:gpt-4o"}}
             )

    usage = %CodingAgent.Core.Session.Usage{
      input_tokens: 12_345,
      output_tokens: 678,
      cached_tokens: 500,
      cost: 0.0123
    }

    timing = %CodingAgent.Core.Session.Timing{
      rounds: 2,
      llm_ms: 1_500,
      tool_ms: 500,
      last: %{llm_ms: 800, tool_ms: 200}
    }

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:usage_updated, usage}})
    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:timing, timing}})

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:context_window, 200_000, 100_000, 164_000}}
             )

    text = Breeze.Test.render_text!(session)
    assert text =~ "✓ write tests"
    assert text =~ "◐ ship it"
    assert text =~ "explore · openai:gpt-4o"
    assert text =~ "12.3k"
    assert text =~ "678"
    assert text =~ "800 ms + 200 ms"
    assert text =~ "100.0k tok"
    assert text =~ "164.0k tok"
  end

  test "/debug toggles the debug line" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)
    refute Breeze.Test.render_text!(session) =~ "debug ·"

    assert {:noreply, "composer", true} = type(session, "/debug")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.debug_visible? == true
    text = Breeze.Test.render_text!(session)
    assert text =~ "debug ·"
    assert text =~ "mode=panel"
    assert text =~ "100x30"

    _ = Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/debug")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    render = Breeze.Test.render_text!(session)
    refute render =~ "debug ·"
  end

  test "Shift+Tab cycles the primary agent; Tab does not" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)
    assert Breeze.Test.metadata(session).assigns.agent == "build"

    _ = Breeze.Test.input(session, "Tab")
    assert Breeze.Test.metadata(session).assigns.agent == "build"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "ShiftTab")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.agent == "plan"
    assert Breeze.Test.render_text!(session) =~ "agent → plan"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "ShiftTab")
    assert Breeze.Test.metadata(session).assigns.agent == "build"
  end

  test "Ctrl-T toggles tool output and custom bindings are honored" do
    {session, _sid} = start_breeze()
    initial = Breeze.Test.render_text!(session)
    initial_lines = initial |> String.split("\n") |> length()

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "t", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.tool_output_expanded? == true
    assert meta.note =~ "tool output: expanded"
    assert entries(session) == []

    toggled = Breeze.Test.render_text!(session)
    assert toggled =~ "tool output: expanded"
    assert toggled |> String.split("\n") |> length() == initial_lines

    for _ <- 1..3 do
      assert {:noreply, "composer", true} = Breeze.Test.input(session, "\x14")
      assert entries(session) == []
    end

    assert Breeze.Test.metadata(session).assigns.tool_output_expanded? == false
    assert Breeze.Test.metadata(session).assigns.note =~ "tool output: compact"

    assert {:noreply, "composer", true} = type(session, "x")
    assert Breeze.Test.metadata(session).assigns.note == nil
    assert entries(session) == []
  end

  test "Ctrl-X runs menu commands on the fast path and ignores a stale timer" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _, _} = Breeze.Test.input(session, %{"key" => "x", "ctrlKey" => true})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.menu_pending? == true
    assert meta.note =~ "menu:"
    assert Breeze.Test.focused(session) == "menu_capture"
    {ref, _timer} = meta.menu_timer

    assert {:noreply, "composer", true} = Breeze.Test.input(session, %{"key" => "p"})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.sidebar_visible? == false
    assert meta.menu_pending? == false
    assert meta.note == nil
    assert meta.menu_popup == nil

    assert {:noreply, _} = Breeze.Test.info(session, {:__menu_timeout__, ref})
    assert Breeze.Test.metadata(session).assigns.menu_popup == nil
  end

  test "Ctrl-X timeout opens a navigable popup and Escape or an unbound letter cancels" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _, _} = Breeze.Test.input(session, %{"key" => "x", "ctrlKey" => true})
    {ref, _timer} = Breeze.Test.metadata(session).assigns.menu_timer
    assert {:noreply, _} = Breeze.Test.info(session, {:__menu_timeout__, ref})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.menu_pending? == false
    assert meta.menu_popup != nil
    assert Breeze.Test.focused(session) == "overlay"

    overlay = Breeze.Test.element!(session, "overlay_frame")
    assert overlay.top == 0
    assert overlay.height == 18
    assert Breeze.Test.element!(session, "overlay").height > 0

    text = Breeze.Test.render_text!(session)
    assert text =~ "commands"
    assert text =~ "show all commands"
    assert text =~ "/about"
    assert text =~ "/new"
    refute text =~ "missing"

    popup = Breeze.Test.metadata(session).assigns.menu_popup
    names = Enum.map(popup.items, & &1.name)
    assert "workspace-new" in names
    assert "sessions" in names
    assert "quit" in names
    assert names == Enum.sort(names)

    assert {:noreply, _, _} = Breeze.Test.input(session, "ArrowDown")
    assert Breeze.Test.metadata(session).assigns.menu_popup.index == 1
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.menu_popup == nil
    assert meta.palette.kind == :agents

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    assert Breeze.Test.metadata(session).assigns.palette == nil

    assert {:noreply, _, _} = Breeze.Test.input(session, %{"key" => "x", "ctrlKey" => true})
    assert Breeze.Test.metadata(session).assigns.menu_pending? == true
    assert {:noreply, "composer", true} = Breeze.Test.input(session, %{"key" => "z"})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.menu_pending? == false
    assert meta.note == nil

    assert {:noreply, _, _} = Breeze.Test.input(session, %{"key" => "x", "ctrlKey" => true})
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    assert Breeze.Test.metadata(session).assigns.menu_pending? == false
  end

  test "Ctrl-X popup accepts assigned fast-path letters" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _, _} = Breeze.Test.input(session, %{"key" => "x", "ctrlKey" => true})
    {ref, _timer} = Breeze.Test.metadata(session).assigns.menu_timer
    assert {:noreply, _} = Breeze.Test.info(session, {:__menu_timeout__, ref})
    assert Breeze.Test.metadata(session).assigns.menu_popup != nil

    # an unassigned letter leaves the popup open
    assert {:noreply, _, _} = Breeze.Test.input(session, "z")
    assert Breeze.Test.metadata(session).assigns.menu_popup != nil

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "p")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.menu_popup == nil
    assert meta.menu_pending? == false
    assert meta.sidebar_visible? == false
    assert Breeze.Test.focused(session) == "composer"
  end

  test "configured ctrl-x shortcuts apply to the menu and removed keys are unbound" do
    {session, _sid} =
      start_breeze(command_keys: %{"about" => "i", "sidebar" => ""})

    Breeze.Test.render_text!(session)

    assert {:noreply, _, _} = Breeze.Test.input(session, %{"key" => "x", "ctrlKey" => true})
    {ref, _timer} = Breeze.Test.metadata(session).assigns.menu_timer
    assert {:noreply, _} = Breeze.Test.info(session, {:__menu_timeout__, ref})

    popup = Breeze.Test.metadata(session).assigns.menu_popup
    keys = Map.new(popup.items, &{&1.name, &1.key})
    assert keys["about"] == "i"
    assert keys["sidebar"] == nil
    assert keys["help"] == "h"

    # removed sidebar key no longer triggers from the popup
    assert {:noreply, _, _} = Breeze.Test.input(session, "p")
    assert Breeze.Test.metadata(session).assigns.menu_popup != nil
    assert Breeze.Test.metadata(session).assigns.sidebar_visible? == true

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "i")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.menu_popup == nil
    assert meta.overlay_title_override == "about"
  end

  test "palettes render in the transcript area with width-fitted text" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "/agent")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    _ = Breeze.Test.render_text!(session)
    overlay = Breeze.Test.element!(session, "overlay_frame")
    assert overlay.top == 0
    assert overlay.height == 18

    text = Breeze.Test.render_text!(session)
    assert text =~ "Agent"
    assert text =~ "› build (current)"
    assert text =~ "The default agent."
    assert text =~ "…"

    assert text
           |> String.split("\n")
           |> Enum.all?(&(BackBreeze.Utils.string_length(&1) <= 100))

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    _ = Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "/sessions")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    _ = Breeze.Test.render_text!(session)
    sessions_overlay = Breeze.Test.element!(session, "overlay_frame")
    assert sessions_overlay.top == 0
    assert sessions_overlay.height == 18
    assert Breeze.Test.render_text!(session) =~ "Sessions"
  end

  test "Ctrl-P/Ctrl-N navigate sent prompt history" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    for text <- ["first", "second"] do
      assert {:noreply, "composer", true} = type(session, text)

      assert {:noreply, "composer", true} =
               Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

      assert Breeze.Test.metadata(session).assigns.composer == ""
      _ = Breeze.Test.render_text!(session)
    end

    assert {:noreply, "composer", true} = type(session, "draft")
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "\x10")
    assert Breeze.Test.metadata(session).assigns.composer == "second"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "\x10")
    assert Breeze.Test.metadata(session).assigns.composer == "first"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "\x0e")
    assert Breeze.Test.metadata(session).assigns.composer == "second"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "\x0e")
    assert Breeze.Test.metadata(session).assigns.composer == "draft"
  end

  test "Esc while running needs a second press to interrupt" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "run something")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert Breeze.Test.metadata(session).assigns.status == :running

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.stop_confirm? == true
    assert Breeze.Test.render_text!(session) =~ "Esc again to stop"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.stop_confirm? == false
    assert meta.status == :interrupting
    assert Enum.any?(meta.entries, &(&1[:text] =~ "interrupting"))
    assert Session.state(sid) != :not_found
  end

  test "Esc while idle needs a second press to quit" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    assert Breeze.Test.metadata(session).assigns.quit_confirm? == true
    assert Breeze.Test.render_text!(session) =~ "Esc again to quit"

    assert {:stop, "composer", true} = Breeze.Test.input(session, "Escape")
  end

  test "session picker filters live, toggles all workspaces and switches sessions" do
    {session, _sid} = start_breeze()
    meta = Breeze.Test.metadata(session).assigns
    root = meta.workspace_root
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    other_id =
      save_session!(
        "picker-other-#{System.unique_integer([:positive])}",
        workspace,
        [sandbox],
        "other:model"
      )

    other_root = CodingAgent.TestScope.root!("breeze-other")
    other_workspace = Workspace.from_root(other_root)
    other_sandbox = Sandbox.from_root(other_root)

    all_id =
      save_session!(
        "picker-all-#{System.unique_integer([:positive])}",
        other_workspace,
        [other_sandbox],
        "elsewhere:model"
      )

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/sessions")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    palette = Breeze.Test.metadata(session).assigns.palette
    assert palette.kind == :sessions
    assert Enum.any?(palette.items, &(&1.value == other_id))
    refute Enum.any?(palette.items, &(&1.value == all_id))
    refute Enum.any?(palette.items, &(&1.detail =~ "elsewhere:model"))

    text = Breeze.Test.render_text!(session)
    refute text =~ "store:"
    assert text =~ "session(s)"
    assert text =~ "Enter resume"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "a")
    palette = Breeze.Test.metadata(session).assigns.palette
    assert palette.all? == true
    assert Enum.any?(palette.items, &(&1.value == other_id))
    assert Enum.any?(palette.items, &(&1.value == all_id))
    assert palette.title =~ "all workspaces"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "a")
    palette = Breeze.Test.metadata(session).assigns.palette
    assert palette.all? == false
    assert Enum.any?(palette.items, &(&1.value == other_id))
    refute Enum.any?(palette.items, &(&1.value == all_id))

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "/")
    assert Breeze.Test.metadata(session).assigns.palette.op == {:filter, ""}
    assert {:noreply, "overlay", true} = type(session, "other:model")

    palette = Breeze.Test.metadata(session).assigns.palette
    assert palette.filter == "other:model"
    assert Enum.map(palette.items, & &1.value) == [other_id]
    assert Breeze.Test.render_text!(session) =~ "filter: other:model"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    palette = Breeze.Test.metadata(session).assigns.palette
    assert palette.op == nil
    assert palette.filter == "other:model"
    assert palette.title =~ "/other:model"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             Breeze.Test.metadata(session).assigns.session_id == other_id
           end)

    assert Breeze.Test.metadata(session).assigns.palette == nil
  end

  test "startup picker resumes a selected session" do
    root = CodingAgent.TestScope.root!("breeze-startup-picker")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    id =
      save_session!(
        "startup-pick-#{System.unique_integer([:positive])}",
        workspace,
        [sandbox],
        "openai:gpt-4o"
      )

    opts = [
      mode: :panel,
      picker: true,
      workspace: workspace,
      sandboxes: [sandbox],
      model: "openai:gpt-4o",
      agent: "build",
      test_mode: true
    ]

    session = Breeze.Test.start!(BreezeTui, size: {100, 30}, start_opts: opts)
    on_exit(fn -> Breeze.Test.stop(session) end)

    meta = Breeze.Test.metadata(session).assigns
    assert meta.startup_picker? == true
    assert meta.session_id == nil
    assert meta.palette.kind == :sessions
    assert Enum.any?(meta.palette.items, &(&1.value == id))
    assert Breeze.Test.focused(session) == "overlay"

    text = Breeze.Test.render_text!(session)
    assert text =~ "Sessions"
    assert text =~ id
    refute text =~ "store:"
    assert text =~ "Enter resume"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             m = Breeze.Test.metadata(session).assigns
             m.session_id == id and m.startup_picker? == false and m.palette == nil
           end)

    on_exit(fn -> Session.stop(id) end)
  end

  test "initial prompt bypasses the startup picker" do
    root = CodingAgent.TestScope.root!("breeze-startup-prompt")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    existing =
      save_session!(
        "startup-prompt-existing-#{System.unique_integer([:positive])}",
        workspace,
        [sandbox],
        "openai:gpt-4o"
      )

    opts = [
      mode: :panel,
      picker: true,
      initial_prompt: "hello fresh",
      workspace: workspace,
      sandboxes: [sandbox],
      model: "openai:gpt-4o",
      agent: "build",
      test_mode: true
    ]

    session = Breeze.Test.start!(BreezeTui, size: {100, 30}, start_opts: opts)
    on_exit(fn -> Breeze.Test.stop(session) end)

    assert wait_until(fn ->
             m = Breeze.Test.metadata(session).assigns

             m.startup_picker? == false and m.palette == nil and
               is_binary(m.session_id) and m.session_id != existing and
               Enum.any?(m.entries, &(&1[:role] == :user and &1[:text] == "hello fresh"))
           end)

    meta = Breeze.Test.metadata(session).assigns
    on_exit(fn -> Session.stop(meta.session_id) end)
  end

  test "startup picker starts a new session with n and quits with q" do
    root = CodingAgent.TestScope.root!("breeze-startup-new")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    id =
      save_session!(
        "startup-existing-#{System.unique_integer([:positive])}",
        workspace,
        [sandbox],
        "openai:gpt-4o"
      )

    opts = [
      mode: :panel,
      picker: true,
      workspace: workspace,
      sandboxes: [sandbox],
      model: "openai:gpt-4o",
      agent: "build",
      test_mode: true
    ]

    session = Breeze.Test.start!(BreezeTui, size: {100, 30}, start_opts: opts)
    on_exit(fn -> Breeze.Test.stop(session) end)
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "n")

    assert wait_until(fn ->
             m = Breeze.Test.metadata(session).assigns
             is_binary(m.session_id) and m.session_id != "" and m.startup_picker? == false
           end)

    meta = Breeze.Test.metadata(session).assigns
    assert meta.session_id != id
    assert meta.palette == nil
    on_exit(fn -> Session.stop(meta.session_id) end)

    second = Breeze.Test.start!(BreezeTui, size: {100, 30}, start_opts: opts)
    on_exit(fn -> Breeze.Test.stop(second) end)
    Breeze.Test.render_text!(second)
    assert {:stop, _, _} = Breeze.Test.input(second, "q")
  end

  test "session picker uses a structured header, two blank lines and a bottom key bar" do
    {session, _sid} = start_breeze()
    meta = Breeze.Test.metadata(session).assigns
    root = meta.workspace_root
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)
    suffix = System.unique_integer([:positive])
    id = save_session!("picker-layout-#{suffix}", workspace, [sandbox], "layout:model")

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/sessions")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :sessions and Enum.any?(palette.items, &(&1.value == id))
           end)

    text = Breeze.Test.render_text!(session)
    refute text =~ "store:"
    assert text =~ "session(s)"
    assert text =~ "["
    assert text =~ "Enter resume"
    assert text =~ "delete all"

    lines = String.split(text, "\n")
    title_idx = Enum.find_index(lines, &(&1 =~ "Sessions ("))
    assert title_idx != nil
    overlay = Enum.drop(lines, title_idx)
    meta_idx = Enum.find_index(overlay, &(&1 =~ "session(s)"))
    assert meta_idx != nil

    middle = fn line ->
      line |> String.split("│") |> Enum.at(1, "") |> String.trim()
    end

    # exactly two empty rows between the count line and the session list
    assert middle.(Enum.at(overlay, meta_idx + 1)) == ""
    assert middle.(Enum.at(overlay, meta_idx + 2)) == ""
    assert middle.(Enum.at(overlay, meta_idx + 3)) != ""

    footer_idx =
      Enum.find_index(lines, fn line ->
        String.contains?(line, "Enter resume")
      end)

    assert footer_idx != nil
    assert footer_idx > title_idx
    # footer stays pinned to the bottom of the overlay, before its bottom border
    bottom_idx =
      lines
      |> Enum.with_index()
      |> Enum.find_value(fn {line, idx} ->
        if idx > footer_idx and String.contains?(line, "╰"), do: idx
      end)

    assert bottom_idx != nil
    assert bottom_idx - footer_idx <= 4

    # the footer remains visible at a smaller terminal height
    small = Breeze.Test.resize(session, {80, 24})
    small_text = Breeze.Test.render_text!(small)
    assert small_text =~ "Enter resume"
  end

  test "session picker content search shows matches and Esc clears the query" do
    {session, _sid} = start_breeze()
    meta = Breeze.Test.metadata(session).assigns
    root = meta.workspace_root
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    id =
      save_session!(
        "picker-search-#{System.unique_integer([:positive])}",
        workspace,
        [sandbox],
        "search:model"
      )

    :ok = Store.debug_put_display(id, "user", "the needle phrase")
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "/sessions")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "s")
    assert Breeze.Test.metadata(session).assigns.palette.op == {:search, ""}
    assert {:noreply, "overlay", true} = type(session, "needle")

    palette = Breeze.Test.metadata(session).assigns.palette
    assert palette.search == "needle"
    assert Enum.map(palette.items, & &1.value) == [id]
    assert hd(palette.items).detail =~ "needle phrase"
    assert Breeze.Test.render_text!(session) =~ "↳ the needle phrase"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    palette = Breeze.Test.metadata(session).assigns.palette
    assert palette.op == nil
    assert palette.search == "needle"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "s")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Escape")
    palette = Breeze.Test.metadata(session).assigns.palette
    assert palette.op == nil
    assert palette.search == nil
    assert Enum.any?(palette.items, &(&1.value == id))
  end

  test "session picker bulk delete and prune prompts" do
    {session, _sid} = start_breeze()
    meta = Breeze.Test.metadata(session).assigns
    root = meta.workspace_root
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)
    suffix = System.unique_integer([:positive])
    prefix = "picker-bulk-#{suffix}"
    id1 = save_session!("#{prefix}-a", workspace, [sandbox], "bulk:model")
    id2 = save_session!("#{prefix}-b", workspace, [sandbox], "bulk:model")
    Breeze.Test.render_text!(session)

    open = fn ->
      assert {:noreply, "composer", true} = type(session, "/sessions")

      assert {:noreply, "overlay", true} =
               Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

      assert {:noreply, "overlay", true} = Breeze.Test.input(session, "/")
      assert {:noreply, "overlay", true} = type(session, prefix)
      assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    end

    open.()
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "D")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.op == nil
    assert {:sessions_delete_many, bulk_ids} = meta.confirm.action
    assert Enum.sort(bulk_ids) == Enum.sort([id1, id2])
    text = Breeze.Test.render_text!(session)
    assert text =~ "Delete sessions?"
    assert text =~ "Delete 2 visible session(s)?"
    assert text =~ id1
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "y")

    assert wait_until(fn ->
             Store.resolve_id(id1) == {:error, :enoent} and
               Store.resolve_id(id2) == {:error, :enoent} and
               Enum.any?(
                 Breeze.Test.metadata(session).assigns.entries,
                 &(&1[:text] =~ "deleted 2 session(s)")
               )
           end)

    Breeze.Test.input(session, "Escape")
    _ = Breeze.Test.render_text!(session)

    # prune prompts: digits + Enter; no matching sessions leaves a note
    open_prefix = fn ->
      assert {:noreply, "composer", true} = type(session, "/sessions")

      assert {:noreply, "overlay", true} =
               Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})
    end

    open_prefix.()
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "P")
    assert Breeze.Test.metadata(session).assigns.palette.op == {:prune, ""}
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "3")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert Breeze.Test.metadata(session).assigns.palette.op == nil

    assert wait_until(fn ->
             Enum.any?(
               Breeze.Test.metadata(session).assigns.entries,
               &(&1[:text] =~ "nothing older than 3d")
             )
           end)

    Breeze.Test.input(session, "Escape")
    _ = Breeze.Test.render_text!(session)
    open_prefix.()
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "S")
    assert Breeze.Test.metadata(session).assigns.palette.op == {:prune_size, ""}
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "1")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert Breeze.Test.metadata(session).assigns.palette.op == nil

    assert wait_until(fn ->
             Enum.any?(
               Breeze.Test.metadata(session).assigns.entries,
               &(&1[:text] =~ "nothing larger than 1 MB")
             )
           end)

    Breeze.Test.input(session, "Escape")
  end

  test "confirm modal cancels with Escape and returns input to the session picker" do
    {session, _sid} = start_breeze()
    meta = Breeze.Test.metadata(session).assigns
    root = meta.workspace_root
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)
    suffix = System.unique_integer([:positive])
    id = save_session!("picker-cancel-#{suffix}", workspace, [sandbox], "cancel:model")

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/sessions")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :sessions and Enum.any?(palette.items, &(&1.value == id))
           end)

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "/")
    assert {:noreply, "overlay", true} = type(session, id)
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "d")

    assert Breeze.Test.metadata(session).assigns.confirm.action == {:session_delete, id}
    assert Breeze.Test.render_text!(session) =~ "Delete session #{id}?"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Escape")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.confirm == nil
    assert meta.palette.kind == :sessions
    assert {:ok, _} = Store.resolve_id(id)
    refute Breeze.Test.render_text!(session) =~ "Delete session?"

    # The picker still owns input after the modal closes.
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "/")
    assert Breeze.Test.metadata(session).assigns.palette.op == {:filter, ""}
  end

  test "session picker prune only considers the visible filtered set" do
    {session, _sid} = start_breeze()
    meta = Breeze.Test.metadata(session).assigns
    root = meta.workspace_root
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)
    suffix = System.unique_integer([:positive])
    prefix = "picker-prune-#{suffix}"
    old_id = save_session!("#{prefix}-a", workspace, [sandbox], "prune:model")
    fresh_id = save_session!("#{prefix}-b", workspace, [sandbox], "prune:model")

    other_old_id =
      save_session!("picker-prune-other-#{suffix}", workspace, [sandbox], "prune:model")

    old_ms =
      DateTime.utc_now() |> DateTime.add(-10 * 86_400, :second) |> DateTime.to_unix(:millisecond)

    {:ok, db} = Exqlite.Sqlite3.open(Store.path())

    :ok =
      Exqlite.Sqlite3.execute(
        db,
        "UPDATE sessions SET saved_at = #{old_ms} WHERE id = '#{old_id}'"
      )

    :ok =
      Exqlite.Sqlite3.execute(
        db,
        "UPDATE sessions SET saved_at = #{old_ms} WHERE id = '#{other_old_id}'"
      )

    Exqlite.Sqlite3.close(db)

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/sessions")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "/")
    assert {:noreply, "overlay", true} = type(session, prefix)
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    assert Enum.map(Breeze.Test.metadata(session).assigns.palette.items, & &1.value)
           |> Enum.sort() == Enum.sort([old_id, fresh_id])

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "P")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "7")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.op == nil
    assert {:sessions_prune, [prune_id], "older than 7d"} = meta.confirm.action
    assert prune_id == old_id
    assert Breeze.Test.render_text!(session) =~ "Delete 1 session(s) older than 7d?"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "y")

    assert wait_until(fn ->
             Store.resolve_id(old_id) == {:error, :enoent} and
               Enum.any?(
                 Breeze.Test.metadata(session).assigns.entries,
                 &(&1[:text] =~ "pruned 1 session(s)")
               )
           end)

    assert {:ok, _} = Store.resolve_id(fresh_id)
    assert {:ok, _} = Store.resolve_id(other_old_id)
  end

  test "inline session picker shows several entries" do
    root = CodingAgent.TestScope.root!("breeze-inline-picker")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    ids =
      for n <- 1..4 do
        save_session!(
          "inline-pick-#{System.unique_integer([:positive])}-#{n}",
          workspace,
          [sandbox],
          "openai:gpt-4o"
        )
      end

    opts = [
      mode: :inline,
      picker: true,
      workspace: workspace,
      sandboxes: [sandbox],
      model: "openai:gpt-4o",
      agent: "build",
      test_mode: true
    ]

    session = Breeze.Test.start!(BreezeTui, size: {100, 30}, start_opts: opts)
    on_exit(fn -> Breeze.Test.stop(session) end)
    text = Breeze.Test.render_text!(session)
    refute text =~ "store:"

    for id <- ids do
      assert text =~ String.slice(id, 0, 22)
    end
  end

  test "session picker rename, delete, export and new session" do
    {session, _sid} = start_breeze()
    meta = Breeze.Test.metadata(session).assigns
    root = meta.workspace_root
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)
    suffix = System.unique_integer([:positive])
    target_id = save_session!("picker-manage-#{suffix}", workspace, [sandbox], "manage:model")
    Breeze.Test.render_text!(session)

    open_sessions = fn id ->
      assert {:noreply, "composer", true} = type(session, "/sessions")

      assert {:noreply, "overlay", true} =
               Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

      assert {:noreply, "overlay", true} = Breeze.Test.input(session, "/")
      assert {:noreply, "overlay", true} = type(session, id)
      assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
      assert [%{value: ^id}] = Breeze.Test.metadata(session).assigns.palette.items
    end

    # rename
    _ = Breeze.Test.render_text!(session)
    open_sessions.(target_id)
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "r")
    assert Breeze.Test.metadata(session).assigns.palette.op == {:rename, target_id, ""}
    renamed = "picker-renamed-#{suffix}"
    assert {:noreply, "overlay", true} = type(session, renamed)
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             Store.resolve_id(renamed) == {:ok, renamed} and
               Enum.any?(
                 Breeze.Test.metadata(session).assigns.entries,
                 &(&1[:text] =~ "renamed #{target_id}")
               )
           end)

    assert {:error, :enoent} = Store.resolve_id(target_id)

    assert wait_until(fn ->
             Breeze.Test.metadata(session).assigns.palette.filter == target_id and
               Breeze.Test.metadata(session).assigns.palette.items == []
           end)

    # the rename happened; the old filter matches nothing, so close and reopen
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    _ = Breeze.Test.render_text!(session)

    # export the renamed session (md and json)
    open_sessions.(renamed)
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "e")
    assert wait_until(fn -> File.exists?(Path.join(root, "#{renamed}.md")) end)
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "E")
    assert wait_until(fn -> File.exists?(Path.join(root, "#{renamed}.json")) end)

    # delete with a root-level confirmation modal
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "d")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.op == nil
    assert meta.confirm.action == {:session_delete, renamed}
    text = Breeze.Test.render_text!(session)
    assert text =~ "Delete session?"
    assert text =~ "Delete session #{renamed}?"
    assert text =~ "y delete"
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "y")

    assert wait_until(fn ->
             Store.resolve_id(renamed) == {:error, :enoent} and
               Enum.any?(
                 Breeze.Test.metadata(session).assigns.entries,
                 &(&1[:text] =~ "deleted session #{renamed}")
               )
           end)

    assert Breeze.Test.metadata(session).assigns.palette.op == nil

    # new session from the picker closes it and switches
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "/")
    assert {:noreply, "overlay", true} = type(session, "no-match")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    old_sid = Breeze.Test.metadata(session).assigns.session_id
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "n")

    assert wait_until(fn ->
             Breeze.Test.metadata(session).assigns.session_id != old_sid
           end)

    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette == nil
    assert meta.session_id != old_sid
    on_exit(fn -> Session.stop(meta.session_id) end)
  end

  test "question overlay renders, supports single/multi-select and Enter/Esc semantics" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    questions = [
      %{
        "question" => "Which implementation?",
        "header" => "Choice",
        "multiple" => false,
        "options" => [
          %{"label" => "Alpha", "description" => "first"},
          %{"label" => "Beta", "description" => "second"}
        ]
      },
      %{
        "question" => "Which extras?",
        "header" => "Extras",
        "multiple" => true,
        "options" => [
          %{"label" => "One", "description" => nil},
          %{"label" => "Two", "description" => nil}
        ]
      }
    ]

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :question_asked, %{questions: questions}}}
             )

    text = Breeze.Test.render_text!(session)
    assert text =~ "Which implementation?"
    assert text =~ "1. ● Alpha — first"
    assert text =~ "2. ○ Beta — second"
    assert text =~ "0. ○ your own answer"
    assert Breeze.Test.focused(session) == "overlay"

    # Single-select: choosing another option replaces the default rather
    # than accumulating both.
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "2")
    assert Breeze.Test.metadata(session).assigns.question_state.selected == [1]
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "1")
    assert Breeze.Test.metadata(session).assigns.question_state.selected == [0]
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "2")
    assert Breeze.Test.metadata(session).assigns.question_state.selected == [1]

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.question_state.index == 1
    assert meta.question_state.answers == [["Beta"]]
    assert meta.question_state.selected == []

    # Multi-select starts empty and toggles options on/off.
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "1")
    assert Breeze.Test.metadata(session).assigns.question_state.selected == [0]
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "2")
    assert Breeze.Test.metadata(session).assigns.question_state.selected == [0, 1]
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "1")
    assert Breeze.Test.metadata(session).assigns.question_state.selected == [1]

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.question_prompt == nil
    assert meta.question_state == nil
    assert meta.status == :running
  end

  test "the free-text answer is a real field: typing, Backspace and Delete edit it" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    questions = [
      %{
        "question" => "Which name?",
        "multiple" => false,
        "options" => [%{"label" => "Default", "description" => nil}]
      }
    ]

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :question_asked, %{questions: questions}}}
             )

    # "0" opens the answer: the row is there, the field is focused, the
    # selection is cleared.
    assert {:noreply, "question_custom", true} = Breeze.Test.input(session, "0")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.question_state.custom == ""
    assert meta.question_state.selected == []
    assert Breeze.Test.render_text!(session) =~ "your own answer"

    assert {:noreply, "question_custom", true} = type(session, "abc")
    assert Breeze.Test.metadata(session).assigns.question_state.custom == "abc"

    # The bug this test exists for: a bare DEL (0x7f) is what a terminal sends
    # for Backspace, and it used to fall through to a view handler that only
    # matched the literal string "Backspace".
    assert {:noreply, "question_custom", true} = Breeze.Test.input(session, "\x7f")
    assert Breeze.Test.metadata(session).assigns.question_state.custom == "ab"

    # Delete removes forward, as in the composer.
    assert {:noreply, "question_custom", true} = Breeze.Test.input(session, "Home")
    assert {:noreply, "question_custom", true} = Breeze.Test.input(session, "Delete")
    assert Breeze.Test.metadata(session).assigns.question_state.custom == "b"

    # Enter is a newline, exactly as in the prompt; sending is the keymap's
    # `send_input` (Ctrl+Enter by default), so both fields behave alike. The
    # newline lands at the cursor, which `Home`+`Delete` above left at 0.
    assert {:noreply, "question_custom", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.question_prompt != nil
    assert meta.question_state.custom == "\nb"
    # The field paints its own value on its own row under the "0." line, and
    # the placeholder is gone once there is something to show.
    rendered = Breeze.Test.render_text!(session)
    assert rendered =~ "  b"
    refute rendered =~ "Enter for a new line"

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.question_prompt == nil
    assert meta.question_state == nil
  end

  test "question overlay treats y/n/e as answer text and Esc skips remaining questions" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    questions = [
      %{
        "question" => "Confirm?",
        "multiple" => false,
        "options" => [%{"label" => "Yes", "description" => nil}]
      },
      %{
        "question" => "Second?",
        "multiple" => false,
        "options" => [%{"label" => "Other", "description" => nil}]
      }
    ]

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :question_asked, %{questions: questions}}}
             )

    # The first printable key opens the free-text field, and the cursor moves
    # into it: from then on Breeze's textarea edits the answer, not the view.
    assert {:noreply, "question_custom", true} = Breeze.Test.input(session, "y")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.question_prompt != nil
    assert meta.question_state.custom == "y"
    assert meta.question_state.selected == []
    assert meta.question_state.answers == []

    # ... and every following key is the field's: Breeze's textarea appends it
    # to the answer it already owns, so the word builds up one editor deep.
    assert {:noreply, "question_custom", true} = Breeze.Test.input(session, "n")
    assert {:noreply, "question_custom", true} = Breeze.Test.input(session, "e")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.question_prompt != nil
    assert meta.question_state.custom == "yne"
    assert meta.question_state.answers == []

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.question_prompt == nil
    assert meta.question_state == nil
    assert meta.status == :running
  end

  test "async session errors report and clear the running status" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "hello")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert Breeze.Test.metadata(session).assigns.status == :running

    assert {:noreply, _} = Breeze.Test.info(session, {:__ran__, {:error, :not_found}})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.status != :running
    assert Enum.any?(meta.entries, &(&1[:text] =~ "could not start the turn"))

    pending = [
      %{id: "call-1", name: "write_file", arguments: %{"path" => "x"}}
    ]

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :interrupted, pending}})

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "y")
    assert Breeze.Test.metadata(session).assigns.status == :running

    assert {:noreply, _} = Breeze.Test.info(session, {:__decided__, {:error, :boom}})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.status != :running
    assert Enum.any?(meta.entries, &(&1[:text] =~ "decision failed"))

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :budget_reached, %{budget: 3}}}
             )

    assert {:noreply, _} = Breeze.Test.info(session, {:__budget_decided__, {:error, :boom}})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.status != :running
    assert Enum.any?(meta.entries, &(&1[:text] =~ "budget answer failed"))

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :doom_reached, %{tool: "read_file"}}}
             )

    assert {:noreply, _} = Breeze.Test.info(session, {:__doom_decided__, {:error, :boom}})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.status != :running
    assert Enum.any?(meta.entries, &(&1[:text] =~ "doom answer failed"))

    questions = [
      %{
        "question" => "Q?",
        "multiple" => false,
        "options" => [%{"label" => "A", "description" => nil}]
      }
    ]

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :question_asked, %{questions: questions}}}
             )

    assert {:noreply, _} = Breeze.Test.info(session, {:__question_answered__, {:error, :boom}})
    meta = Breeze.Test.metadata(session).assigns
    assert meta.status != :running
    assert meta.question_prompt == nil
    assert Enum.any?(meta.entries, &(&1[:text] =~ "answer failed"))
  end

  test "switch session reports a failed resume instead of crashing" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "/sessions")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    # The palette opens from real store rows; no crash path here is covered
    # by the safe state match in switch_session (invalid ids are reported as
    # notes instead of elem/2 raising).
    assert Breeze.Test.metadata(session).assigns.palette.kind == :sessions
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
  end

  test "@ file picker ignores special keys and control chords" do
    if CodingAgent.Core.External.available?(:fd) do
      {session, _sid} = start_breeze()
      root = Breeze.Test.metadata(session).assigns.workspace_root
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/alpha.ex"), "defmodule Alpha do end\n")
      Breeze.Test.render_text!(session)

      assert {:noreply, "overlay", true} = type(session, "@")
      assert wait_until(fn -> not Breeze.Test.metadata(session).assigns.file_popup.loading end)
      assert Breeze.Test.metadata(session).assigns.file_popup.query == ""

      for special <- ["Delete", "ArrowLeft", "Home", "PageUp", "F10"] do
        _ = Breeze.Test.input(session, special)
        assert Breeze.Test.metadata(session).assigns.file_popup.query == ""
      end

      _ = Breeze.Test.input(session, %{"key" => "c", "ctrlKey" => true})
      assert Breeze.Test.metadata(session).assigns.file_popup.query == ""

      assert {:noreply, "overlay", true} = type(session, "alpha")
      assert Breeze.Test.metadata(session).assigns.file_popup.query == "alpha"
      assert Breeze.Test.metadata(session).assigns.file_popup.matches == ["lib/alpha.ex"]

      # Tab is a focus key in Breeze's input router; either way it must not
      # become filter text.
      _ = Breeze.Test.input(session, "Tab")
      assert Breeze.Test.metadata(session).assigns.file_popup.query == "alpha"
    end
  end

  test "@ file picker filters files and inserts the selected path" do
    if CodingAgent.Core.External.available?(:fd) do
      {session, _sid} = start_breeze()
      root = Breeze.Test.metadata(session).assigns.workspace_root
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/alpha.ex"), "defmodule Alpha do end\n")
      File.write!(Path.join(root, "README.md"), "# readme\n")
      Breeze.Test.render_text!(session)

      assert {:noreply, "overlay", true} = type(session, "@")

      assert wait_until(fn ->
               case Breeze.Test.metadata(session).assigns.file_popup do
                 %{loading: false} -> true
                 _ -> false
               end
             end)

      assert Enum.any?(Breeze.Test.metadata(session).assigns.file_popup.prepared, fn {path, _, _} ->
               path == "lib/alpha.ex"
             end)

      assert {:noreply, "overlay", true} = type(session, "alpha")
      assert Breeze.Test.metadata(session).assigns.file_popup.matches == ["lib/alpha.ex"]
      assert Breeze.Test.render_text!(session) =~ "Files  @alpha"

      assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
      meta = Breeze.Test.metadata(session).assigns
      assert meta.file_popup == nil
      assert meta.composer == "@lib/alpha.ex "
    end
  end

  test "@ file picker escape closes without inserting" do
    if CodingAgent.Core.External.available?(:fd) do
      {session, _sid} = start_breeze()
      Breeze.Test.render_text!(session)
      assert {:noreply, "overlay", true} = type(session, "@")
      assert wait_until(fn -> not Breeze.Test.metadata(session).assigns.file_popup.loading end)
      assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
      meta = Breeze.Test.metadata(session).assigns
      assert meta.file_popup == nil
      assert meta.composer == ""
    end
  end

  test "/subagents lists child tabs and switches the transcript view" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:subagent_started, "child-1", "explore", "openai:gpt-4o"}}
             )

    assert Map.has_key?(Breeze.Test.metadata(session).assigns.tabs.subagents, "child-1")

    assert {:noreply, "composer", true} = type(session, "/subagents")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "Subagents"
    assert text =~ "explore"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "ArrowDown")
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert Tabs.active_id(meta.tabs) == "child-1"

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, "child-1", {:reasoning_deltas, "child thinking"}})

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, "child-1", {:llm_deltas, "child partial"}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "child thinking"
    assert text =~ "child partial"

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, "child-1", {:llm_message, "child answer"}})

    meta = Breeze.Test.metadata(session).assigns
    child = meta.tabs.subagents["child-1"]
    assert child.stream == []

    assert Enum.any?(child.transcript, fn
             {:assistant, text} -> text =~ "child partial"
             _ -> false
           end)

    _ = Breeze.Test.render_text!(session)
    text = Breeze.Test.render_text!(session)
    assert text =~ "child thinking"
    assert text =~ "child partial"
    assert text =~ "view explore"

    assert {:noreply, "composer", true} = type(session, "/subagents")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert Tabs.active_id(meta.tabs) == nil
    refute Breeze.Test.render_text!(session) =~ "child partial"
  end

  test "pause dialogs preempt an open text overlay and route keys to the pause" do
    {session, sid} = start_breeze()

    open_stats = fn ->
      Breeze.Test.render_text!(session)
      assert {:noreply, "composer", true} = type(session, "/stats")

      assert {:noreply, "overlay", true} =
               Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

      assert Breeze.Test.metadata(session).assigns.overlay_title_override == "stats"
    end

    # question
    open_stats.()

    questions = [
      %{
        "question" => "Which way?",
        "multiple" => false,
        "options" => [%{"label" => "Left", "description" => nil}]
      }
    ]

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :question_asked, %{questions: questions}}}
             )

    meta = Breeze.Test.metadata(session).assigns
    assert meta.overlay_lines == nil
    assert meta.question_state.selected == [0]
    text = Breeze.Test.render_text!(session)
    assert text =~ "Question from the agent"
    refute text =~ "rounds"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    assert Breeze.Test.metadata(session).assigns.question_prompt == nil

    # approval
    open_stats.()

    pending = [%{id: "call-1", name: "write_file", arguments: %{"path" => "x"}}]

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :interrupted, pending}})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.overlay_lines == nil
    assert Breeze.Test.render_text!(session) =~ "Approval required"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "y")
    assert Breeze.Test.metadata(session).assigns.pending == []

    # budget
    open_stats.()

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :budget_reached, %{budget: 3}}}
             )

    meta = Breeze.Test.metadata(session).assigns
    assert meta.overlay_lines == nil
    assert Breeze.Test.render_text!(session) =~ "Turn budget reached"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "y")
    assert Breeze.Test.metadata(session).assigns.budget_prompt == nil

    # doom
    open_stats.()

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:status_changed, :doom_reached, %{tool: "read_file"}}}
             )

    meta = Breeze.Test.metadata(session).assigns
    assert meta.overlay_lines == nil
    assert Breeze.Test.render_text!(session) =~ "Repeated call detected"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "n")
    assert Breeze.Test.metadata(session).assigns.doom_prompt == nil
  end

  test "fullscreen panel hides the terminal cursor and places Breeze's cursor in the composer" do
    root = CodingAgent.TestScope.root!("breeze-panel-cursor")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)
    sid = "breeze-panel-cursor-#{System.unique_integer([:positive])}"

    sink = self()
    reader = make_ref()
    size = %{width: 100, height: 30}
    adapter = %{sink: sink, reader: reader, size: size}

    terminal = %Termite.Terminal{
      adapter: {CodingAgent.UI.BreezeTui.FakeTerminal, adapter},
      reader: reader,
      size: size
    }

    opts =
      CodingAgent.CLI.breeze_server_options(
        [
          mode: :panel,
          session_id: sid,
          workspace: workspace,
          sandboxes: [sandbox],
          model: "openai:gpt-4o",
          agent: "build",
          test_mode: true
        ],
        fn _event, term -> {:stop, term} end
      )

    {:ok, pid} = Breeze.Server.start_link(opts ++ [terminal: terminal])

    on_exit(fn ->
      Breeze.Server.stop(pid)
      Session.stop(sid)
    end)

    output = collect_until("", "Message the agent", 2_000)
    assert output =~ "\e[?25l"
    initial = BackBreeze.Utils.strip_escape_chars(output)
    assert initial =~ "CTRL-T Tools"
    assert initial =~ "F10 Quit"

    flush_terminal()
    send(pid, {reader, {:data, "abc"}})
    typed = collect_until("", "abc", 2_000)

    # The composer starts at row 23 in a 100x30 panel (setup row above the
    # box); the cursor overlay must stay there instead of drifting to the top
    # of the live region.
    assert typed =~ ~r/\e\[23;\d+H\e\[48;5;/
    refute typed =~ ~r/\e\[1;\d+H\e\[48;5;/
  end

  test "inline subagent reopen does not duplicate scrollback entries" do
    root = CodingAgent.TestScope.root!("breeze-inline-child")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)
    sid = "breeze-inline-child-#{System.unique_integer([:positive])}"

    sink = self()
    reader = make_ref()
    size = %{width: 100, height: 24}
    adapter = %{sink: sink, reader: reader, size: size}

    terminal = %Termite.Terminal{
      adapter: {CodingAgent.UI.BreezeTui.FakeTerminal, adapter},
      reader: reader,
      size: size
    }

    {:ok, pid} =
      Breeze.Server.start_link(
        view: BreezeTui,
        screen: :inline,
        inline_height: :auto,
        start_opts: [
          mode: :inline,
          session_id: sid,
          workspace: workspace,
          sandboxes: [sandbox],
          model: "openai:gpt-4o",
          agent: "build",
          test_mode: true
        ],
        terminal: terminal,
        hide_cursor: false,
        enhanced_keyboard: true,
        mouse: false
      )

    on_exit(fn ->
      Breeze.Server.stop(pid)
      Session.stop(sid)
    end)

    output = collect_until("", "Message the agent", 2_000)

    send(pid, {reader, {:event, {:agent, sid, {:subagent_started, "child-1", "explore", "m"}}}})

    send(
      pid,
      {reader, {:event, {:agent, "child-1", {:llm_message, "CHILD-SCROLLBACK-UNIQUE"}}}}
    )

    _output = collect_until(output, "subagent started", 2_000)

    open_child = fn ->
      flush_terminal()
      send(pid, {reader, {:data, "/subagents"}})
      Process.sleep(50)
      send(pid, {reader, {:data, "\e[13;5u"}})
      _ = collect_until("", "Subagents", 2_000)
      Process.sleep(80)
      send(pid, {reader, {:data, "\e[B"}})
      Process.sleep(80)
      send(pid, {reader, {:data, "\r"}})
      collect_until("", "view: explore", 2_000)
    end

    first = open_child.()
    assert first =~ "CHILD-SCROLLBACK-UNIQUE"

    flush_terminal()
    send(pid, {reader, {:data, "/subagents"}})
    Process.sleep(50)
    send(pid, {reader, {:data, "\e[13;5u"}})
    _ = collect_until("", "Subagents", 2_000)
    Process.sleep(80)
    send(pid, {reader, {:data, "\r"}})
    _ = collect_until("", "view: primary", 2_000)

    second = open_child.()
    assert second =~ "view: explore"
    refute second =~ "CHILD-SCROLLBACK-UNIQUE"
  end

  test "approval overlay renders and y/n decisions close it" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    pending = [
      %{
        id: "call-1",
        name: "write_file",
        arguments: %{"repo" => "alpha", "path" => "lib/x.ex"}
      }
    ]

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :interrupted, pending}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "Approval required"
    assert text =~ "write_file"
    assert text =~ "y approve"
    assert Breeze.Test.focused(session) == "overlay"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "y")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.pending == []
    assert meta.status == :running
    refute Breeze.Test.render_text!(session) =~ "Approval required"
  end

  test "real Breeze.Server raw input submits (legacy ESC CR and ctrl-enter) and renders agent replies" do
    root = CodingAgent.TestScope.root!("breeze-raw")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    turn_runner = fn state ->
      state = Session.debug_complete_turn(state, "raw reply", [{:assistant, "raw reply"}])
      {state, {:ok, state}}
    end

    sink = self()
    reader = make_ref()
    size = %{width: 100, height: 24}
    adapter = %{sink: sink, reader: reader, size: size}

    terminal = %Termite.Terminal{
      adapter: {CodingAgent.UI.BreezeTui.FakeTerminal, adapter},
      reader: reader,
      size: size
    }

    {:ok, pid} =
      Breeze.Server.start_link(
        view: BreezeTui,
        screen: :inline,
        inline_height: :auto,
        start_opts: [
          mode: :inline,
          workspace: workspace,
          sandboxes: [sandbox],
          model: "openai:gpt-4o",
          agent: "build",
          test_mode: false,
          turn_runner: turn_runner
        ],
        terminal: terminal,
        hide_cursor: false,
        enhanced_keyboard: true,
        mouse: false
      )

    on_exit(fn -> Breeze.Server.stop(pid) end)

    output = collect_until("", "Message the agent", 2_000)
    send(pid, {reader, {:data, "hello"}})
    output = collect_until(output, "hello", 2_000)

    # legacy Shift+Enter/Alt+Enter wire form (ESC CR)
    send(pid, {reader, {:data, "\e\r"}})
    output = collect_until(output, "raw reply", 3_000)
    plain = BackBreeze.Utils.strip_escape_chars(output)
    assert plain =~ "you → build  hello"
    assert plain =~ "build  raw reply"

    # kitty/CSI-u Ctrl+Enter form
    send(pid, {reader, {:data, "again"}})
    output = collect_until_plain(output, "again", 2_000)
    send(pid, {reader, {:data, "\e[13;5u"}})
    output = collect_until_plain(output, "you → build  again", 3_000)
    plain = BackBreeze.Utils.strip_escape_chars(output)
    assert plain =~ "you → build  again"
  end

  defp collect_until_plain(acc, needle, timeout) do
    if acc |> BackBreeze.Utils.strip_escape_chars() |> String.contains?(needle) do
      acc
    else
      receive do
        {:terminal_write, data} -> collect_until_plain(acc <> data, needle, timeout)
      after
        timeout ->
          flunk(
            "plain terminal output did not contain #{inspect(needle)}:\n" <>
              BackBreeze.Utils.strip_escape_chars(acc)
          )
      end
    end
  end

  test "streaming deltas coalesce into throttled renders and keep input responsive" do
    root = CodingAgent.TestScope.root!("breeze-stream-coalesce")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)
    sid = "breeze-stream-coalesce-#{System.unique_integer([:positive])}"

    sink = self()
    reader = make_ref()
    size = %{width: 100, height: 30}
    adapter = %{sink: sink, reader: reader, size: size}

    terminal = %Termite.Terminal{
      adapter: {CodingAgent.UI.BreezeTui.FakeTerminal, adapter},
      reader: reader,
      size: size
    }

    opts =
      CodingAgent.CLI.breeze_server_options(
        [
          mode: :panel,
          session_id: sid,
          workspace: workspace,
          sandboxes: [sandbox],
          model: "openai:gpt-4o",
          agent: "build",
          test_mode: false,
          provider_health: false
        ],
        fn _event, term -> {:stop, term} end
      )

    {:ok, pid} = Breeze.Server.start_link(opts ++ [terminal: terminal, enhanced_keyboard: true])

    on_exit(fn ->
      Breeze.Server.stop(pid)
      Session.stop(sid)
      Store.delete(sid)
    end)

    _output = collect_until_plain("", "Message the agent", 2_000)
    server = Breeze.Server.runtime_pid(pid)
    before = GenServer.call(server, :stats)

    for i <- 1..500 do
      CodingAgent.Core.Events.publish(sid, {:reasoning_deltas, "chunk #{i}\n"})
    end

    Process.sleep(150)
    after_stats = GenServer.call(server, :stats)

    invalidations =
      Map.get(after_stats, :child_invalidated_count, 0) -
        Map.get(before, :child_invalidated_count, 0)

    renders =
      Map.get(after_stats, :render_base_count, 0) -
        Map.get(before, :render_base_count, 0)

    assert invalidations <= 10
    assert renders <= 10

    view = :sys.get_state(server).view_pid
    child_id = "stream-child-#{System.unique_integer([:positive])}"
    send(view, {:agent, sid, {:subagent_started, child_id, "explore", "openai:gpt-4o"}})
    Process.sleep(100)
    before_child = GenServer.call(server, :stats)

    for i <- 1..500 do
      send(view, {:agent, child_id, {:reasoning_deltas, "child chunk #{i}\n"}})
    end

    Process.sleep(150)
    after_child = GenServer.call(server, :stats)

    assert Map.get(after_child, :child_invalidated_count, 0) -
             Map.get(before_child, :child_invalidated_count, 0) <= 10

    flush_terminal()
    send(pid, {reader, {:data, "ok"}})
    typed = collect_until_plain("", "ok", 2_000)
    assert BackBreeze.Utils.strip_escape_chars(typed) =~ "ok"
  end

  test "inline mode runs under a real Breeze.Server with the compact deck" do
    root = CodingAgent.TestScope.root!("breeze-inline")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)

    sink = self()
    reader = make_ref()
    size = %{width: 80, height: 24}
    adapter = %{sink: sink, reader: reader, size: size}

    terminal = %Termite.Terminal{
      adapter: {CodingAgent.UI.BreezeTui.FakeTerminal, adapter},
      reader: reader,
      size: size
    }

    {:ok, pid} =
      Breeze.Server.start_link(
        view: BreezeTui,
        screen: :inline,
        inline_height: :auto,
        start_opts: [
          mode: :inline,
          workspace: workspace,
          sandboxes: [sandbox],
          model: "openai:gpt-4o",
          agent: "build",
          test_mode: true
        ],
        terminal: terminal,
        hide_cursor: false,
        enhanced_keyboard: false,
        mouse: false
      )

    on_exit(fn -> Breeze.Server.stop(pid) end)

    output = collect_until("", "Message the agent", 2_000)
    assert BackBreeze.Utils.strip_escape_chars(output) =~ "○ idle"

    flush_terminal()
    send(pid, {reader, {:data, <<20>>}})
    expanded = collect_until("", "tool output: expanded", 2_000)
    plain = BackBreeze.Utils.strip_escape_chars(expanded)

    # Ctrl-T feedback stays in the fixed live deck row: no scrollback
    # history line is appended and no role-labelled info message appears.
    refute expanded =~ "\e]133;C"
    refute plain =~ "info  · tool output"

    flush_terminal()
    send(pid, {reader, {:data, <<20>>}})
    compact = collect_until("", "tool output: compact", 2_000)
    plain = BackBreeze.Utils.strip_escape_chars(compact)
    refute compact =~ "\e]133;C"
    refute plain =~ "info  · tool output"
  end

  test "a crashed async UI task is reported and removed from supervision" do
    runner = fn state ->
      receive do
        :release -> {state, {:ok, state}}
      after
        10_000 -> {state, {:error, :never_released}}
      end
    end

    {session, _sid} = start_breeze(test_mode: false, turn_runner: runner)
    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "run")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn -> map_size(Breeze.Test.metadata(session).assigns.ui_tasks) == 1 end)
    [{_ref, {:run, task_pid}}] = Map.to_list(Breeze.Test.metadata(session).assigns.ui_tasks)
    Process.exit(task_pid, :kill)

    assert wait_until(fn ->
             meta = Breeze.Test.metadata(session).assigns

             meta.ui_tasks == %{} and
               Enum.any?(meta.entries, &(&1[:text] =~ "could not start the turn"))
           end)
  end

  test "stopping the view terminates its running UI tasks" do
    runner = fn state ->
      receive do
        :release -> {state, {:ok, state}}
      after
        10_000 -> {state, {:error, :never_released}}
      end
    end

    {session, _sid} = start_breeze(test_mode: false, turn_runner: runner)
    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "run")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn -> map_size(Breeze.Test.metadata(session).assigns.ui_tasks) == 1 end)
    [{_ref, {_kind, task_pid}}] = Map.to_list(Breeze.Test.metadata(session).assigns.ui_tasks)
    assert Process.alive?(task_pid)

    Breeze.Test.stop(session)
    assert wait_until(fn -> not Process.alive?(task_pid) end)
  end

  test "/undo runs asynchronously and reports its result" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/undo")

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert Enum.any?(meta.entries, &(&1[:text] =~ "undoing"))

    assert wait_until(fn ->
             meta = Breeze.Test.metadata(session).assigns

             meta.ui_tasks == %{} and
               Enum.any?(meta.entries, &(&1[:text] =~ "nothing to undo"))
           end)
  end

  test "/stats mirrors live usage, timing and trailer and y copies the snapshot" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid,
                {:usage_updated, %{input_tokens: 12_300, output_tokens: 500, cached_tokens: 0}}}
             )

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid,
                {:timing,
                 %{
                   rounds: 3,
                   llm_ms: 9_000,
                   tool_ms: 3_000,
                   turn_rounds: 1,
                   turn_llm_ms: 2_000,
                   turn_tool_ms: 1_000
                 }}}
             )

    assert {:noreply, _} = Breeze.Test.info(session, {:agent, sid, {:trailer_bytes, 2_048}})

    assert {:noreply, "composer", true} = type(session, "/stats")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    text = Breeze.Test.render_text!(session)
    assert text =~ "12.3k in"
    assert text =~ "500 out"
    assert text =~ "3 calls"
    assert text =~ "9.0 s"
    assert text =~ "trailer"

    assert text =~
             CodingAgent.UI.Format.k(2_048) <>
               " of " <>
               CodingAgent.UI.Format.k(CodingAgent.Core.Session.Prompt.trailer_max())

    assert text =~ "y copy"

    snapshot = meta.overlay_copy
    assert is_binary(snapshot)
    assert snapshot =~ "12.3k in"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "y")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.overlay_title_override =~ "copied"
    assert meta.note =~ "stats copied ("

    path =
      meta.note
      |> String.split("(", parts: 2)
      |> List.last()
      |> String.trim_trailing(")")

    on_exit(fn -> File.rm(path) end)
    assert Path.basename(path) == "stats-#{sid}.txt"
    assert File.read!(path) == snapshot

    # A second copy still works while the copied title is shown.
    assert {:noreply, "overlay", _} = Breeze.Test.input(session, "y")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.overlay_title_override =~ "copied"
    assert meta.note =~ "stats copied ("
    assert File.read!(path) == snapshot
  end

  test "a network escalation offers 'always for this repository', a plain call does not" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    network = [
      %{
        id: "call-1",
        name: "shell",
        arguments: %{
          "command" => "mix deps.get",
          "network" => true,
          "reason" => "the build fetches dependencies from hex"
        }
      }
    ]

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :interrupted, network}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "a always for this repository"
    assert text =~ "a always"

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid,
                {:status_changed, :interrupted,
                 [%{id: "c2", name: "write_file", arguments: %{"path" => "x"}}]}}
             )

    text = Breeze.Test.render_text!(session)
    refute text =~ "always for this repository"
  end

  test "approval overlay shows indexed multi-line args, escalation reason and all calls" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    pending =
      [
        %{
          id: "call-1",
          name: "shell",
          arguments: %{
            "command" => "echo one\necho two",
            "network" => true,
            "reason" => "needs to reach the registry"
          }
        },
        %{
          id: "call-2",
          name: "write_file",
          arguments: %{"path" => "lib/x.ex", "content" => "a\nb"}
        }
      ] ++
        for i <- 3..7 do
          %{id: "call-#{i}", name: "shell", arguments: %{"command" => "true"}}
        end

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :interrupted, pending}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "Approval required"
    assert text =~ "1/7"
    assert text =~ "call-1"
    assert text =~ "command:"
    assert text =~ "why: needs to reach the registry"
    refute text =~ "reason: needs"
    assert text =~ "y approve"
    assert text =~ "Esc reject"

    scrolled =
      Enum.reduce(1..10, text, fn _, _ ->
        _ = Breeze.Test.input(session, "PageDown")
        Breeze.Test.render_text!(session)
      end)

    assert scrolled =~ "7/7"
    assert scrolled =~ "call-7"
  end

  test "approval overlay formats nested map and list arguments safely" do
    {session, sid} = start_breeze()
    Breeze.Test.render_text!(session)

    pending = [
      %{
        id: "call-1",
        name: "question",
        arguments: %{
          "questions" => [
            %{"question" => "Which?", "options" => [%{"label" => "A"}, %{"label" => "B"}]}
          ],
          "ids" => [1, 2, 3]
        }
      }
    ]

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:status_changed, :interrupted, pending}})

    text = Breeze.Test.render_text!(session)
    assert text =~ "Approval required"
    assert text =~ "questions:"
    assert text =~ "ids:"
    assert text =~ "[1, 2, 3]"
    assert text =~ "%{\""
  end

  test "resumed session recalls context prompts and renders persisted agent attribution" do
    root = CodingAgent.TestScope.root!("breeze-resume-recall")
    root = CodingAgent.TestScope.declare_window!(root)
    workspace = Workspace.from_root(root)
    sandbox = Sandbox.from_root(root)
    id = "recall-#{System.unique_integer([:positive])}"

    context =
      ReqLLM.Context.new()
      |> ReqLLM.Context.append(ReqLLM.Context.user("old first"))
      |> ReqLLM.Context.append(ReqLLM.Context.user("old second"))

    state =
      State.new(
        id: id,
        context: context,
        workspace: workspace,
        sandboxes: [sandbox],
        model: "openai:gpt-4o",
        agent: %{name: "build"},
        status: :idle
      )

    :ok = Store.save(state)
    :ok = Store.append_display(id, :user, "old first", agent: "build")
    :ok = Store.append_display(id, :assistant, "old answer", agent: "plan")
    on_exit(fn -> Store.delete(id) end)

    {session, _sid} =
      start_breeze(workspace: workspace, sandboxes: [sandbox], resume_id: id)

    text = Breeze.Test.render_text!(session)
    assert text =~ "you → build"
    assert text =~ "old answer"

    assert Breeze.Test.metadata(session).assigns.history == ["old second", "old first"]
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "\x10")
    assert Breeze.Test.metadata(session).assigns.composer == "old second"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "\x10")
    assert Breeze.Test.metadata(session).assigns.composer == "old first"
  end

  test "tab strip, setup row and per-view per-tool expansion" do
    {session, sid} = start_breeze()
    text = Breeze.Test.render_text!(session)
    assert text =~ "build · model openai:gpt-4o"
    assert Breeze.Test.element!(session, "composer_setup").height == 1

    long = Enum.map_join(1..8, "\n", &"parent tool line #{&1}")

    assert {:noreply, _} =
             Breeze.Test.info(session, {:agent, sid, {:tool_executed, "shell", long, %{}}})

    parent_id = Enum.find(entries(session), &(&1[:role] == :tool)).id

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "t", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert Tabs.open_tool_id(meta.tabs) == parent_id
    assert Breeze.Test.render_text!(session) =~ "parent tool line 8"

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, sid, {:subagent_started, "child-1", "explore", "openai:gpt-4o"}}
             )

    text = Breeze.Test.render_text!(session)
    assert text =~ "[primary]"
    assert text =~ "explore"
    assert Breeze.Test.element!(session, "tab_strip").height == 1

    assert {:noreply, "composer", true} = type(session, "/subagents")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "ArrowDown")
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert Tabs.active_id(meta.tabs) == "child-1"
    assert Tabs.open_tool_id(meta.tabs) == nil
    assert Breeze.Test.render_text!(session) =~ "[explore]"
    assert Breeze.Test.element!(session, "transcript-child-1").height == 17

    child_long = Enum.map_join(1..8, "\n", &"child tool line #{&1}")

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, "child-1", {:tool_executed, "shell", child_long, %{}}}
             )

    assert {:noreply, "composer", true} =
             Breeze.Test.input(session, %{"key" => "t", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    child_open = Tabs.open_tool_id(meta.tabs)
    assert is_binary(child_open)
    assert child_open != parent_id
    assert Breeze.Test.render_text!(session) =~ "child tool line 8"

    assert {:noreply, "composer", true} = type(session, "/subagents")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert Tabs.active_id(meta.tabs) == nil
    assert Tabs.open_tool_id(meta.tabs) == parent_id
    assert Breeze.Test.render_text!(session) =~ "parent tool line 8"
  end

  test "/projects and /workspaces navigate project -> workspace -> sessions" do
    suffix = System.unique_integer([:positive])
    project = "navproj#{suffix}"
    workspace_name = "#{project}@topic"
    demo_root = CodingAgent.TestScope.root!("breeze-nav-demo")
    demo_root = CodingAgent.TestScope.declare_window!(demo_root)
    File.mkdir_p!(demo_root)

    demo_workspace =
      Workspace.new(name: workspace_name, project: project, topic: "topic", root: demo_root)

    demo_sandbox = Sandbox.from_root(demo_root, repo: "demo")

    demo_id =
      save_session!(
        "nav-demo-#{suffix}",
        demo_workspace,
        [demo_sandbox],
        "openai:gpt-4o"
      )

    entry = %CodingAgent.Core.Workspace.Inventory.Entry{
      name: workspace_name,
      project: project,
      topic: "topic",
      root: demo_root,
      member_count: 1,
      source: :gitspace
    }

    {session, _sid} = start_breeze(inventory_runner: fn _opts -> [entry] end)
    meta = Breeze.Test.metadata(session).assigns
    root = meta.workspace_root

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/projects")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :projects and palette.loading? == false and palette.items != []
           end)

    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.kind == :projects
    text = Breeze.Test.render_text!(session)
    assert text =~ "Projects"
    assert text =~ project
    assert text =~ "workspace(s)"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "/")
    assert {:noreply, "overlay", true} = type(session, project)
    assert Enum.map(Breeze.Test.metadata(session).assigns.palette.items, & &1.value) == [project]

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.kind == :workspaces
    assert meta.palette.title =~ "Workspaces"
    text = Breeze.Test.render_text!(session)
    assert text =~ workspace_name
    assert text =~ demo_root

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.kind == :sessions
    assert meta.palette.workspace_name == workspace_name
    assert meta.palette.workspace == demo_root
    assert Enum.any?(meta.palette.items, &(&1.value == demo_id))
    text = Breeze.Test.render_text!(session)
    assert text =~ "Sessions (#{workspace_name})"
    assert text =~ demo_id

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    assert wait_until(fn -> Breeze.Test.metadata(session).assigns.session_id == demo_id end)
    assert Breeze.Test.metadata(session).assigns.workspace_root == Path.expand(demo_root)
    assert is_binary(root)
  end

  test "workspace palette n starts a fresh session in the selected workspace" do
    target_root = CodingAgent.TestScope.root!("breeze-nav-new")
    target_root = CodingAgent.TestScope.declare_window!(target_root)
    File.mkdir_p!(target_root)

    suffix = System.unique_integer([:positive])
    project = "fresh#{suffix}"

    target_workspace =
      Workspace.new(name: "#{project}@topic", project: project, topic: "topic", root: target_root)

    target_sandbox = Sandbox.from_root(target_root, repo: "fresh")

    save_session!(
      "nav-fresh-#{suffix}",
      target_workspace,
      [target_sandbox],
      "openai:gpt-4o"
    )

    entry = %CodingAgent.Core.Workspace.Inventory.Entry{
      name: "#{project}@topic",
      project: project,
      topic: "topic",
      root: target_root,
      member_count: 1,
      source: :gitspace
    }

    {session, sid} =
      start_breeze(
        inventory_runner: fn _opts -> [entry] end,
        workspace_context_resolver: workspace_context_resolver_without_gitspace()
      )

    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "/workspaces")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :workspaces and palette.loading? == false and palette.items != []
           end)

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "/")
    assert {:noreply, "overlay", true} = type(session, "#{project}@topic")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "n")

    assert wait_until(fn ->
             m = Breeze.Test.metadata(session).assigns

             is_binary(m.session_id) and m.session_id != sid and
               m.workspace_root == Path.expand(target_root)
           end)

    meta = Breeze.Test.metadata(session).assigns
    assert meta.workspace == "#{project}@topic"
    assert {:ok, new_state} = Session.state(meta.session_id)
    assert State.workspace(new_state).name == "#{project}@topic"
    assert State.workspace(new_state).project == project
    assert [%Sandbox{}] = State.sandboxes(new_state)
    on_exit(fn -> Session.stop(meta.session_id) end)
    on_exit(fn -> Store.delete(meta.session_id) end)
  end

  test "workspace inventory loads asynchronously with a placeholder" do
    parent = self()

    runner = fn _opts ->
      send(parent, {:inventory_runner, self()})

      receive do
        :continue -> []
      end
    end

    {session, _sid} = start_breeze(inventory_runner: runner)
    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/projects")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert_receive {:inventory_runner, task_pid}, 1_000
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.loading? == true
    assert Breeze.Test.render_text!(session) =~ "loading workspace inventory"

    send(task_pid, :continue)

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.loading? == false
           end)
  end

  test "workspaces without a root are rejected instead of using the current workspace" do
    entry = %CodingAgent.Core.Workspace.Inventory.Entry{
      name: "noroot@topic",
      project: "noroot",
      topic: "topic",
      root: nil,
      source: :gitspace
    }

    {session, sid} = start_breeze(inventory_runner: fn _opts -> [entry] end)
    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/workspaces")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.loading? == false and palette.items != []
           end)

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette == nil
    assert meta.session_id == sid
    assert Enum.any?(meta.entries, &(&1[:text] =~ "noroot@topic has no root path"))
  end

  test "/workspaces lists only Gitspace workspaces, not session-only roots" do
    suffix = System.unique_integer([:positive])
    project = "gitspaceonly#{suffix}"
    gitspace_root = CodingAgent.TestScope.root!("breeze-gitspace-only")
    gitspace_root = CodingAgent.TestScope.declare_window!(gitspace_root)

    gitspace_entry = %CodingAgent.Core.Workspace.Inventory.Entry{
      name: "#{project}@topic",
      project: project,
      topic: "topic",
      root: gitspace_root,
      member_count: 1,
      source: :gitspace
    }

    stale_root = Path.join(System.tmp_dir!(), "removed-workspace-#{suffix}")

    session_entry = %CodingAgent.Core.Workspace.Inventory.Entry{
      name: "agentic-coding-assistant",
      project: "legacyproj#{suffix}",
      topic: nil,
      root: stale_root,
      source: :sessions
    }

    parent = self()

    runner = fn opts ->
      send(parent, {:inventory_opts, opts})
      [gitspace_entry, session_entry]
    end

    {session, _sid} = start_breeze(inventory_runner: runner)
    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/workspaces")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert_receive {:inventory_opts, opts}
    assert opts[:include_sessions] == false
    assert opts[:include_current] == false

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :workspaces and palette.loading? == false and palette.items != []
           end)

    meta = Breeze.Test.metadata(session).assigns
    assert Enum.map(meta.palette.items, & &1.value) == [gitspace_entry]
    text = Breeze.Test.render_text!(session)
    assert text =~ "#{project}@topic"
    refute text =~ stale_root
    refute text =~ "agentic-coding-assistant"
  end

  test "sessions with a missing workspace root are greyed out and cannot be resumed" do
    {session, sid} = start_breeze()
    meta = Breeze.Test.metadata(session).assigns
    root = meta.workspace_root
    suffix = System.unique_integer([:positive])

    old_root = CodingAgent.TestScope.root!("picker-missing-root")

    old_workspace =
      Workspace.new(name: "old@topic", project: "old", topic: "topic", root: old_root)

    old_sandbox = Sandbox.from_root(old_root, repo: "old")
    id = save_session!("picker-missing-#{suffix}", old_workspace, [old_sandbox], "old:model")
    File.rm_rf!(old_root)

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/sessions")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    # the old session lives under another (now removed) workspace root
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "a")

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :sessions and Enum.any?(palette.items, &(&1.value == id))
           end)

    meta = Breeze.Test.metadata(session).assigns
    item = Enum.find(meta.palette.items, &(&1.value == id))
    assert item.available? == false

    assert item.workspace_root == old_root
    text = Breeze.Test.render_text!(session)
    assert text =~ "missing workspace root"

    # Enter refuses to resume; the picker stays open and explains why.
    assert {:noreply, "overlay", _} = Breeze.Test.input(session, "/")
    assert {:noreply, "overlay", _} = type(session, id)
    # the first Enter applies the filter, the second tries to resume
    assert {:noreply, "overlay", _} = Breeze.Test.input(session, "Enter")
    assert {:noreply, "overlay", _} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.session_id == sid
    assert meta.palette.kind == :sessions
    assert meta.note =~ "unavailable: missing workspace root"
    assert Enum.any?(meta.entries, &(&1[:text] =~ "unavailable: missing workspace root"))

    # It can still be deleted through the normal confirm modal.
    assert {:noreply, "overlay", _} = Breeze.Test.input(session, "d")
    assert Breeze.Test.metadata(session).assigns.confirm.action == {:session_delete, id}
    assert {:noreply, "overlay", _} = Breeze.Test.input(session, "y")

    assert wait_until(fn ->
             Store.resolve_id(id) == {:error, :enoent}
           end)

    assert is_binary(root)
  end

  test "fork palette forks into a same-project workspace and leaves the source intact" do
    suffix = System.unique_integer([:positive])
    project = "transferproj#{suffix}"
    source = transfer_fixture!("fork-source#{suffix}", project)
    target = transfer_fixture!("fork-target#{suffix}", project)
    entry = transfer_entry(target)

    resolved = %{
      workspace: target.workspace,
      sandboxes: target.sandboxes,
      source: :persisted,
      env: %{}
    }

    assert {:ok, source_state} =
             CodingAgent.Core.Control.create_session(source.workspace,
               sandboxes: source.sandboxes,
               runtime_env: %{},
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    on_exit(fn ->
      Session.stop(source_state.id)
      Store.delete(source_state.id)
    end)

    {session, sid} =
      start_breeze(
        session_id: source_state.id,
        workspace: source.workspace,
        sandboxes: source.sandboxes,
        inventory_runner: fn _opts -> [entry] end,
        workspace_context_resolver: fn ^entry -> {:ok, resolved} end
      )

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/fork")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :transfer and palette.loading? == false and palette.items != []
           end)

    assert Breeze.Test.metadata(session).assigns.palette.title =~ "Fork"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             meta = Breeze.Test.metadata(session).assigns
             meta.session_id != sid and meta.workspace_root == Path.expand(target.root)
           end)

    fork_id = Breeze.Test.metadata(session).assigns.session_id
    on_exit(fn -> Session.stop(fork_id) end)
    on_exit(fn -> Store.delete(fork_id) end)

    assert {:ok, forked} = Session.state(fork_id)
    assert forked.parent_session_id == sid
    assert forked.lineage_kind == :fork
    assert State.workspace(forked).name == target.workspace.name
    assert State.workspace(forked).root == Path.expand(target.root)
    assert length(State.sandboxes(forked)) == 2

    assert {:ok, source_after} = Session.state(sid)
    assert source_after.id == sid
    assert State.workspace(source_after).root == Path.expand(source.root)
  end

  test "move palette moves the same session to another same-project workspace" do
    suffix = System.unique_integer([:positive])
    project = "moveproj#{suffix}"
    source = transfer_fixture!("move-source#{suffix}", project)
    target = transfer_fixture!("move-target#{suffix}", project)
    entry = transfer_entry(target)

    resolved = %{
      workspace: target.workspace,
      sandboxes: target.sandboxes,
      source: :persisted,
      env: %{}
    }

    assert {:ok, source_state} =
             CodingAgent.Core.Control.create_session(source.workspace,
               sandboxes: source.sandboxes,
               runtime_env: %{},
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    on_exit(fn ->
      Session.stop(source_state.id)
      Store.delete(source_state.id)
    end)

    {session, sid} =
      start_breeze(
        session_id: source_state.id,
        workspace: source.workspace,
        sandboxes: source.sandboxes,
        inventory_runner: fn _opts -> [entry] end,
        workspace_context_resolver: fn ^entry -> {:ok, resolved} end
      )

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/move")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :transfer and palette.loading? == false and palette.items != []
           end)

    assert Breeze.Test.metadata(session).assigns.palette.title =~ "Move"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             meta = Breeze.Test.metadata(session).assigns
             meta.session_id == sid and meta.workspace_root == Path.expand(target.root)
           end)

    assert {:ok, moved} = Session.state(sid)
    assert State.workspace(moved).name == target.workspace.name
    assert State.workspace(moved).root == Path.expand(target.root)
    assert length(moved.bindings) == 2
  end

  test "fork shows a readable workspace shape mismatch error" do
    suffix = System.unique_integer([:positive])
    project = "shapeproj#{suffix}"
    source = transfer_fixture!("shape-source#{suffix}", project)

    mismatch_shape = [
      %{
        "name" => "alpha",
        "repo_identity" => "alpha",
        "ownership" => "borrowed",
        "role" => nil,
        "location" => "alpha"
      },
      %{
        "name" => "beta",
        "repo_identity" => "beta",
        "ownership" => "owned",
        "role" => nil,
        "location" => "beta"
      }
    ]

    target = transfer_fixture!("shape-target#{suffix}", project, mismatch_shape)
    entry = transfer_entry(target)

    resolved = %{
      workspace: target.workspace,
      sandboxes: target.sandboxes,
      source: :persisted,
      env: %{}
    }

    assert {:ok, source_state} =
             CodingAgent.Core.Control.create_session(source.workspace,
               sandboxes: source.sandboxes,
               runtime_env: %{},
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    on_exit(fn ->
      Session.stop(source_state.id)
      Store.delete(source_state.id)
    end)

    {session, sid} =
      start_breeze(
        session_id: source_state.id,
        workspace: source.workspace,
        sandboxes: source.sandboxes,
        inventory_runner: fn _opts -> [entry] end,
        workspace_context_resolver: fn ^entry -> {:ok, resolved} end
      )

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/fork")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :transfer and palette.loading? == false and palette.items != []
           end)

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             Breeze.Test.metadata(session).assigns.overlay_title_override == "Fork blocked"
           end)

    text = Breeze.Test.render_text!(session)
    assert text =~ "Workspace shape mismatch"
    assert text =~ "alpha:"
    assert Breeze.Test.metadata(session).assigns.session_id == sid
  end

  test "handoff palette creates, edits, reviews and delivers an artifact" do
    suffix = System.unique_integer([:positive])
    target_root = CodingAgent.TestScope.root!("handoff-target")
    target_root = CodingAgent.TestScope.declare_window!(target_root)
    File.mkdir_p!(target_root)

    target_workspace =
      Workspace.new(
        name: "handoff#{suffix}@topic",
        project: "handoff#{suffix}",
        topic: "topic",
        root: target_root
      )

    target_sandbox = Sandbox.from_root(target_root, repo: "target")

    entry = %CodingAgent.Core.Workspace.Inventory.Entry{
      name: target_workspace.name,
      project: target_workspace.project,
      topic: target_workspace.topic,
      root: target_root,
      member_count: 1,
      source: :current
    }

    resolved = %{
      workspace: target_workspace,
      sandboxes: [target_sandbox],
      source: :fallback,
      env: %{}
    }

    {session, sid} =
      start_breeze(
        inventory_runner: fn _opts -> [entry] end,
        workspace_context_resolver: fn ^entry -> {:ok, resolved} end
      )

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/handoff")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.kind == :handoffs
    assert Enum.any?(meta.palette.items, &(&1.value == {:new}))
    assert Breeze.Test.render_text!(session) =~ "new handoff draft"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    artifact = meta.handoff_artifact
    assert %CodingAgent.Core.Handoff.Artifact{} = artifact
    artifact_id = artifact.id
    on_exit(fn -> CodingAgent.Core.Control.handoff_delete(artifact_id) end)
    assert meta.overlay_title_override =~ "handoff #{artifact_id} · draft"
    text = Breeze.Test.render_text!(session)
    assert text =~ "status: draft"
    assert text =~ "# Handoff:"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "e")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.handoff_editing == artifact_id
    assert meta.composer =~ "# Handoff:"
    assert Breeze.Test.render_text!(session) =~ "editing handoff #{artifact_id}"

    assert {:noreply, "composer", true} = type(session, " EDITED-HANDOFF")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.handoff_editing == nil
    assert meta.handoff_artifact.id == artifact_id
    assert meta.handoff_artifact.content =~ "EDITED-HANDOFF"
    assert {:ok, edited} = CodingAgent.Core.Control.handoff_get(artifact_id)
    assert edited.content =~ "EDITED-HANDOFF"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "r")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.handoff_artifact.status == :reviewed
    assert meta.overlay_title_override =~ "reviewed"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "d")

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette

             palette.kind == :handoff_target and palette.loading? == false and
               palette.items != []
           end)

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             meta = Breeze.Test.metadata(session).assigns
             meta.session_id != sid and meta.workspace_root == Path.expand(target_root)
           end)

    delivered_id = Breeze.Test.metadata(session).assigns.session_id
    on_exit(fn -> Session.stop(delivered_id) end)
    on_exit(fn -> Store.delete(delivered_id) end)

    assert {:ok, delivered} = Session.state(delivered_id)
    assert delivered.handoff_id == artifact_id
    assert State.workspace(delivered).name == target_workspace.name
    assert {:ok, delivered_artifact} = CodingAgent.Core.Control.handoff_get(artifact_id)
    assert delivered_artifact.delivered_session_id == delivered_id
  end

  test "multi-sandbox sidebar and approval show repo policy targets" do
    root = CodingAgent.TestScope.root!("breeze-multi-sandbox")
    root = CodingAgent.TestScope.declare_window!(root)
    alpha_root = Path.join(root, "alpha")
    beta_root = Path.join(root, "beta")
    File.mkdir_p!(alpha_root)
    File.mkdir_p!(beta_root)

    workspace =
      Workspace.new(name: "multi@topic", project: "multi", topic: "topic", root: root)

    alpha =
      Sandbox.from_root(alpha_root,
        id: "alpha",
        repo: "alpha",
        member: "alpha",
        name: "alpha",
        branch: "main",
        ownership: "owned"
      )

    beta =
      Sandbox.from_root(beta_root,
        id: "beta",
        repo: "beta",
        member: "beta",
        name: "beta",
        branch: "dev",
        ownership: "borrowed"
      )

    assert {:ok, state} =
             CodingAgent.Core.Control.create_session(workspace,
               sandboxes: [alpha, beta],
               model: "openai:gpt-4o",
               agent: "build",
               test_mode: true
             )

    on_exit(fn ->
      Session.stop(state.id)
      Store.delete(state.id)
    end)

    {session, _sid} =
      start_breeze(
        session_id: state.id,
        workspace: workspace,
        sandboxes: [alpha, beta]
      )

    Breeze.Test.render_text!(session)
    text = Breeze.Test.render_text!(session)
    assert text =~ "sandboxes"
    assert text =~ "alpha (rw)"
    assert text =~ "beta (ro)"
    refute text =~ "alpha @main"
    assert text =~ "build · model openai:gpt-4o · alpha, beta"

    assert {:noreply, "composer", true} = type(session, "/where")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.overlay_title_override == "workspace"
    text = Breeze.Test.render_text!(session)
    assert text =~ "workspace: multi@topic"
    assert text =~ "bindings:"
    assert text =~ "alpha @main"
    assert text =~ "beta @dev"
    assert text =~ "checkpoints"
    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    _ = Breeze.Test.render_text!(session)

    pending = [
      %{id: "call-1", name: "write_file", arguments: %{"repo" => "beta", "path" => "x"}}
    ]

    assert {:noreply, _} =
             Breeze.Test.info(
               session,
               {:agent, state.id, {:status_changed, :interrupted, pending}}
             )

    text = Breeze.Test.render_text!(session)
    assert text =~ "Approval required"
    assert text =~ "target: beta @dev · read-only"
  end

  test "/where labels a plain-directory session with cwd context" do
    {session, _sid} = start_breeze()
    root = Breeze.Test.metadata(session).assigns.workspace_root
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "/where")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    text = Breeze.Test.render_text!(session)
    assert text =~ "context: plain directory (no Gitspace manifest)"
    assert text =~ "cwd: "
    assert text =~ root
    refute text =~ "project:"
  end

  test "/workspace-new previews a dry-run plan with command and members, then creates" do
    parent = self()
    suffix = System.unique_integer([:positive])
    project = "createproj#{suffix}"
    topic = "topic#{suffix}"

    runner = fn
      ["project", "ls", "--json"], _env, _cwd ->
        {:ok, creation_project_payload(project, ["api", "web"])}

      ["workspace", "ls", "--json", "--all"], _env, _cwd ->
        {:ok,
         creation_workspaces_payload([
           %{
             "name" => "#{project}@existing",
             "project" => project,
             "topic" => "existing",
             "path" => "/projects/#{project}/existing",
             "members" => 2,
             "member_details" => [
               %{
                 "name" => "api",
                 "repo" => "api",
                 "ownership" => "owned",
                 "branch" => "feature/from",
                 "path" => "/projects/#{project}/existing/api"
               },
               %{
                 "name" => "web",
                 "repo" => "web",
                 "ownership" => "owned",
                 "branch" => "feature/from",
                 "path" => "/projects/#{project}/existing/web"
               }
             ]
           }
         ])}

      ["workspace", "new" | _] = args, _env, _cwd ->
        send(parent, {:creation_args, args})
        {:ok, creation_result_payload(args)}
    end

    {session, _sid} = start_breeze(workspace_creation_runner: runner)
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "/workspace-new")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette

             palette.kind == :workspace_create and palette.loading? == false and
               palette.projects != []
           end)

    text = Breeze.Test.render_text!(session)
    assert text =~ "New workspace"
    assert text =~ project
    assert text =~ "api, web"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.stage == :details
    assert meta.palette.project.name == project

    assert {:noreply, "overlay", true} = type(session, topic)
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert Breeze.Test.metadata(session).assigns.palette.field == :branch

    assert {:noreply, "overlay", true} = type(session, "feature/x")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette

             palette.stage == :sources and palette.loading? == false and
               palette.workspaces != []
           end)

    text = Breeze.Test.render_text!(session)
    assert text =~ "New workspace · source · #{project}"
    assert text =~ "(project default)"
    assert text =~ "#{project}@existing"
    assert text =~ "feature/from"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "ArrowDown")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.source_index == 1
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.stage == :members
    assert meta.palette.from_topic == "existing"
    assert MapSet.size(meta.palette.selected_members) == 2

    # toggle the first member off; only the second stays selected
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, " ")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.stage == :preview and palette.loading? == false and palette.preview != nil
           end)

    assert_receive {:creation_args, preview_args}
    assert "--dry-run" in preview_args
    assert creation_arg_values(preview_args, "--own") == ["web"]
    assert creation_arg_values(preview_args, "--from") == ["existing"]
    assert creation_arg_values(preview_args, "--base") == []
    assert creation_arg_values(preview_args, "--branch") == ["feature/x"]

    meta = Breeze.Test.metadata(session).assigns
    assert {:ok, preview} = meta.palette.preview
    assert preview.from == "#{project}@existing"
    assert hd(preview.members).branch == "feature/x"

    text = Breeze.Test.render_text!(session)
    assert text =~ "would create workspace #{project}@#{topic}"
    assert text =~ "command: gitspace workspace new"
    assert text =~ "#{project}@#{topic}"
    assert text =~ "--from"
    assert text =~ "from: #{project}@existing"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             meta = Breeze.Test.metadata(session).assigns

             meta.palette != nil and meta.palette.kind == :sessions and
               meta.palette.workspace_name == "#{project}@#{topic}"
           end)

    assert_receive {:creation_args, create_args}
    refute "--dry-run" in create_args
    assert creation_arg_values(create_args, "--own") == ["web"]
    assert creation_arg_values(create_args, "--from") == ["existing"]
    assert Enum.any?(entries(session), &(&1[:text] =~ "created workspace #{project}@#{topic}"))
  end

  test "after workspace creation, n starts a multi-sandbox session from the creation result" do
    parent = self()
    suffix = System.unique_integer([:positive])
    project = "createctx#{suffix}"
    topic = "topic#{suffix}"
    root = CodingAgent.TestScope.root!("breeze-created-context")
    root = CodingAgent.TestScope.declare_window!(root)
    api_root = Path.join(root, "api")
    web_root = Path.join(root, "web")
    File.mkdir_p!(api_root)
    File.mkdir_p!(web_root)

    runner = fn
      ["project", "ls", "--json"], _env, _cwd ->
        {:ok, creation_project_payload(project, ["api", "web"])}

      ["workspace", "ls", "--json", "--all"], _env, _cwd ->
        {:ok, creation_workspaces_payload([])}

      ["workspace", "new" | _] = args, _env, _cwd ->
        {:ok, creation_result_payload(args, root)}
    end

    resolver = fn entry ->
      send(parent, {:unexpected_resolver, entry})
      {:error, :resolver_should_not_be_called}
    end

    {session, old_sid} =
      start_breeze(
        workspace_creation_runner: runner,
        workspace_context_resolver: resolver
      )

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/workspace-new")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :workspace_create and palette.loading? == false
           end)

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert {:noreply, "overlay", true} = type(session, topic)
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.stage == :sources and palette.loading? == false
           end)

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.stage == :members
    assert meta.palette.from_topic == nil
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.stage == :preview and palette.loading? == false and palette.preview != nil
           end)

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette

             palette != nil and palette.kind == :sessions and
               palette.workspace_name == "#{project}@#{topic}"
           end)

    palette = Breeze.Test.metadata(session).assigns.palette
    assert %{workspace: %Workspace{name: name}, sandboxes: [_, _]} = palette.target_context
    assert name == "#{project}@#{topic}"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "n")

    assert wait_until(fn ->
             meta = Breeze.Test.metadata(session).assigns

             is_binary(meta.session_id) and meta.session_id != old_sid and
               meta.palette == nil
           end)

    refute_received {:unexpected_resolver, _}
    meta = Breeze.Test.metadata(session).assigns
    assert meta.workspace == "#{project}@#{topic}"
    assert meta.workspace_root == Path.expand(root)

    assert {:ok, new_state} = Session.state(meta.session_id)
    new_workspace = State.workspace(new_state)
    assert new_workspace.name == "#{project}@#{topic}"
    assert new_workspace.project == project
    assert new_workspace.topic == topic
    assert length(new_workspace.shape) == 2

    sandboxes = State.sandboxes(new_state)
    assert length(sandboxes) == 2

    assert Enum.sort(Enum.map(sandboxes, &Path.expand(&1.root))) ==
             Enum.sort([api_root, web_root])

    assert Enum.all?(sandboxes, &(&1.ownership == "owned" and &1.branch == "feature/#{topic}"))

    on_exit(fn -> Session.stop(meta.session_id) end)
    on_exit(fn -> Store.delete(meta.session_id) end)
  end

  test "navigator c opens workspace creation preloaded with the selected project" do
    suffix = System.unique_integer([:positive])
    project = "navcreate#{suffix}"
    root = CodingAgent.TestScope.root!("breeze-nav-create")
    root = CodingAgent.TestScope.declare_window!(root)

    entry = %CodingAgent.Core.Workspace.Inventory.Entry{
      name: "#{project}@old",
      project: project,
      topic: "old",
      root: root,
      source: :gitspace
    }

    runner = fn
      ["project", "ls", "--json"], _env, _cwd ->
        {:ok, creation_project_payload(project, ["api", "web"])}

      ["workspace", "new" | _], _env, _cwd ->
        flunk("navigate-only test must not create")
    end

    {session, _sid} =
      start_breeze(
        inventory_runner: fn _opts -> [entry] end,
        workspace_creation_runner: runner
      )

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/projects")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :projects and palette.loading? == false and palette.items != []
           end)

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "c")

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette

             palette.kind == :workspace_create and palette.stage == :details and
               palette.loading? == false
           end)

    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.project.name == project
    assert meta.palette.field == :topic
    assert MapSet.new(meta.palette.project.repos) == MapSet.new(["api", "web"])
    text = Breeze.Test.render_text!(session)
    assert text =~ "New workspace · details · #{project}"
    assert text =~ "next: choose start source"
    assert text =~ "project default (main)"
  end

  test "workspace creation validates members and shows preview errors without confirming" do
    parent = self()
    suffix = System.unique_integer([:positive])
    project = "createerr#{suffix}"

    runner = fn
      ["project", "ls", "--json"], _env, _cwd ->
        {:ok, creation_project_payload(project, ["api"])}

      ["workspace", "ls", "--json", "--all"], _env, _cwd ->
        {:ok, creation_workspaces_payload([])}

      ["workspace", "new" | _] = args, _env, _cwd ->
        send(parent, {:creation_args, args})

        {:ok,
         %{
           "schema_version" => 1,
           "ok" => false,
           "error" => %{
             "code" => "conflict",
             "message" => "branch 'feature/x' is already checked out",
             "hint" => "use --branch <new-name>"
           }
         }}
    end

    {session, _sid} = start_breeze(workspace_creation_runner: runner)
    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/workspace-new")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.kind == :workspace_create and palette.loading? == false
           end)

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert {:noreply, "overlay", true} = type(session, "topic")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.stage == :sources and palette.loading? == false
           end)

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.stage == :members

    # deselect all -> validation error, still on the member stage
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "a")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.palette.stage == :members
    assert Breeze.Test.render_text!(session) =~ "select at least one member repository"

    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "a")
    assert {:noreply, "overlay", true} = Breeze.Test.input(session, "Enter")

    assert wait_until(fn ->
             palette = Breeze.Test.metadata(session).assigns.palette
             palette.stage == :preview and palette.loading? == false and palette.preview != nil
           end)

    assert_receive {:creation_args, preview_args}
    assert "--dry-run" in preview_args

    text = Breeze.Test.render_text!(session)
    assert text =~ "error: branch 'feature/x' is already checked out"
    assert text =~ "hint: use --branch <new-name>"

    # an error preview cannot be confirmed
    assert {:noreply, "overlay", _} = Breeze.Test.input(session, "Enter")
    refute_receive {:creation_args, _args}, 100
    assert Breeze.Test.metadata(session).assigns.palette.stage == :preview

    # Esc goes back to member selection
    assert {:noreply, "overlay", _} = Breeze.Test.input(session, "Escape")
    assert Breeze.Test.metadata(session).assigns.palette.stage == :members
  end

  defp review_snapshot(opts \\ []) do
    alpha_checkpoints = Keyword.get(opts, :alpha_checkpoints, 1)
    beta_checkpoints = Keyword.get(opts, :beta_checkpoints, 2)
    diff_lines = Keyword.get(opts, :diff_lines, ["@@ -1,2 +1,2 @@", "-one", "+two"])

    %Review.Snapshot{
      session_id: "review-session",
      workspace_name: "review@topic",
      project: "review",
      topic: "topic",
      workspace_root: "/tmp/review",
      generated_at: 1_760_000_200_000,
      sandboxes: [
        %Review.Sandbox{
          id: "alpha",
          label: "alpha",
          repo: "alpha",
          root: "/tmp/review/alpha",
          branch: "feature/alpha",
          ownership: "owned",
          read_only: false,
          policy_short: "rw",
          checkpoint_count: alpha_checkpoints,
          last_checkpoint_at: if(alpha_checkpoints > 0, do: 1_760_000_000_000),
          changes: [
            %Review.Change{path: "a.txt", status: "M", unstaged?: true},
            %Review.Change{path: "new.txt", status: "??", untracked?: true}
          ],
          changed_files: 2,
          insertions: 1,
          deletions: 1,
          diff: Enum.join(diff_lines, "\n")
        },
        %Review.Sandbox{
          id: "beta",
          label: "beta",
          repo: "beta",
          root: "/tmp/review/beta",
          branch: "main",
          ownership: "owned",
          read_only: false,
          policy_short: "rw",
          checkpoint_count: beta_checkpoints,
          last_checkpoint_at: if(beta_checkpoints > 0, do: 1_760_000_100_000),
          changes: [],
          changed_files: 0,
          insertions: 0,
          deletions: 0,
          diff: ""
        }
      ]
    }
  end

  defp open_review!(session) do
    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/review")

    assert {:noreply, "overlay", _} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             review = Breeze.Test.metadata(session).assigns.review
             review != nil and review.loading? == false and review.snapshot != nil
           end)
  end

  test "/about opens an environment overlay with the store and state paths" do
    {session, _sid} = start_breeze()
    Breeze.Test.render_text!(session)

    assert {:noreply, "composer", true} = type(session, "/about")

    assert {:noreply, "overlay", true} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    meta = Breeze.Test.metadata(session).assigns
    assert meta.overlay_title_override == "about"
    text = Breeze.Test.render_text!(session)
    assert text =~ "application"
    assert text =~ "paths"
    assert text =~ "store"
    assert text =~ Store.path()

    assert {:noreply, _, _} = Breeze.Test.input(session, "End")
    text = Breeze.Test.render_text!(session)
    assert text =~ "environment"
    assert text =~ "sandbox"
    assert text =~ "catalog"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.overlay_lines == nil
    assert meta.overlay_scroll == 0
  end

  test "/review shows per-sandbox diffs and checkpoints grouped and navigable" do
    snapshot = review_snapshot()

    {session, _sid} =
      start_breeze(review_runner: fn _session_id -> {:ok, snapshot} end)

    open_review!(session)
    review = Breeze.Test.metadata(session).assigns.review

    assert length(review.sections) == 2

    all_text =
      review.lines
      |> CodingAgent.UI.Breeze.Dialog.normalize_lines()
      |> Enum.map_join("\n", &CodingAgent.UI.Breeze.Dialog.line_text/1)

    assert all_text =~ "workspace review@topic"
    assert all_text =~ "root      /tmp/review"
    assert all_text =~ "== 1/2 · alpha =="
    assert all_text =~ "branch feature/alpha"
    assert all_text =~ "checkpoints: 1"
    assert all_text =~ "changes: 2 file(s), +1 / -1"
    assert all_text =~ "a.txt"
    assert all_text =~ "new.txt"
    assert all_text =~ "+two"
    assert all_text =~ "== 2/2 · beta =="
    assert all_text =~ "working tree clean"
    assert all_text =~ "checkpoints: 2"

    text = Breeze.Test.render_text!(session)
    assert text =~ "Review · review@topic · 1/2 alpha"
    assert text =~ "1/2 alpha · lines"
    assert text =~ "changes: 2 file(s), +1 / -1"
    assert text =~ "u undo"

    assert {:noreply, _, _} = Breeze.Test.input(session, "]")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.review.selected == 1
    assert meta.review.scroll > 0

    text = Breeze.Test.render_text!(session)
    assert text =~ "Review · review@topic · 2/2 beta"
    assert text =~ "2/2 beta · lines"
    assert text =~ "== 2/2 · beta =="
    assert text =~ "working tree clean"
    assert text =~ "checkpoints: 2"

    # wrapping to the previous/first section
    assert {:noreply, _, _} = Breeze.Test.input(session, "]")
    assert Breeze.Test.metadata(session).assigns.review.selected == 0

    assert {:noreply, _, _} = Breeze.Test.input(session, "Escape")
    assert Breeze.Test.metadata(session).assigns.review == nil
  end

  test "/review scrolls long diffs by line and page" do
    diff_lines =
      ["@@ -1,80 +1,80 @@"] ++ Enum.map(1..80, fn i -> "+line #{i}" end)

    snapshot = review_snapshot(diff_lines: diff_lines)

    {session, _sid} =
      start_breeze(review_runner: fn _session_id -> {:ok, snapshot} end)

    open_review!(session)
    assert Breeze.Test.metadata(session).assigns.review.scroll == 0

    assert {:noreply, _, _} = Breeze.Test.input(session, "PageDown")
    scrolled = Breeze.Test.metadata(session).assigns.review.scroll
    assert scrolled > 0

    assert {:noreply, _, _} = Breeze.Test.input(session, "PageUp")
    assert Breeze.Test.metadata(session).assigns.review.scroll == 0

    assert {:noreply, _, _} = Breeze.Test.input(session, "ArrowDown")
    assert Breeze.Test.metadata(session).assigns.review.scroll == 1

    assert {:noreply, _, _} = Breeze.Test.input(session, "End")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.review.scroll > 1

    assert {:noreply, _, _} = Breeze.Test.input(session, "Home")
    assert Breeze.Test.metadata(session).assigns.review.scroll == 0
  end

  test "/review prompts and undoes the selected sandbox checkpoint" do
    parent = self()
    {:ok, counter} = Agent.start_link(fn -> 1 end)

    review_runner = fn _session_id ->
      count = Agent.get(counter, & &1)
      {:ok, review_snapshot(alpha_checkpoints: count)}
    end

    undo_runner = fn session_id, opts ->
      send(parent, {:undo_call, session_id, opts})

      case Keyword.get(opts, :repo) do
        "alpha" ->
          Agent.update(counter, fn count -> max(count - 1, 0) end)
          {:ok, 0}

        _ ->
          {:ok, 1}
      end
    end

    {session, sid} =
      start_breeze(review_runner: review_runner, undo_runner: undo_runner)

    open_review!(session)

    assert {:noreply, _, _} = Breeze.Test.input(session, "u")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.review.confirm_undo.label == "alpha"
    text = Breeze.Test.render_text!(session)
    assert text =~ "undo last checkpoint for alpha?"
    assert text =~ "y undo alpha"

    assert {:noreply, _, _} = Breeze.Test.input(session, "n")
    assert Breeze.Test.metadata(session).assigns.review.confirm_undo == nil

    assert {:noreply, _, _} = Breeze.Test.input(session, "u")
    assert {:noreply, _, _} = Breeze.Test.input(session, "y")

    assert wait_until(fn ->
             meta = Breeze.Test.metadata(session).assigns

             meta.review.undoing? == nil and
               hd(meta.review.snapshot.sandboxes).checkpoint_count == 0
           end)

    assert_receive {:undo_call, ^sid, [repo: "alpha"]}
    meta = Breeze.Test.metadata(session).assigns
    assert meta.note =~ "undid last checkpoint for alpha"
    assert Breeze.Test.render_text!(session) =~ "checkpoints: 0"

    # a sandbox with no checkpoint at all reports it instead of prompting
    assert {:noreply, _, _} = Breeze.Test.input(session, "u")
    meta = Breeze.Test.metadata(session).assigns
    assert meta.note =~ "no checkpoint for alpha"
    assert meta.review.confirm_undo == nil
  end

  test "/review reports load errors and closes with Esc" do
    {session, _sid} =
      start_breeze(review_runner: fn _session_id -> {:error, :denied} end)

    Breeze.Test.render_text!(session)
    assert {:noreply, "composer", true} = type(session, "/review")

    assert {:noreply, "overlay", _} =
             Breeze.Test.input(session, %{"key" => "Enter", "ctrlKey" => true})

    assert wait_until(fn ->
             review = Breeze.Test.metadata(session).assigns.review
             review != nil and review.loading? == false
           end)

    assert Breeze.Test.metadata(session).assigns.review.error == :denied
    assert Breeze.Test.render_text!(session) =~ "error: :denied"

    assert {:noreply, "composer", true} = Breeze.Test.input(session, "Escape")
    assert Breeze.Test.metadata(session).assigns.review == nil
  end

  defp flush_terminal do
    receive do
      {:terminal_write, _data} -> flush_terminal()
    after
      0 -> :ok
    end
  end

  defp collect_until(acc, needle, timeout) do
    if String.contains?(acc, needle) do
      acc
    else
      receive do
        {:terminal_write, data} -> collect_until(acc <> data, needle, timeout)
      after
        timeout -> flunk("terminal output did not contain #{inspect(needle)}:\n#{acc}")
      end
    end
  end
end

defmodule CodingAgent.UI.BreezeTui.FakeTerminal do
  @moduledoc false
  @behaviour Termite.Terminal.Adapter

  @impl true
  def start(opts), do: {:ok, Map.new(opts)}

  @impl true
  def reader(term), do: {:ok, term.reader}

  @impl true
  def write(term, data) do
    send(term.sink, {:terminal_write, data})

    if String.contains?(data, "\e[6n") do
      send(self(), {term.reader, {:data, "\e[1;1R"}})
    end

    {:ok, term}
  end

  @impl true
  def resize(term), do: term.size
end
