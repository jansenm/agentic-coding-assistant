# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Sandbox.Env do
  @moduledoc """
  The environment a confined child process runs with — CONSTRUCTED, not
  inherited.

  The server's own environment is not a template. It is whatever started it:
  a login shell here, a systemd unit there, a release with `RELEASE_*` and
  `ROOTDIR` in the third case, and gitspace's process environment in the
  fourth. Inheriting it means the agent's children behave differently
  depending on where the harness happened to be started, and a child `mix`
  or `elixir` that inherits `RELEASE_*` looks for a bootfile that is not
  there. The layer order below is fixed and the same on every host.

  Layers, later wins:

    0. **Host facts** — `HOME`, `USER`, `LOGNAME`, `SHELL`, `TERM` and the
       locale (`TZ`, `LANG`, `LANGUAGE`, `LC_*`), each only when the host
       has it. `TMPDIR` is `/tmp` (the scratch is bound over it, ADR 022)
       and `PATH` is a literal — a path list is a decision, not something
       to inherit from whoever launched the server. A user who needs
       another directory adds it in `[sandbox].env`.
    1. **`[sandbox].env`** — the user's own defaults, resolved from the
       shipped and global layers only (see `from_layers/1`): the sandbox's
       environment is the same non-elevating schema as `rw`.
    2. **Host resources** — `SSH_AUTH_SOCK`, `GPG_TTY`, `XDG_RUNTIME_DIR`,
       `DBUS_SESSION_BUS_ADDRESS`, each only when set. These name a socket
       or a directory on the host; the child may use it or not.
    3. **Workspace environment** — the resolved Gitspace dotenv and
       `GITSPACE_*` values for the member sandbox.
    4. **Call overrides** — `Exec.agent_env/0` and per-call values.

  ## Facts are not copied variables

  A fact is a value the construction itself defines (`HOME` is a fact
  because layer 0 puts it in the child env), so a `[sandbox].env` value may
  name it: `LANG = "${LANG}"` takes over the host's locale without taking
  over the server's environment, and `~/bin` expands against the `HOME`
  that the child will see. `${…}` resolves only against a fixed vocabulary
  — #{Enum.map_join(~w(HOME USER LOGNAME SHELL TERM TMPDIR PATH TZ LANG LANGUAGE), ", ", &"`#{&1}`")}
  and `LC_*`. An unknown name is an error, never an empty string: a typo
  must not silently produce `FOO=`.

  A *known* name the host does not set drops the entry instead — writing
  `TZ = "${TZ}"` says "take the host's timezone", and on a host without one
  there is nothing to take.

  ## The display, and why it is here after all

  `DISPLAY`, `WAYLAND_DISPLAY`, `XAUTHORITY`, `SSH_ASKPASS` and
  `SSH_ASKPASS_REQUIRE` are passed through when the host has them, because
  they are not about the agent drawing anything: they are how a helper it
  starts can reach the human. `AddKeysToAgent ask` (or a passphrase-protected
  key) makes ssh ask the host agent to load it, and the agent asks through the
  keyring — which needs a display to open its dialog on. Without the name of
  that display the prompt has nowhere to go and the push fails with
  `Permission denied (publickey)` while the key sits right there in
  `~/.ssh/config`. Measured, on this Wayland host: the `~/.ssh/config` reached
  the child and `AddKeysToAgent ask` was in effect, but no dialog appeared.

  A headless host simply has none of these variables, so nothing is passed.

  ## What is deliberately not here

  `EDITOR`/`VISUAL` (the agent must not open an editor; `Exec.agent_env/0`
  neutralizes git's) and `HOST`/`HOSTNAME` (a namespace without
  `--unshare-uts` keeps the host name, so a copied value would only be able
  to lie — a tool asks `hostname`).
  """

  @typedoc "One `NAME=value` pair passed to the child."
  @type pair :: {String.t(), String.t()}

  @typedoc "The profile keys this module reads."
  @type profile :: %{
          optional(:env) => %{String.t() => String.t()} | nil,
          optional(:env_defaults) => %{String.t() => String.t()} | nil
        }

  # Layer 0. A literal PATH: the confined child sees a fixed set of
  # directories wherever the server was started from.
  @path "/usr/local/bin:/usr/bin:/bin"
  @tmpdir "/tmp"

  @host_facts ~w(HOME USER LOGNAME SHELL TERM TZ LANG LANGUAGE)

  # Layer 2: pointers to host resources, copied only when they are set.
  # `SSH_AUTH_SOCK` and `XDG_RUNTIME_DIR` are where the agent is reached; the
  # display names are what let a helper it starts put a question in front of
  # the human (`AddKeysToAgent ask`, a keyring unlock).
  @resources ~w(SSH_AUTH_SOCK GPG_TTY XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS DISPLAY WAYLAND_DISPLAY XAUTHORITY SSH_ASKPASS SSH_ASKPASS_REQUIRE)

  # The names `${…}` may resolve against (plus any `LC_*`).
  @vocabulary @host_facts ++ ~w(TMPDIR PATH)
  @reference ~r/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/

  @doc """
  The child environment for `profile` plus per-call `overrides`, sorted by
  name.
  """
  @spec compose(profile(), keyword() | map()) :: [pair()]
  def compose(profile, overrides \\ []) do
    facts()
    |> Map.merge(defaults(profile))
    |> Map.merge(resources())
    |> Map.merge(workspace(profile))
    |> Map.merge(pairs(overrides))
    |> Enum.sort()
  end

  @doc """
  Layer 0: the host facts, each only when the host actually has it.

  `PATH` and `TMPDIR` are always present — they are decisions of the
  construction, not values read from the host.
  """
  @spec facts() :: %{String.t() => String.t()}
  def facts do
    %{"PATH" => @path, "TMPDIR" => @tmpdir}
    |> Map.merge(present(Map.take(System.get_env(), @host_facts)))
    |> Map.merge(present(locale()))
  end

  @doc """
  Layer 2: the host resources the child may use, each only when set.
  """
  @spec resources() :: %{String.t() => String.t()}
  def resources do
    System.get_env() |> Map.take(@resources) |> present()
  end

  @doc """
  Resolves layer 1 from the config layers (weakest first, as returned by
  `UserConfig.layers/2`).

  Only the shipped and global layers are read. Every layer after them is a
  project layer, and a checked-out repository must not be able to widen the
  environment its own sandbox runs with — the same non-elevation rule as
  `CodingAgent.Core.Sandbox.Mounts`'s `rw`.

  Values are expanded here, at the config boundary, so a bad entry fails the
  start rather than a tool call: `~` and `${NAME}` are resolved against the
  facts of layer 0, and an unknown `${NAME}` raises.
  """
  @spec from_layers([map()]) :: %{String.t() => String.t()}
  def from_layers(layers) when is_list(layers) do
    shipped = section_env(Enum.at(layers, 0, %{}))
    global = section_env(Enum.at(layers, 1, %{}))
    env = Map.merge(shipped, global)
    facts = facts()

    Enum.reduce(env, %{}, fn {key, value}, acc ->
      case resolve(key, value, facts) do
        nil -> acc
        resolved -> Map.put(acc, key, resolved)
      end
    end)
  end

  defp section_env(layer) do
    case Map.get(layer, "sandbox", %{}) do
      %{"env" => env} when is_map(env) -> env
      _ -> %{}
    end
  end

  # `nil` means "this host has no value for a name the entry asks for".
  defp resolve(_key, value, _facts) when not is_binary(value), do: nil

  defp resolve(key, value, facts) do
    with {:ok, expanded} <- expand_vars(value, key, facts),
         resolved when resolved != "" <- expand_home(expanded, facts) do
      resolved
    else
      _ -> nil
    end
  end

  # A `[sandbox].env` value may only name a fact the child will actually
  # have. An unknown name raises (a typo must not silently produce `FOO=`);
  # a known name this host does not set drops the whole entry, so
  # `TZ = "${TZ}"` on a host without TZ means "nothing to take".
  defp expand_vars(value, key, facts) do
    names = value |> referenced() |> Enum.uniq()

    case Enum.reject(names, &known_fact?/1) do
      [] ->
        if Enum.all?(names, &Map.has_key?(facts, &1)) do
          {:ok, Regex.replace(@reference, value, fn _, name -> Map.fetch!(facts, name) end)}
        else
          :missing
        end

      [unknown | _] ->
        raise ArgumentError,
              "invalid [sandbox].env entry #{key}: #{inspect(unknown)} is not a known " <>
                "variable (use #{Enum.join(@vocabulary, ", ")}, or LC_*)"
    end
  end

  defp referenced(value) do
    @reference
    |> Regex.scan(value, capture: :all_but_first)
    |> List.flatten()
  end

  defp expand_home("~", facts), do: Map.get(facts, "HOME", "~")

  defp expand_home("~/" <> rest, facts) do
    case Map.get(facts, "HOME") do
      nil -> "~/" <> rest
      home -> home <> "/" <> rest
    end
  end

  defp expand_home(value, _facts), do: value

  defp known_fact?(name) do
    name in @vocabulary or String.starts_with?(name, "LC_")
  end

  defp locale do
    System.get_env()
    |> Enum.filter(fn {key, _value} -> String.starts_with?(key, "LC_") end)
    |> Map.new()
  end

  # An empty value is a set-but-empty variable in the parent, which means
  # "not configured here" for every name in this module.
  defp present(env) do
    env
    |> Enum.filter(fn {_key, value} -> is_binary(value) and value != "" end)
    |> Map.new()
  end

  defp defaults(profile), do: map(Map.get(profile, :env_defaults))

  defp workspace(profile), do: map(Map.get(profile, :env))

  defp map(%{} = env) do
    env
    |> Enum.filter(fn {key, value} -> is_binary(key) and is_binary(value) end)
    |> Map.new()
  end

  defp map(_), do: %{}

  defp pairs(overrides) do
    overrides
    |> List.wrap()
    |> Enum.flat_map(fn
      {key, value} when is_binary(key) and is_binary(value) -> [{key, value}]
      {key, value} when is_atom(key) and is_binary(value) -> [{Atom.to_string(key), value}]
      _ -> []
    end)
    |> Map.new()
  end
end
