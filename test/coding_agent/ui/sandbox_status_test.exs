# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.SandboxStatusTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.Sandbox.Network.Trust
  alias CodingAgent.Core.Workspace.Sandbox
  alias CodingAgent.UI.Breeze.Dialog
  alias CodingAgent.UI.SandboxStatus

  @tmp_root System.tmp_dir!() |> Path.join("sandbox-status-#{System.unique_integer([:positive])}")

  setup do
    File.rm_rf!(@tmp_root)
    File.mkdir_p!(@tmp_root)
    System.put_env("XDG_DATA_HOME", Path.join(@tmp_root, "data"))
    Trust.revoke(@tmp_root)

    on_exit(fn ->
      Trust.revoke(@tmp_root)
      store_root = Path.dirname(Application.fetch_env!(:coding_agent, :store_path))
      System.put_env("XDG_DATA_HOME", Path.join(store_root, "xdg/data"))
      File.rm_rf!(@tmp_root)
    end)

    :ok
  end

  defp sandbox(opts \\ []) do
    Sandbox.from_root(Keyword.get(opts, :root, @tmp_root),
      remote_key: Keyword.get(opts, :remote_key),
      branch: Keyword.get(opts, :branch, "devel")
    )
  end

  # The layers a snapshot would have produced for this sandbox, without
  # reading a single file: shipped, global, project.
  defp snapshot(project_layer) do
    fn _workspace, _sandbox -> %{layers: %{"config" => [%{}, %{}, project_layer]}} end
  end

  defp text(lines) do
    lines
    |> Enum.map(fn %{spans: spans} -> Enum.map_join(spans, "", & &1.text) end)
    |> Enum.join("\n")
  end

  defp layer(value), do: %{"sandbox" => %{"network" => value}}

  describe "lines/1" do
    test "a repository that asked and has no grant is shown as unanswered" do
      lines =
        SandboxStatus.lines(
          sandboxes: [sandbox()],
          snapshot: snapshot(layer("full"))
        )

      shown = text(lines)
      assert shown =~ "off · own namespace, no DNS"
      assert shown =~ ~r/policy\s+off \(default\)/
      assert shown =~ ~r/request\s+full \(UNANSWERED/
      assert shown =~ ~r/grant\s+none/
      assert shown =~ "/sandbox revoke"
    end

    test "a grant answers the request and shows its date" do
      :ok = Trust.allow(sandbox(remote_key: "github.com/jansenm/gitspace"))

      lines =
        SandboxStatus.lines(
          sandboxes: [sandbox(remote_key: "github.com/jansenm/gitspace")],
          snapshot: snapshot(layer("full"))
        )

      shown = text(lines)
      assert shown =~ "full · host namespace (granted)"
      assert shown =~ ~r/request\s+full \(answered/
      assert shown =~ ~r/grant\s+granted \d{4}-\d{2}-\d{2}T/
      assert shown =~ ~r/identity\s+github\.com\/jansenm\/gitspace/
    end

    test "a shipped/global policy needs no request and no grant" do
      lines =
        SandboxStatus.lines(
          sandboxes: [sandbox()],
          snapshot: fn _, _ -> %{layers: %{"config" => [layer("full"), %{}, %{}]}} end
        )

      shown = text(lines)
      assert shown =~ "full · host namespace"
      assert shown =~ ~r/policy\s+full \(shipped\/global config\)/
      assert shown =~ ~r/request\s+none/
    end

    test "a sandbox without a remote says how it is keyed" do
      shown = text(SandboxStatus.lines(sandboxes: [sandbox()], snapshot: snapshot(%{})))
      assert shown =~ ~r/identity\s+\(none — keyed by path\)/
    end

    test "a session without a sandbox says so instead of rendering nothing" do
      assert text(SandboxStatus.lines(sandboxes: [])) =~ "no sandbox in this session"
    end

    test "a broken repository config does not take the view down" do
      lines =
        SandboxStatus.lines(
          sandboxes: [sandbox()],
          snapshot: fn _, _ -> raise "invalid TOML" end
        )

      assert text(lines) =~ ~r/policy\s+off \(default\)/
    end
  end

  describe "revoke/2" do
    test "removes the grant of the named repository only" do
      :ok = Trust.allow(sandbox(remote_key: "github.com/jansenm/gitspace"))
      :ok = Trust.allow(sandbox(remote_key: "github.com/jansenm/other"))

      gitspace = sandbox(remote_key: "github.com/jansenm/gitspace", root: "/a")
      other = sandbox(remote_key: "github.com/jansenm/other", root: "/b")

      assert SandboxStatus.revoke([gitspace, other], "gitspace") =~
               "revoked the network grant for github.com/jansenm/gitspace"

      refute Trust.granted?(gitspace)
      assert Trust.granted?(other)
    end

    test "without a repo it revokes every grant of the session" do
      :ok = Trust.allow(sandbox(remote_key: "github.com/jansenm/gitspace"))

      assert SandboxStatus.revoke([sandbox(remote_key: "github.com/jansenm/gitspace")]) =~
               "revoked the network grant for github.com/jansenm/gitspace"

      refute Trust.granted?(sandbox(remote_key: "github.com/jansenm/gitspace"))
    end

    test "it says when there was nothing to revoke" do
      assert SandboxStatus.revoke([sandbox()]) == "no network grant to revoke"
      assert SandboxStatus.revoke([], "nope") == "no sandbox named nope"
      assert SandboxStatus.revoke([]) == "no sandbox in this session"
    end
  end

  test "the lines are dialog lines, so the overlay renders them styled" do
    [%{spans: [_ | _]} = line | _] =
      SandboxStatus.lines(sandboxes: [sandbox()], snapshot: snapshot(%{}))

    assert %{spans: spans} = Dialog.normalize_line(line)
    assert Enum.all?(spans, &is_binary(&1.text))
  end
end
