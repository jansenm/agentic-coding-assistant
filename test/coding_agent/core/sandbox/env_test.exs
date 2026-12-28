# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Sandbox.EnvTest do
  use ExUnit.Case, async: false

  alias CodingAgent.Core.Sandbox.Env

  # The construction reads the host, so a test that asserts on facts pins
  # them explicitly instead of depending on the machine it runs on.
  defp with_host(vars, fun) do
    original = Map.new(vars, fn {key, _} -> {key, System.get_env(key)} end)
    Enum.each(vars, fn {key, value} -> System.put_env(key, value) end)

    try do
      fun.()
    after
      Enum.each(original, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end
  end

  defp get(pairs, key) do
    case List.keyfind(pairs, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  describe "compose/2" do
    test "PATH and TMPDIR are the construction's own decisions" do
      pairs = Env.compose(%{}, [])

      assert get(pairs, "PATH") == "/usr/local/bin:/usr/bin:/bin"
      assert get(pairs, "TMPDIR") == "/tmp"
    end

    test "the server's own environment is not inherited" do
      with_host(%{"RELEASE_ROOT" => "/opt/rel", "PROGNAME" => "erl"}, fn ->
        pairs = Env.compose(%{}, [])
        names = Enum.map(pairs, fn {key, _} -> key end)

        refute "RELEASE_ROOT" in names
        refute "PROGNAME" in names
      end)
    end

    test "the display reaches the child, so a helper can ask the human" do
      with_host(
        %{
          "WAYLAND_DISPLAY" => "wayland-1",
          "DISPLAY" => ":0",
          "SSH_ASKPASS" => "/usr/bin/ksshaskpass",
          "SSH_ASKPASS_REQUIRE" => "force",
          "XAUTHORITY" => "/run/user/1000/xauth_abc"
        },
        fn ->
          pairs = Env.compose(%{})

          assert get(pairs, "WAYLAND_DISPLAY") == "wayland-1"
          assert get(pairs, "DISPLAY") == ":0"
          assert get(pairs, "SSH_ASKPASS") == "/usr/bin/ksshaskpass"
          assert get(pairs, "SSH_ASKPASS_REQUIRE") == "force"
          assert get(pairs, "XAUTHORITY") == "/run/user/1000/xauth_abc"
        end
      )
    end

    test "a headless host passes no display at all" do
      with_host(%{}, fn ->
        pairs = Env.compose(%{})

        refute get(pairs, "DISPLAY")
        refute get(pairs, "WAYLAND_DISPLAY")
        refute get(pairs, "SSH_ASKPASS")
      end)
    end

    test "host resources appear only when the host has them" do
      with_host(%{"SSH_AUTH_SOCK" => "/run/ssh.sock"}, fn ->
        System.delete_env("GPG_TTY")
        pairs = Env.compose(%{}, [])

        assert get(pairs, "SSH_AUTH_SOCK") == "/run/ssh.sock"
        assert get(pairs, "GPG_TTY") == nil
      end)
    end

    test "layers stack, later wins" do
      pairs =
        Env.compose(%{
          env_defaults: %{"GIT_EDITOR" => "from-defaults", "SHARED" => "defaults"},
          env: %{"WS" => "workspace", "SHARED" => "workspace"}
        })

      assert get(pairs, "GIT_EDITOR") == "from-defaults"
      assert get(pairs, "WS") == "workspace"
      assert get(pairs, "SHARED") == "workspace"
    end

    test "call overrides win over every layer" do
      pairs =
        Env.compose(%{env: %{"GIT_EDITOR" => "workspace"}}, GIT_EDITOR: "override")

      assert get(pairs, "GIT_EDITOR") == "override"
    end

    test "the result is sorted, so two runs are comparable" do
      pairs = Env.compose(%{env: %{"ZZ" => "1", "AA" => "2"}})
      assert pairs == Enum.sort(pairs)
    end
  end

  describe "from_layers/1" do
    test "project layers cannot widen the environment" do
      layers = [
        %{"sandbox" => %{"env" => %{"FROM_SHIPPED" => "shipped"}}},
        %{"sandbox" => %{"env" => %{"FROM_GLOBAL" => "global"}}},
        %{"sandbox" => %{"env" => %{"FROM_PROJECT" => "project"}}}
      ]

      env = Env.from_layers(layers)

      assert env["FROM_SHIPPED"] == "shipped"
      assert env["FROM_GLOBAL"] == "global"
      refute Map.has_key?(env, "FROM_PROJECT")
    end

    test "the global layer wins over the shipped one" do
      layers = [
        %{"sandbox" => %{"env" => %{"KEY" => "shipped"}}},
        %{"sandbox" => %{"env" => %{"KEY" => "global"}}}
      ]

      assert Env.from_layers(layers)["KEY"] == "global"
    end

    test "a fact may be named, and is expanded" do
      with_host(%{"HOME" => "/home/tester", "TZ" => "Europe/Berlin"}, fn ->
        env =
          Env.from_layers([
            %{
              "sandbox" => %{
                "env" => %{
                  "LOCALE_ECHO" => "${LANG}",
                  "TZ" => "${TZ}",
                  "BIN" => "~/bin"
                }
              }
            }
          ])

        assert env["LOCALE_ECHO"] == System.get_env("LANG")
        assert env["TZ"] == "Europe/Berlin"
        assert env["BIN"] == "/home/tester/bin"
      end)
    end

    test "an unknown name is an error, never an empty value" do
      assert_raise ArgumentError, ~r/NOT_A_FACT/, fn ->
        Env.from_layers([%{"sandbox" => %{"env" => %{"FOO" => "${NOT_A_FACT}"}}}])
      end
    end

    test "a known name the host does not set drops the entry" do
      with_host(%{}, fn ->
        System.delete_env("TZ")

        env = Env.from_layers([%{"sandbox" => %{"env" => %{"TZ" => "${TZ}"}}}])

        refute Map.has_key?(env, "TZ")
      end)
    end

    test "a sandbox section without env resolves to no defaults" do
      assert Env.from_layers([%{"sandbox" => %{"rw" => ["~/.cache"]}}]) == %{}
      assert Env.from_layers([]) == %{}
    end
  end

  describe "facts/0" do
    test "an empty host value is treated as unset" do
      with_host(%{"LANGUAGE" => ""}, fn ->
        refute Map.has_key?(Env.facts(), "LANGUAGE")
      end)
    end
  end
end
