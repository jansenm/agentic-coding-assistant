# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Sandbox.IdentityTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Core.Sandbox.Identity

  @host_passwd """
  root:x:0:0:root:/root:/bin/bash
  mjansen:x:1000:1000:Michael Jansen:/home/mjansen:/bin/bash
  nobody:x:65534:65534:Kernel Overflow User:/var/lib/nobody:/sbin/nologin
  """

  describe "render/2" do
    test "gives the overflow entry the caller's home" do
      rendered = Identity.render(@host_passwd, "/home/mjansen")

      assert rendered =~
               "nobody:x:65534:65534:Kernel Overflow User:/home/mjansen:/sbin/nologin"
    end

    test "leaves every other entry alone" do
      rendered = Identity.render(@host_passwd, "/home/mjansen")

      assert rendered =~ "root:x:0:0:root:/root:/bin/bash"
      assert rendered =~ "mjansen:x:1000:1000:Michael Jansen:/home/mjansen:/bin/bash"
    end

    test "keeps the trailing newline and the line count" do
      rendered = Identity.render(@host_passwd, "/home/mjansen")

      assert length(String.split(rendered, "\n")) == length(String.split(@host_passwd, "\n"))
      assert String.ends_with?(rendered, "\n")
    end

    test "adds the entry when the host has none" do
      rendered = Identity.render("root:x:0:0:root:/root:/bin/bash\n", "/home/mjansen")

      assert rendered =~ "nobody:x:65534:65534:"
      assert rendered =~ ":/home/mjansen:"
    end

    test "replaces a home that held a colon-free path with one that may hold spaces" do
      passwd = "nobody:x:65534:65534:nobody:/var/lib/nobody:/usr/sbin/nologin\n"
      rendered = Identity.render(passwd, "/home/some user")

      assert rendered =~ ":/home/some user:"
    end
  end

  describe "prepare/1" do
    setup do
      dir = Path.join(System.tmp_dir!(), "identity-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    test "writes a passwd under the state dir and names the home", %{dir: dir} do
      assert {:overflow, 65534, 65534, path} = Identity.prepare(dir)

      assert path == Path.join([dir, "sandbox", "passwd"])
      assert File.read!(path) =~ ":/#{System.get_env("HOME") |> String.trim_leading("/")}:"
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o644
    end

    test "rewrites nothing when the content is unchanged", %{dir: dir} do
      {:overflow, _, _, path} = Identity.prepare(dir)
      first = File.stat!(path).mtime

      Process.sleep(1100)
      {:overflow, _, _, ^path} = Identity.prepare(dir)

      assert File.stat!(path).mtime == first
    end

    test "the overflow entry is the id bubblewrap shows, not the caller's", %{dir: dir} do
      {:overflow, uid, gid, path} = Identity.prepare(dir)

      assert {uid, gid} == {65534, 65534}
      assert Identity.uid() == uid
      assert Identity.gid() == gid
      assert File.read!(path) =~ ":#{uid}:#{gid}:"
    end
  end
end
