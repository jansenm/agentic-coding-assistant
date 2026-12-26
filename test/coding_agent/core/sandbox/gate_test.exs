# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Sandbox.GateTest do
  use ExUnit.Case, async: false

  import CodingAgent.SandboxCase
  import ExUnit.CaptureLog

  alias CodingAgent.Core.Permissions
  alias CodingAgent.Core.Sandbox.Network.Trust
  alias CodingAgent.Core.Session
  alias CodingAgent.TestSandbox.Stub

  @tmp_root System.tmp_dir!()
            |> Path.join("agent-sandbox-gate-#{System.unique_integer([:positive])}")

  setup_all do
    File.mkdir_p!(@tmp_root)
    on_exit(fn -> File.rm_rf!(@tmp_root) end)
    :ok
  end

  setup do
    File.rm_rf!(@tmp_root)
    File.mkdir_p!(@tmp_root)
    # the suite default (config/test.exs): confining test double — a
    # session requires confinement (ADR 030)
    put_sandbox(Stub)

    # The grant file is machine-local state that outlives one test: revoke
    # before AND after, so a failing test cannot leave the network granted
    # for the rest of the file (that leak made the next git test pass
    # unasked).
    Trust.revoke(%{root: @tmp_root})
    on_exit(fn -> Trust.revoke(%{root: @tmp_root}) end)
    :ok
  end

  defp start_session(id) do
    {:ok, _} =
      CodingAgent.Core.Session.Supervisor.start_session(
        id: id,
        scope_root: @tmp_root,
        test_mode: true
      )
  end

  defp gate(id, calls), do: Session.debug_gate(id, calls)

  describe "without a usable sandbox (ADR 030: no session starts)" do
    test "a session refuses to start when no usable sandbox is configured" do
      put_sandbox(CodingAgent.TestSandbox.Unavailable)

      assert {:error, {%RuntimeError{message: message}, _stack}} =
               CodingAgent.Core.Session.Supervisor.start_session(
                 id: "none-refuse-#{System.unique_integer()}",
                 scope_root: @tmp_root,
                 test_mode: true
               )

      assert message =~ "no usable sandbox"
    end
  end

  describe "with confinement" do
    test "shell is allow-by-default and does not interrupt" do
      id = "conf-allow-#{System.unique_integer()}"
      start_session(id)

      marker = Path.join(@tmp_root, "ran-#{System.unique_integer()}")

      :ok =
        gate(id, [
          %{id: "c1", name: "shell", arguments: %{"command" => "touch #{marker}"}}
        ])

      {:ok, state} = Session.state(id)
      refute state.status == :interrupted
      assert File.exists?(marker)
    end

    test "a network escalation interrupts" do
      id = "conf-net-#{System.unique_integer()}"
      start_session(id)

      :ok =
        gate(id, [
          %{
            id: "c1",
            name: "shell",
            arguments: %{
              "command" => "curl example.com",
              "network" => true,
              "reason" => "install the missing dependency"
            }
          }
        ])

      {:ok, state} = Session.state(id)
      assert state.status == :interrupted
    end

    test "a machine-local grant for the repository is not asked about again" do
      # the human answered the dialog ONCE ("always for this repository");
      # the grant is read on every call, so it takes effect without a restart
      :ok = Trust.allow(%{root: @tmp_root})

      id = "conf-net-granted-#{System.unique_integer()}"
      start_session(id)
      marker = Path.join(@tmp_root, "net-granted-#{System.unique_integer()}")

      :ok =
        gate(id, [
          %{
            id: "c1",
            name: "shell",
            arguments: %{
              "command" => "touch #{marker}",
              "network" => true,
              "reason" => "install the missing dependency"
            }
          }
        ])

      {:ok, state} = Session.state(id)
      refute state.status == :interrupted
      assert File.exists?(marker)
    end

    test "answering 'always for this repository' records the grant and unblocks the next call" do
      # the human's `a` in the dialog: approve AND record the grant, so the
      # second turn of the same build does not ask again — without a restart
      id = "conf-net-always-#{System.unique_integer()}"
      start_session(id)
      refute Trust.granted?(%{root: @tmp_root})

      first = Path.join(@tmp_root, "first-#{System.unique_integer()}")

      :ok =
        gate(id, [
          %{
            id: "c1",
            name: "shell",
            arguments: %{
              "command" => "touch #{first}",
              "network" => true,
              "reason" => "install the missing dependency"
            }
          }
        ])

      {:ok, %{status: :interrupted}} = Session.state(id)
      refute File.exists?(first)

      {:ok, _} = Session.decide(id, [%{id: "c1", decision: :approve_always}])
      assert File.exists?(first)
      assert Trust.granted?(%{root: @tmp_root})

      second = Path.join(@tmp_root, "second-#{System.unique_integer()}")

      :ok =
        gate(id, [
          %{
            id: "c2",
            name: "shell",
            arguments: %{
              "command" => "touch #{second}",
              "network" => true,
              "reason" => "install the next dependency"
            }
          }
        ])

      {:ok, state} = Session.state(id)
      refute state.status == :interrupted
      assert File.exists?(second)
    end

    test "a plain approval records nothing" do
      id = "conf-net-yes-#{System.unique_integer()}"
      start_session(id)

      :ok =
        gate(id, [
          %{
            id: "c1",
            name: "shell",
            arguments: %{
              "command" => "true",
              "network" => true,
              "reason" => "one-off lookup"
            }
          }
        ])

      {:ok, _} = Session.decide(id, [%{id: "c1", decision: :approve}])
      refute Trust.granted?(%{root: @tmp_root})
    end

    test "revoking the grant makes the same call ask again" do
      :ok = Trust.allow(%{root: @tmp_root})
      :ok = Trust.revoke(%{root: @tmp_root})

      id = "conf-net-revoked-#{System.unique_integer()}"
      start_session(id)

      :ok =
        gate(id, [
          %{
            id: "c1",
            name: "shell",
            arguments: %{
              "command" => "curl example.com",
              "network" => true,
              "reason" => "install the missing dependency"
            }
          }
        ])

      {:ok, state} = Session.state(id)
      assert state.status == :interrupted
    end

    test "an escalation without a reason is refused without a pause" do
      id = "conf-net-noreason-#{System.unique_integer()}"
      start_session(id)

      log =
        capture_log(fn ->
          :ok =
            gate(id, [
              %{
                id: "c1",
                name: "shell",
                arguments: %{"command" => "curl example.com", "network" => true}
              }
            ])
        end)

      {:ok, state} = Session.state(id)
      refute state.status == :interrupted
      last = ReqLLM.Context.to_list(state.context) |> List.last()
      assert last.role == :tool
      assert last.content |> text() =~ "reason"
      assert log =~ "escalation without reason"
    end

    test "a change_vcs escalation interrupts" do
      id = "conf-git-#{System.unique_integer()}"
      start_session(id)

      :ok =
        gate(id, [
          %{
            id: "c1",
            name: "shell",
            arguments: %{
              "command" => "./release.sh",
              "change_vcs" => true,
              "reason" => "release script commits the version bump"
            }
          }
        ])

      {:ok, state} = Session.state(id)
      assert state.status == :interrupted
    end

    test "git is allow-by-default, write operations included" do
      # ADR 015's gate rule: git is allow-by-default like shell. The gate had
      # grown a read/write classification of its own and asked for EVERY write
      # operation, so `git commit` cost a keystroke on every turn.
      id = "conf-git-allow-#{System.unique_integer()}"
      start_session(id)

      :ok =
        gate(id, [
          %{id: "c1", name: "git", arguments: %{"args" => ["status"]}},
          %{id: "c2", name: "git", arguments: %{"args" => ["commit", "-m", "x"]}},
          %{id: "c3", name: "git", arguments: %{"args" => ["push"]}}
        ])

      {:ok, state} = Session.state(id)
      refute state.status == :interrupted
      assert state.pending_tool_calls == []
    end

    test "a stated git escalation still asks" do
      id = "conf-git-esc-#{System.unique_integer()}"
      start_session(id)

      :ok =
        gate(id, [
          %{
            id: "c1",
            name: "git",
            arguments: %{
              "args" => ["fetch"],
              "network" => true,
              "reason" => "fetch the remote before rebasing"
            }
          }
        ])

      {:ok, state} = Session.state(id)
      assert state.status == :interrupted
    end

    test "an explicit policy deny still wins over confinement" do
      id = "conf-deny-#{System.unique_integer()}"
      toml = "[permissions.shell]\n\"*\" = \"deny\"\n"
      path = Path.join(@tmp_root, "deny-shell.toml")
      File.write!(path, toml)
      policy = Permissions.load(nil, path)

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          scope_root: @tmp_root,
          test_mode: true,
          policy: policy
        )

      :ok = gate(id, [%{id: "c1", name: "shell", arguments: %{"command" => "echo hi"}}])

      {:ok, state} = Session.state(id)
      refute state.status == :interrupted
      last = ReqLLM.Context.to_list(state.context) |> List.last()
      assert last.role == :tool
      assert last.content |> text() =~ "denied"
    end

    test "an explicit policy allow still runs even with an escalation" do
      id = "conf-allow-explicit-#{System.unique_integer()}"
      toml = "[permissions.shell]\n\"*\" = \"allow\"\n"
      path = Path.join(@tmp_root, "allow-shell.toml")
      File.write!(path, toml)
      policy = Permissions.load(nil, path)

      {:ok, _} =
        CodingAgent.Core.Session.Supervisor.start_session(
          id: id,
          scope_root: @tmp_root,
          test_mode: true,
          policy: policy
        )

      :ok =
        gate(id, [
          %{id: "c1", name: "shell", arguments: %{"command" => "echo hi", "network" => true}}
        ])

      {:ok, state} = Session.state(id)
      refute state.status == :interrupted
    end
  end

  defp text(content) when is_binary(content), do: content

  defp text(content) when is_list(content) do
    Enum.map_join(content, "", fn
      %ReqLLM.Message.ContentPart{text: t} -> t || ""
      _ -> ""
    end)
  end

  defp text(content), do: inspect(content)
end
