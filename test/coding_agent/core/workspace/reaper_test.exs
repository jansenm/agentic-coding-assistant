# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.ReaperTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias CodingAgent.Core.{Handoff, Workspace}
  alias CodingAgent.Core.Handoff.Artifact
  alias CodingAgent.Core.Session.{State, Store}
  alias CodingAgent.Core.Workspace.Reaper
  alias ReqLLM.Context

  @tmp_root System.tmp_dir!()
            |> Path.join("workspace-reaper-#{System.unique_integer([:positive])}")
  @store_path Path.join(@tmp_root, "store.db")
  @prev_store Application.compile_env(:coding_agent, :store_path)

  setup do
    Application.put_env(:coding_agent, :store_path, @store_path)
    File.rm_rf!(@tmp_root)
    File.mkdir_p!(@tmp_root)

    on_exit(fn ->
      Application.put_env(:coding_agent, :store_path, @prev_store)
      File.rm_rf!(@tmp_root)
    end)

    :ok
  end

  defp state(id, root) do
    State.new(
      id: id,
      context: Context.new(),
      model: "ollama:test-model",
      status: :idle,
      scope_root: root
    )
  end

  defp dir!(name) do
    path = Path.join(@tmp_root, name)
    File.mkdir_p!(path)
    path
  end

  test "removes stale sessions and handoff artifacts after rm -rf" do
    keep_dir = dir!("keep")
    gone_dir = dir!("gone")
    target_dir = dir!("target")
    ghost_dir = dir!("ghost")

    keep_id = "reaper-keep-#{System.unique_integer([:positive])}"
    stale_id = "reaper-stale-#{System.unique_integer([:positive])}"
    keep_state = state(keep_id, keep_dir)
    stale_state = state(stale_id, gone_dir)
    :ok = Store.save(keep_state)
    :ok = Store.save(stale_state)

    # Keep: source and target workspace roots both exist.
    {:ok, keep_artifact} =
      Handoff.draft_from_state(keep_state,
        title: "Keep me",
        content: "# Handoff\n\n## Goal / Task\nKEEP\n"
      )

    keep_artifact = %{keep_artifact | target_workspace_root: target_dir}
    :ok = Store.delete_handoff(keep_artifact.id)
    :ok = Store.insert_handoff(keep_artifact)

    # Stale target root: deletion of the target workspace removes the artifact.
    {:ok, stale_target} =
      Handoff.draft_from_state(keep_state,
        title: "Stale target",
        content: "# Handoff\n\n## Goal / Task\nSTALE-TARGET\n"
      )

    stale_target = %{stale_target | target_workspace_root: gone_dir}
    :ok = Store.delete_handoff(stale_target.id)
    :ok = Store.insert_handoff(stale_target)

    # Orphaned legacy-style artifact: no session rows, missing source root.
    ghost_state = state("ghost-#{System.unique_integer([:positive])}", ghost_dir)

    {:ok, ghost_artifact} =
      Handoff.draft_from_state(ghost_state,
        title: "Ghost",
        content: "# Handoff\n\n## Goal / Task\nGHOST\n"
      )

    # Simulate rm -rf: no lifecycle callback, the directories are simply gone.
    File.rm_rf!(gone_dir)
    File.rm_rf!(ghost_dir)

    result = Reaper.run(grace_ms: 0)

    assert result.sessions == 1
    assert result.handoffs == 2
    assert result.pending == 0
    assert {:error, :enoent} = Store.load(stale_id)
    assert {:ok, _} = Store.load(keep_id)
    assert {:ok, _} = Handoff.get(keep_artifact.id)
    assert {:error, :enoent} = Handoff.get(stale_target.id)
    assert {:error, :enoent} = Handoff.get(ghost_artifact.id)
  end

  test "skips live sessions and their handoff artifacts" do
    live_id = "reaper-live-#{System.unique_integer([:positive])}"
    stale_id = "reaper-stale2-#{System.unique_integer([:positive])}"
    live_state = state(live_id, "/missing/live")
    stale_state = state(stale_id, "/missing/stale")
    :ok = Store.save(live_state)
    :ok = Store.save(stale_state)

    {:ok, live_artifact} =
      Handoff.draft_from_state(live_state,
        title: "Live",
        content: "# Handoff\n\n## Goal / Task\nLIVE\n"
      )

    result =
      Reaper.run(
        exists?: fn _ -> false end,
        live?: fn id -> id == live_id end,
        grace_ms: 0
      )

    assert result.sessions == 1
    assert result.handoffs == 0
    assert {:ok, _} = Store.load(live_id)
    assert {:error, :enoent} = Store.load(stale_id)
    assert {:ok, _} = Handoff.get(live_artifact.id)
  end

  test "the supervised server runs the scan on schedule and survives runner errors" do
    test_pid = self()

    runner = fn ->
      send(test_pid, :scan_ran)
      %{sessions: 0, handoffs: 0}
    end

    pid =
      start_supervised!(%{
        id: :reaper_test_server,
        start:
          {Reaper.Server, :start_link,
           [
             [
               name: nil,
               initial_delay_ms: 0,
               interval_ms: :never,
               runner: runner
             ]
           ]}
      })

    assert_receive :scan_ran, 1_000
    send(pid, :scan)
    assert_receive :scan_ran, 1_000

    # A crashing runner is contained and logged, never takes the server down.
    {:ok, crashing} =
      Reaper.Server.start_link(
        name: nil,
        initial_delay_ms: :never,
        interval_ms: :never,
        runner: fn -> raise "boom" end
      )

    try do
      log =
        capture_log(fn ->
          send(crashing, :scan)
          _ = :sys.get_state(crashing)
        end)

      assert log =~ "workspace reaper scan failed: boom"
      assert Process.alive?(crashing)
    after
      GenServer.stop(crashing)
    end

    assert Process.alive?(pid)
  end

  test "server logs pending roots as session workspace roots" do
    test_pid = self()
    previous_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    log =
      capture_log(fn ->
        {:ok, pid} =
          Reaper.Server.start_link(
            name: nil,
            initial_delay_ms: 0,
            interval_ms: :never,
            runner: fn ->
              send(test_pid, :scan_ran)
              %{sessions: 0, handoffs: 0, pending: 3}
            end
          )

        assert_receive :scan_ran, 1_000
        _ = :sys.get_state(pid)
        GenServer.stop(pid)
      end)

    assert log =~ "workspace reaper: 3 missing session workspace root(s) in grace period"
    refute log =~ "missing workspace root"
  end

  test "server logs orphan handoff artifacts separately from session roots" do
    test_pid = self()
    previous_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    log =
      capture_log(fn ->
        {:ok, pid} =
          Reaper.Server.start_link(
            name: nil,
            initial_delay_ms: 0,
            interval_ms: :never,
            runner: fn ->
              send(test_pid, :scan_ran)
              %{sessions: 0, handoffs: 0, pending: 2, pending_roots: 0, pending_handoffs: 2}
            end
          )

        assert_receive :scan_ran, 1_000
        _ = :sys.get_state(pid)
        GenServer.stop(pid)
      end)

    assert log =~ "workspace reaper: 2 orphan handoff artifact(s) in grace period"
    refute log =~ "missing session workspace root"
  end

  test "waits for the grace period and clears tracking when the workspace reappears" do
    dir = dir!("grace")
    id = "reaper-grace-#{System.unique_integer([:positive])}"
    st = state(id, dir)
    :ok = Store.save(st)

    {:ok, artifact} =
      Handoff.draft_from_state(st,
        title: "Grace",
        content: "# Handoff\n\n## Goal / Task\nGRACE\n"
      )

    File.rm_rf!(dir)

    t0 = ~U[2026-01-01 00:00:00Z]
    week = 7 * 24 * 60 * 60 * 1000

    first = Reaper.run(now: t0, grace_ms: week)
    assert first == %{sessions: 0, handoffs: 0, pending: 1, pending_roots: 1, pending_handoffs: 0}
    assert {:ok, _} = Store.load(id)
    assert {:ok, _} = Handoff.get(artifact.id)

    assert {:ok, [%{root: root, first_seen: first_seen}]} =
             Store.list_missing_workspaces()

    assert root == Path.expand(dir)
    assert DateTime.compare(first_seen, t0) == :eq

    six_days = DateTime.add(t0, 6 * 24 * 60 * 60, :second)

    assert Reaper.run(now: six_days, grace_ms: week) ==
             %{sessions: 0, handoffs: 0, pending: 1, pending_roots: 1, pending_handoffs: 0}

    # Reappears in time: tracking clears, nothing is deleted.
    File.mkdir_p!(dir)

    assert Reaper.run(now: six_days, grace_ms: week) ==
             %{sessions: 0, handoffs: 0, pending: 0, pending_roots: 0, pending_handoffs: 0}

    assert {:ok, []} = Store.list_missing_workspaces()
    assert {:ok, _} = Store.load(id)
    assert {:ok, _} = Handoff.get(artifact.id)

    # Missing again starts a fresh grace window; deletion only after it.
    File.rm_rf!(dir)
    t2 = DateTime.add(six_days, 1, :hour)

    assert Reaper.run(now: t2, grace_ms: week) ==
             %{sessions: 0, handoffs: 0, pending: 1, pending_roots: 1, pending_handoffs: 0}

    t3 = DateTime.add(t2, 7 * 24 * 60 * 60, :second)

    assert Reaper.run(now: t3, grace_ms: week) ==
             %{sessions: 1, handoffs: 0, pending: 0, pending_roots: 0, pending_handoffs: 0}

    assert {:error, :enoent} = Store.load(id)
    assert {:error, :enoent} = Handoff.get(artifact.id)
    assert {:ok, []} = Store.list_missing_workspaces()
  end

  test "legacy rootless orphan artifacts wait for the grace period before deletion" do
    now = ~U[2026-01-01 00:00:00Z]

    artifact = %Artifact{
      id: "legacy-orphan-#{System.unique_integer([:positive])}",
      source_session_id: "gone-session-#{System.unique_integer([:positive])}",
      source_workspace: "deleted-workspace",
      source_workspace_root: nil,
      source_project: nil,
      target_project: nil,
      target_workspace_root: nil,
      title: "Legacy orphan",
      content: "# Handoff\n\n## Goal / Task\nLEGACY-ORPHAN\n",
      status: :reviewed,
      created_at: now,
      updated_at: now,
      reviewed_at: now,
      delivered_session_id: nil
    }

    :ok = Store.insert_handoff(artifact)

    week = 7 * 24 * 60 * 60 * 1000
    t0 = ~U[2026-01-02 00:00:00Z]

    first = Reaper.run(now: t0, grace_ms: week)
    assert first == %{sessions: 0, handoffs: 0, pending: 1, pending_roots: 0, pending_handoffs: 1}
    assert {:ok, _} = Handoff.get(artifact.id)

    assert {:ok, [%{id: id, first_seen: seen}]} = Store.list_missing_handoffs()
    assert id == artifact.id
    assert DateTime.compare(seen, t0) == :eq

    six_days = DateTime.add(t0, 6 * 24 * 60 * 60, :second)

    assert Reaper.run(now: six_days, grace_ms: week) ==
             %{sessions: 0, handoffs: 0, pending: 1, pending_roots: 0, pending_handoffs: 1}

    assert {:ok, _} = Handoff.get(artifact.id)

    after_grace = DateTime.add(t0, 7 * 24 * 60 * 60, :second)

    assert Reaper.run(now: after_grace, grace_ms: week) ==
             %{sessions: 0, handoffs: 1, pending: 0, pending_roots: 0, pending_handoffs: 0}

    assert {:error, :enoent} = Handoff.get(artifact.id)
    assert {:ok, []} = Store.list_missing_handoffs()
  end

  test "a liveness lookup failure aborts the destructive pass" do
    dir = dir!("liveness-error")
    id = "reaper-liveness-#{System.unique_integer([:positive])}"
    st = state(id, dir)
    :ok = Store.save(st)

    {:ok, artifact} =
      Handoff.draft_from_state(st,
        title: "Liveness",
        content: "# Handoff\n\n## Goal / Task\nLIVENESS\n"
      )

    File.rm_rf!(dir)

    t0 = ~U[2026-01-01 00:00:00Z]

    log =
      capture_log(fn ->
        assert Reaper.run(
                 now: t0,
                 grace_ms: 0,
                 live?: fn _ -> raise "registry unavailable" end
               ) ==
                 %{sessions: 0, handoffs: 0, pending: 0, pending_roots: 0, pending_handoffs: 0}
      end)

    assert log =~
             "workspace reaper: session liveness lookup unavailable; skipping destructive pass"

    assert {:ok, _} = Store.load(id)
    assert {:ok, _} = Handoff.get(artifact.id)
    assert {:ok, [_]} = Store.list_missing_workspaces()

    assert Reaper.run(now: t0, grace_ms: 0, live?: fn _ -> false end) ==
             %{sessions: 1, handoffs: 0, pending: 0, pending_roots: 0, pending_handoffs: 0}

    assert {:error, :enoent} = Store.load(id)
  end

  test "reaper recovers an expired delivering handoff reservation" do
    dir = dir!("recover-delivery")
    id = "reaper-recover-#{System.unique_integer([:positive])}"
    st = state(id, dir)
    :ok = Store.save(st)

    {:ok, draft} =
      Handoff.draft_from_state(st,
        title: "Recover delivery",
        content: "# Handoff\n\n## Goal / Task\nRECOVER\n"
      )

    {:ok, reviewed} = Handoff.review(draft.id)

    old = ~U[2020-01-01 00:00:00Z]
    assert {:ok, reserved} = Store.reserve_handoff(reviewed.id, old, 60_000)
    assert reserved.status == :delivering
    assert {:ok, %{status: :delivering}} = Handoff.get(reviewed.id)

    now = ~U[2026-01-02 00:00:00Z]

    assert Reaper.run(now: now, grace_ms: 7 * 24 * 60 * 60 * 1000) ==
             %{sessions: 0, handoffs: 0, pending: 0, pending_roots: 0, pending_handoffs: 0}

    assert {:ok, %{status: :reviewed}} = Handoff.get(reviewed.id)
  end

  test "explicit workspace deletion and the reaper agree on the same roots" do
    dir = dir!("explicit")
    id = "reaper-explicit-#{System.unique_integer([:positive])}"
    st = state(id, dir)
    :ok = Store.save(st)

    {:ok, artifact} =
      Handoff.draft_from_state(st,
        title: "Explicit",
        content: "# Handoff\n\n## Goal / Task\nEXPLICIT\n"
      )

    assert :ok = Handoff.delete_for_workspace(Workspace.from_root(dir))
    assert {:error, :enoent} = Handoff.get(artifact.id)
    assert {:ok, _} = Store.load(id)
  end
end
