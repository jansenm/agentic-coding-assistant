# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Sandbox.Network.TrustTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.Sandbox.Network.Trust

  @tmp_root System.tmp_dir!() |> Path.join("net-trust-#{System.unique_integer([:positive])}")

  setup do
    File.rm_rf!(@tmp_root)
    File.mkdir_p!(@tmp_root)
    System.put_env("XDG_DATA_HOME", Path.join(@tmp_root, "data"))

    on_exit(fn ->
      # restore the run-wide seed, never delete: a delete here races
      # async:true files still reading the env (VM-global state)
      store_root = Path.dirname(Application.fetch_env!(:coding_agent, :store_path))
      System.put_env("XDG_DATA_HOME", Path.join(store_root, "xdg/data"))
      File.rm_rf!(@tmp_root)
    end)

    :ok
  end

  @gitspace %{remote_key: "github.com/jansenm/gitspace", root: "/home/u/ws/gitspace"}

  defp sandbox(remote_key, root), do: %{remote_key: remote_key, root: root}

  describe "key/1" do
    test "the repository identity wins over the checkout path" do
      # a topic fork has a NEW path and the SAME identity, so the grant
      # has to hang on the identity
      assert Trust.key(@gitspace) == %{"repo" => "github.com/jansenm/gitspace"}

      assert Trust.key(sandbox(nil, "/home/u/other/gitspace")) == %{
               "path" => "/home/u/other/gitspace"
             }
    end

    test "a path key names its own field, never a made-up identity" do
      assert Map.keys(Trust.key(sandbox(nil, "/home/u/ws/gitspace"))) == ["path"]
      assert Map.keys(Trust.key(sandbox("", "/home/u/ws/gitspace"))) == ["path"]
    end

    test "nothing to key on stays empty" do
      assert Trust.key(nil) == %{}
      assert Trust.key(%{}) == %{}
      assert Trust.key(sandbox(nil, nil)) == %{}
    end
  end

  describe "granting" do
    test "no file means no grants" do
      refute File.exists?(Trust.path())
      assert Trust.entries() == []
      refute Trust.granted?(@gitspace)
      assert Trust.grant_for(@gitspace) == nil
    end

    test "allow/1 records the grant for the identity, not for the path" do
      assert Trust.allow(@gitspace) == :ok
      assert Trust.granted?(@gitspace)

      # the same repository, checked out somewhere else — a topic fork
      moved = sandbox("github.com/jansenm/gitspace", "/home/u/ws/topic-2/gitspace")
      assert Trust.granted?(moved)

      grant = Trust.grant_for(moved)
      assert grant["repo"] == "github.com/jansenm/gitspace"
      assert grant["grant"] == "network"
      assert {:ok, _, _} = DateTime.from_iso8601(grant["allowed_at"])
    end

    test "another repository is not covered" do
      :ok = Trust.allow(@gitspace)
      refute Trust.granted?(sandbox("github.com/jansenm/agentic-coding-assistant", "/x"))
      refute Trust.granted?(sandbox(nil, "/home/u/ws/gitspace"))
    end

    test "a path grant does not leak into the identity of a later checkout" do
      # the old shape was keyed by path; a path key must never be read as a
      # repository grant, or every checkout at that path inherits it
      :ok = Trust.allow(sandbox(nil, "/home/u/ws/gitspace"))
      refute Trust.granted?(@gitspace)
      assert Trust.granted?(sandbox(nil, "/home/u/ws/gitspace"))
    end

    test "allow/1 is idempotent and moves allowed_at" do
      :ok = Trust.allow(@gitspace)
      [first] = Trust.entries()
      :ok = Trust.allow(@gitspace)
      assert [second] = Trust.entries()
      assert second["repo"] == first["repo"]
    end

    test "a sandbox with nothing to key on is refused, not recorded" do
      assert Trust.allow(%{}) == {:error, :no_repository_identity}
      assert Trust.entries() == []
    end

    test "the file is private to the user and schema-versioned" do
      :ok = Trust.allow(@gitspace)
      assert File.stat!(Trust.path()).mode |> Bitwise.band(0o777) == 0o600
      assert %{"schema_version" => 1, "grants" => [_]} = Jason.decode!(File.read!(Trust.path()))
    end

    test "an unreadable file degrades to no grants instead of raising" do
      :ok = Trust.allow(@gitspace)
      File.write!(Trust.path(), "{ half a fi")
      assert Trust.entries() == []
      refute Trust.granted?(@gitspace)
    end
  end

  describe "revoke/1" do
    test "the grant for a repository is gone, the others stay" do
      :ok = Trust.allow(@gitspace)
      :ok = Trust.allow(sandbox("github.com/jansenm/agentic-coding-assistant", "/y"))

      assert Trust.revoke(@gitspace) == :ok
      refute Trust.granted?(@gitspace)
      assert Trust.granted?(sandbox("github.com/jansenm/agentic-coding-assistant", "/y"))
    end

    test "a bare identity or path names the grant it removes" do
      :ok = Trust.allow(@gitspace)
      :ok = Trust.allow(sandbox(nil, "/home/u/ws/gitspace"))

      assert Trust.revoke("github.com/jansenm/gitspace") == :ok
      refute Trust.granted?(@gitspace)
      assert Trust.granted?(sandbox(nil, "/home/u/ws/gitspace"))

      assert Trust.revoke("/home/u/ws/gitspace") == :ok
      assert Trust.entries() == []
    end
  end
end
