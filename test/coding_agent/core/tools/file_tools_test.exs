# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Tools.FileToolsTest do
  @moduledoc """
  The native file tools under ADR 030: each operation runs as a confined
  child process through `Tools.FileExec`, and the session PROFILE is the
  only boundary. The suite's confining double does not actually confine,
  so these tests pin the tool contract (output shapes, fail-closed
  matching, caps); the real read/write/hide semantics are asserted in the
  bwrap integration tests.
  """
  use ExUnit.Case, async: true

  alias CodingAgent.Core.Tools

  setup do
    root = Path.join(System.tmp_dir!(), "agent-tools-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "sub"))
    on_exit(fn -> File.rm_rf!(root) end)
    File.write!(Path.join(root, "top.txt"), "top level")
    File.write!(Path.join(root, "nested.txt"), "nested content")
    File.write!(Path.join(root, "big.bin"), String.duplicate("x", 300 * 1024))
    File.ln_s!(Path.join(root, "top.txt"), Path.join(root, "link.txt"))

    %{scope: %{root: root}}
  end

  describe "list_dir" do
    test "lists the root directory", %{scope: scope} do
      tool = find_tool("list_dir", scope)
      {:ok, out} = ReqLLM.Tool.execute(tool, %{"path" => "."})
      assert out =~ "nested.txt"
    end

    test "marks directories with trailing slash", %{scope: scope} do
      tool = find_tool("list_dir", scope)
      {:ok, out} = ReqLLM.Tool.execute(tool, %{})
      assert out =~ ~r/^sub\/$/m
      assert out =~ ~r/^top\.txt$/m
      refute out =~ ~r/^sub\.txt/m
    end

    test "sorts entries deterministically", %{scope: scope} do
      tool = find_tool("list_dir", scope)
      {:ok, out} = ReqLLM.Tool.execute(tool, %{})
      assert String.split(out, "\n") == Enum.sort(String.split(out, "\n"))
    end

    test "reports missing directories gracefully", %{scope: scope} do
      tool = find_tool("list_dir", scope)
      {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "does-not-exist"})
      assert msg =~ "cannot list"
      assert msg =~ "does-not-exist"
      refute msg =~ "ls:"
    end

    test "rejects a file path instead of printing an ambiguous bare name", %{scope: scope} do
      tool = find_tool("list_dir", scope)
      {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "top.txt"})
      assert msg =~ "top.txt"
      assert msg =~ "is a file, not a directory"
    end
  end

  describe "read_file" do
    test "reads file content", %{scope: scope} do
      tool = find_tool("read_file", scope)
      {:ok, content} = ReqLLM.Tool.execute(tool, %{"path" => "top.txt"})
      assert content == "top level"
    end

    test "reads a file named by an absolute path", %{scope: scope} do
      tool = find_tool("read_file", scope)
      absolute = Path.join(scope.root, "top.txt")
      {:ok, content} = ReqLLM.Tool.execute(tool, %{"path" => absolute})
      assert content == "top level"
    end

    test "rejects files above 256 KiB", %{scope: scope} do
      tool = find_tool("read_file", scope)
      {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "big.bin"})
      assert msg =~ "256 KiB"
    end

    test "reports a missing file with the tool's own message", %{scope: scope} do
      tool = find_tool("read_file", scope)
      {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "nope.txt"})
      assert msg =~ "nope.txt"
      assert msg =~ "No such file or directory"
      refute msg =~ "cat:"
    end

    test "reports a directory without leaking the cat shell speaker", %{scope: scope} do
      tool = find_tool("read_file", scope)
      {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "sub"})
      assert msg =~ "sub"
      assert msg =~ "Is a directory"
      refute msg =~ "cat:"
    end

    test "rejects a binary file and names its type and size", %{scope: scope} do
      png = <<0x89, "PNG\r\n\x1A\n", 0, 0, 0, 0>>
      File.write!(Path.join(scope.root, "logo.png"), png)
      tool = find_tool("read_file", scope)

      {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "logo.png"})
      assert msg =~ "logo.png"
      assert msg =~ "binary"
      assert msg =~ "PNG image"
      assert msg =~ "#{byte_size(png)} bytes"
    end

    test "rejects binary content reached through a line window too", %{scope: scope} do
      png = <<0x89, "PNG\r\n\x1A\n", 0, 0, 0, 0>>
      File.write!(Path.join(scope.root, "logo.png"), png)
      tool = find_tool("read_file", scope)

      {:error, msg} =
        ReqLLM.Tool.execute(tool, %{"path" => "logo.png", "offset" => 1, "limit" => 1})

      assert msg =~ "binary"
      assert msg =~ "read_file only returns text"
    end

    test "a complete line window needs no navigation note", %{scope: scope} do
      File.write!(Path.join(scope.root, "lines.txt"), Enum.map_join(1..10, "\n", &"L#{&1}"))
      tool = find_tool("read_file", scope)

      {:ok, win} =
        ReqLLM.Tool.execute(tool, %{"path" => "lines.txt", "offset" => 1, "limit" => 50})

      assert win =~ "L1"
      assert win =~ "L10"
      refute win =~ "[... lines"
      refute win =~ "read on with offset"
    end

    test "an offset past the end is refused instead of inventing a backwards range", %{
      scope: scope
    } do
      File.write!(Path.join(scope.root, "lines.txt"), Enum.map_join(1..10, "\n", &"L#{&1}"))
      tool = find_tool("read_file", scope)

      {:error, msg} =
        ReqLLM.Tool.execute(tool, %{"path" => "lines.txt", "offset" => 900})

      assert msg == "file has 10 lines; offset 900 is past the end"
      refute msg =~ "lines 900-"
    end

    test "requires a non-empty path", %{scope: scope} do
      tool = find_tool("read_file", scope)
      assert {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => ""})
      assert msg =~ "non-empty"
    end

    test "reads a line window with offset and limit (ADR 038)", %{scope: scope} do
      File.write!(Path.join(scope.root, "lines.txt"), Enum.map_join(1..10, "\n", &"L#{&1}"))
      tool = find_tool("read_file", scope)

      {:ok, win} =
        ReqLLM.Tool.execute(tool, %{"path" => "lines.txt", "offset" => 3, "limit" => 2})

      assert win =~ "L3\nL4"
      assert win =~ "lines 3-4 of 10"
      assert win =~ "read on with offset 5"
    end

    test "a window reads a file larger than the whole-file cap", %{scope: scope} do
      # 5000 lines well over 256 KiB; the window must still work
      File.write!(Path.join(scope.root, "huge.log"), Enum.map_join(1..5000, "\n", &"row #{&1}"))

      tool = find_tool("read_file", scope)
      {:ok, win} = ReqLLM.Tool.execute(tool, %{"path" => "huge.log", "offset" => 4999})

      assert win =~ "row 4999"
      assert win =~ "row 5000"
      assert win =~ "lines 4999-5000 of 5000"
    end

    test "offset without a limit uses the default page size", %{scope: scope} do
      File.write!(Path.join(scope.root, "lines.txt"), Enum.map_join(1..300, "\n", &"L#{&1}"))
      tool = find_tool("read_file", scope)

      {:ok, win} = ReqLLM.Tool.execute(tool, %{"path" => "lines.txt", "offset" => 1})
      # default limit is 200
      assert win =~ "lines 1-200 of 300"
    end

    test "limit without an offset reads from the first line", %{scope: scope} do
      File.write!(Path.join(scope.root, "lines.txt"), Enum.map_join(1..10, "\n", &"L#{&1}"))
      tool = find_tool("read_file", scope)

      {:ok, win} = ReqLLM.Tool.execute(tool, %{"path" => "lines.txt", "limit" => 3})
      assert win =~ "L1\nL2\nL3"
      assert win =~ "lines 1-3 of 10"
      refute win =~ "offset must be"
    end

    test "rejects a non-positive offset", %{scope: scope} do
      tool = find_tool("read_file", scope)
      assert {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "top.txt", "offset" => 0})
      assert msg =~ "positive integer"
    end
  end

  describe "write_file (confined tee)" do
    test "writes content", %{scope: scope} do
      tool = find_tool("write_file", scope)
      {:ok, msg} = ReqLLM.Tool.execute(tool, %{"path" => "new.txt", "content" => "written"})

      assert msg =~ "wrote new.txt"
      assert File.read!(Path.join(scope.root, "new.txt")) == "written"
    end

    test "overwrites an existing file", %{scope: scope} do
      tool = find_tool("write_file", scope)
      {:ok, _} = ReqLLM.Tool.execute(tool, %{"path" => "top.txt", "content" => "replaced"})
      assert File.read!(Path.join(scope.root, "top.txt")) == "replaced"
    end

    test "is byte-exact for multibyte content", %{scope: scope} do
      tool = find_tool("write_file", scope)
      content = String.duplicate("ü✓ line\n", 300)
      {:ok, _} = ReqLLM.Tool.execute(tool, %{"path" => "uni.txt", "content" => content})
      assert File.read!(Path.join(scope.root, "uni.txt")) == content
    end

    test "reports a missing directory rather than raising", %{scope: scope} do
      tool = find_tool("write_file", scope)

      {:error, msg} =
        ReqLLM.Tool.execute(tool, %{"path" => "no/such/dir.txt", "content" => "x"})

      assert msg =~ "no/such/dir.txt"
      # and it names the way out rather than leaving the bare dd message
      assert msg =~ "does not exist"
      assert msg =~ "parents"
    end

    test "a large failed write is an error, not a dead turn (review N107)", %{scope: scope} do
      tool = find_tool("write_file", scope)

      # 300 KiB is past the pipe buffer: `dd` exits without reading stdin
      # when the output cannot be opened, so the write end saw EPIPE and
      # the turn worker got `EXIT :epipe` instead of a tool result.
      payload = String.duplicate("x", 300_000)

      assert {:error, msg} =
               ReqLLM.Tool.execute(tool, %{"path" => "no/such/dir.txt", "content" => payload})

      assert msg =~ "no/such/dir.txt"
      assert msg =~ "does not exist"
    end

    test "a failed write never repeats the payload back", %{scope: scope} do
      tool = find_tool("write_file", scope)
      payload = String.duplicate("A", 200) <> "END_OF_PAYLOAD"

      {:error, msg} =
        ReqLLM.Tool.execute(tool, %{"path" => "no/such/dir.txt", "content" => payload})

      # `tee` echoed the payload onto stdout, which Exec merges into the
      # error text: the model got its own content back glued to the
      # message (measured at 443 chars for a 313-char write). `dd` writes
      # stdin and reports on stderr alone.
      refute msg =~ "END_OF_PAYLOAD"
      refute msg =~ String.duplicate("A", 20)
    end

    test "an overwrite truncates to the new content", %{scope: scope} do
      tool = find_tool("write_file", scope)

      {:ok, _} =
        ReqLLM.Tool.execute(tool, %{
          "path" => "top.txt",
          "content" => String.duplicate("long ", 200)
        })

      {:ok, _} = ReqLLM.Tool.execute(tool, %{"path" => "top.txt", "content" => "short"})
      assert File.read!(Path.join(scope.root, "top.txt")) == "short"
    end

    test "parents: true creates the missing chain", %{scope: scope} do
      tool = find_tool("write_file", scope)

      {:ok, _} =
        ReqLLM.Tool.execute(tool, %{
          "path" => "deep/a/b.txt",
          "content" => "made",
          "parents" => true
        })

      assert File.read!(Path.join(scope.root, "deep/a/b.txt")) == "made"
    end

    test "parents: true is a no-op when the directory already exists", %{scope: scope} do
      tool = find_tool("write_file", scope)

      {:ok, _} =
        ReqLLM.Tool.execute(tool, %{"path" => "sub/ok.txt", "content" => "x", "parents" => true})

      assert File.read!(Path.join(scope.root, "sub/ok.txt")) == "x"
    end

    test "parents: true on a path whose parent is a FILE fails loudly", %{scope: scope} do
      tool = find_tool("write_file", scope)

      {:error, msg} =
        ReqLLM.Tool.execute(tool, %{"path" => "top.txt/x", "content" => "x", "parents" => true})

      assert msg =~ "File exists"
    end
  end

  describe "edit (confined read, BEAM replace, confined write)" do
    test "replaces a unique occurrence", %{scope: scope} do
      tool = find_tool("edit", scope)

      {:ok, msg} =
        ReqLLM.Tool.execute(tool, %{
          "path" => "top.txt",
          "old_string" => "top",
          "new_string" => "TOP"
        })

      assert msg =~ "1 replacement"
      assert File.read!(Path.join(scope.root, "top.txt")) == "TOP level"
    end

    test "an ambiguous match refuses (fail closed)", %{scope: scope} do
      File.write!(Path.join(scope.root, "dup.txt"), "x x")
      tool = find_tool("edit", scope)

      {:error, msg} =
        ReqLLM.Tool.execute(tool, %{
          "path" => "dup.txt",
          "old_string" => "x",
          "new_string" => "y"
        })

      assert msg =~ "ambiguous"
      assert File.read!(Path.join(scope.root, "dup.txt")) == "x x"
    end

    test "a stale match refuses and points at re-reading", %{scope: scope} do
      tool = find_tool("edit", scope)

      {:error, msg} =
        ReqLLM.Tool.execute(tool, %{
          "path" => "top.txt",
          "old_string" => "not present",
          "new_string" => "y"
        })

      assert msg =~ "not found"
      assert msg =~ "re-read"
    end

    test "empty old_string creates a missing file", %{scope: scope} do
      tool = find_tool("edit", scope)

      {:ok, _} =
        ReqLLM.Tool.execute(tool, %{
          "path" => "created.txt",
          "old_string" => "",
          "new_string" => "fresh"
        })

      assert File.read!(Path.join(scope.root, "created.txt")) == "fresh"
    end

    test "empty old_string on an existing file refuses", %{scope: scope} do
      tool = find_tool("edit", scope)

      {:error, msg} =
        ReqLLM.Tool.execute(tool, %{
          "path" => "top.txt",
          "old_string" => "",
          "new_string" => "x"
        })

      assert msg =~ "already exists"
    end

    test "a missing file for a real edit refuses", %{scope: scope} do
      tool = find_tool("edit", scope)

      {:error, msg} =
        ReqLLM.Tool.execute(tool, %{
          "path" => "gone.txt",
          "old_string" => "a",
          "new_string" => "b"
        })

      assert msg =~ "no such file"
    end
  end

  describe "delete_file (confined rm)" do
    test "deletes a file", %{scope: scope} do
      tool = find_tool("delete_file", scope)
      {:ok, msg} = ReqLLM.Tool.execute(tool, %{"path" => "top.txt"})
      assert msg =~ "deleted top.txt"
      refute File.exists?(Path.join(scope.root, "top.txt"))
    end

    test "a directory without dir/recursive is rm's own error, not a silent success", %{
      scope: scope
    } do
      tool = find_tool("delete_file", scope)
      File.mkdir_p!(Path.join(scope.root, "empty-dir"))

      {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "empty-dir"})
      assert msg =~ "Is a directory"
      assert File.dir?(Path.join(scope.root, "empty-dir"))
    end

    test "dir: true removes an empty directory", %{scope: scope} do
      tool = find_tool("delete_file", scope)
      File.mkdir_p!(Path.join(scope.root, "empty-dir"))

      {:ok, _} = ReqLLM.Tool.execute(tool, %{"path" => "empty-dir", "dir" => true})
      refute File.exists?(Path.join(scope.root, "empty-dir"))
    end

    test "dir: true on a plain FILE is refused, not a silent delete (rm --dir would succeed)", %{
      scope: scope
    } do
      tool = find_tool("delete_file", scope)

      # measured: `rm --dir -- top.txt` exits 0 without a message, so the
      # flag alone answers nothing about the shape
      {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "top.txt", "dir" => true})
      assert msg =~ "not a directory"
      assert msg =~ "no flag"
      assert msg =~ "recursive"
      assert File.read!(Path.join(scope.root, "top.txt")) == "top level"
    end

    test "dir: true on a SYMLINK is refused (a link to a directory is not a directory)", %{
      scope: scope
    } do
      tool = find_tool("delete_file", scope)
      File.mkdir_p!(Path.join(scope.root, "link-target"))
      File.ln_s!("link-target", Path.join(scope.root, "link-to-dir"))

      {:error, msg} =
        ReqLLM.Tool.execute(tool, %{"path" => "link-to-dir", "dir" => true})

      assert msg =~ "not a directory"

      # with no flag the link goes, and its target stays
      {:ok, _} = ReqLLM.Tool.execute(tool, %{"path" => "link-to-dir"})
      assert File.dir?(Path.join(scope.root, "link-target"))
    end

    test "recursive: true is allowed for every shape", %{scope: scope} do
      tool = find_tool("delete_file", scope)

      {:ok, _} = ReqLLM.Tool.execute(tool, %{"path" => "top.txt", "recursive" => true})
      refute File.exists?(Path.join(scope.root, "top.txt"))

      {:ok, _} = ReqLLM.Tool.execute(tool, %{"path" => "nested.txt", "recursive" => true})
      refute File.exists?(Path.join(scope.root, "nested.txt"))
    end

    test "a non-empty directory needs recursive: true", %{scope: scope} do
      tool = find_tool("delete_file", scope)
      File.mkdir_p!(Path.join(scope.root, "full-dir"))
      File.write!(Path.join(scope.root, "full-dir/f.txt"), "x")

      {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "full-dir", "dir" => true})
      assert msg =~ "Directory not empty"

      {:ok, _} =
        ReqLLM.Tool.execute(tool, %{"path" => "full-dir", "dir" => true, "recursive" => true})

      refute File.exists?(Path.join(scope.root, "full-dir"))
    end

    test "a symlink is removed as the link, never its target", %{scope: scope} do
      tool = find_tool("delete_file", scope)
      {:ok, _} = ReqLLM.Tool.execute(tool, %{"path" => "link.txt"})
      refute File.exists?(Path.join(scope.root, "link.txt"))
      assert File.read!(Path.join(scope.root, "top.txt")) == "top level"
    end

    test "a missing path is rm's error, not a silent success", %{scope: scope} do
      tool = find_tool("delete_file", scope)
      {:error, msg} = ReqLLM.Tool.execute(tool, %{"path" => "gone.txt"})
      assert msg =~ "No such file"
    end
  end

  describe "move_file (confined mv)" do
    test "renames a path", %{scope: scope} do
      tool = find_tool("move_file", scope)
      {:ok, msg} = ReqLLM.Tool.execute(tool, %{"from" => "top.txt", "to" => "renamed.txt"})

      assert msg =~ "moved top.txt to renamed.txt"
      refute File.exists?(Path.join(scope.root, "top.txt"))
      assert File.read!(Path.join(scope.root, "renamed.txt")) == "top level"
    end

    test "an existing destination refuses and names force", %{scope: scope} do
      tool = find_tool("move_file", scope)
      File.write!(Path.join(scope.root, "dest.txt"), "keep")

      {:error, msg} = ReqLLM.Tool.execute(tool, %{"from" => "top.txt", "to" => "dest.txt"})
      assert msg =~ "already exists"
      assert msg =~ "force"
      # neither side changed
      assert File.read!(Path.join(scope.root, "dest.txt")) == "keep"
      assert File.exists?(Path.join(scope.root, "top.txt"))
    end

    test "force: true overwrites the destination", %{scope: scope} do
      tool = find_tool("move_file", scope)
      File.write!(Path.join(scope.root, "dest.txt"), "old")

      {:ok, _} =
        ReqLLM.Tool.execute(tool, %{"from" => "top.txt", "to" => "dest.txt", "force" => true})

      assert File.read!(Path.join(scope.root, "dest.txt")) == "top level"
      refute File.exists?(Path.join(scope.root, "top.txt"))
    end

    test "to is the exact path (-T), never a directory to move into", %{scope: scope} do
      tool = find_tool("move_file", scope)

      # `mv -- top.txt sub` would put the file at sub/top.txt; -T refuses
      # (or renames), it never moves INTO sub.
      {:error, _msg} = ReqLLM.Tool.execute(tool, %{"from" => "top.txt", "to" => "sub"})
      assert File.exists?(Path.join(scope.root, "top.txt"))
      refute File.exists?(Path.join(scope.root, "sub/top.txt"))
    end

    test "a symlink moves as the link, never its target", %{scope: scope} do
      tool = find_tool("move_file", scope)
      {:ok, _} = ReqLLM.Tool.execute(tool, %{"from" => "link.txt", "to" => "moved-link"})
      assert File.lstat!(Path.join(scope.root, "moved-link")).type == :symlink
      assert File.read!(Path.join(scope.root, "top.txt")) == "top level"
    end

    test "a missing source is mv's error", %{scope: scope} do
      tool = find_tool("move_file", scope)
      {:error, msg} = ReqLLM.Tool.execute(tool, %{"from" => "gone.txt", "to" => "x.txt"})
      assert msg =~ "No such file" or msg =~ "cannot stat"
    end
  end

  defp find_tool(name, scope) do
    Enum.find(Tools.all(scope), &(&1.name == name))
  end
end
