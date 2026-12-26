# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Sandbox.Network.Trust do
  @moduledoc """
  Machine-local permission for one repository to use the network.

  `[sandbox] network = "full"` may only come from the shipped and global
  config layers (`CodingAgent.Core.Sandbox.Network`), so a checked-out
  repository cannot give itself the network. But a repository is the one
  place that KNOWS it needs the network — a Maven build whose integration
  tests reach external services, a Playwright run against a deployed
  instance. It therefore states the wish in its own
  `.coding-agent/config.toml`, and the human answers it ONCE:

      [sandbox]
      network = "full"        # a REQUEST; no effect on its own

  The answer is recorded here, keyed by the repository's IDENTITY
  (`Sandbox.remote_key`, e.g. `github.com/jansenm/gitspace`) — never by
  workspace, topic or checkout path. A topic fork creates new checkouts of
  the SAME repositories, so one grant holds in every topic, branch and
  worktree of that repository, and nothing has to be copied at fork time.

  The file is machine-local and never part of a project:

      ~/.local/share/coding-agent/network-trust.json

  `0600`, because it records what the human allowed — like gitspace's
  `trust.json` for hooks (`Gitspace.Trust`), which this mirrors
  deliberately: one shape for "the human allowed this on this machine".
  """

  alias CodingAgent.Core.UserConfig

  @schema_version 1
  @filename "network-trust.json"

  @type entry :: %{String.t() => String.t()}

  @doc "The trust file for this machine."
  @spec path() :: String.t()
  def path, do: Path.join(UserConfig.data_dir(), @filename)

  @doc """
  The key a grant is recorded under: the repository's identity.

  A legacy single-directory root has no identity, so it is keyed by its
  path in a separate field — a made-up identity would collide across
  unrelated checkouts, and a path key must never be mistaken for a remote.
  """
  @spec key(map() | nil) :: %{String.t() => String.t()}
  def key(%{} = sandbox) do
    key_for(Map.get(sandbox, :remote_key), Map.get(sandbox, :root))
  end

  def key(_), do: %{}

  defp key_for(remote_key, _root) when is_binary(remote_key) and remote_key != "",
    do: %{"repo" => remote_key}

  defp key_for(_remote_key, root) when is_binary(root) and root != "",
    do: %{"path" => Path.expand(root)}

  defp key_for(_remote_key, _root), do: %{}

  @doc "Every recorded grant, oldest first."
  @spec entries() :: [entry()]
  def entries do
    case File.read(path()) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"grants" => grants}} when is_list(grants) -> grants
          _ -> []
        end

      {:error, _} ->
        []
    end
  end

  @doc "Whether this machine allows the sandbox's repository to use the network."
  @spec granted?(map() | nil) :: boolean()
  def granted?(sandbox), do: grant_for(sandbox) != nil

  @doc "The recorded grant for a sandbox, or `nil`."
  @spec grant_for(map() | nil) :: entry() | nil
  def grant_for(sandbox) do
    key = key(sandbox)
    Enum.find(entries(), &matches?(&1, key))
  end

  @doc """
  Records the human's permission for this repository.

  Idempotent: an existing grant is replaced (so `allowed_at` moves), never
  duplicated.
  """
  @spec allow(map() | nil) :: :ok | {:error, term()}
  def allow(sandbox) do
    case key(sandbox) do
      empty when map_size(empty) == 0 ->
        {:error, :no_repository_identity}

      key ->
        grant =
          Map.merge(key, %{
            "grant" => "network",
            "allowed_at" => DateTime.utc_now() |> DateTime.to_iso8601()
          })

        save(entries() |> Enum.reject(&matches?(&1, key)) |> Kernel.++([grant]))
    end
  end

  @doc "Removes the grant for this repository (or for `key` when given)."
  @spec revoke(map() | String.t()) :: :ok | {:error, term()}
  def revoke(%{} = sandbox), do: save(Enum.reject(entries(), &matches?(&1, key(sandbox))))

  def revoke(key) when is_binary(key) do
    keys = [%{"repo" => key}, %{"path" => Path.expand(key)}]
    save(Enum.reject(entries(), fn entry -> Enum.any?(keys, &matches?(entry, &1)) end))
  end

  defp matches?(_entry, key) when map_size(key) == 0, do: false

  defp matches?(entry, key),
    do: Enum.all?(key, fn {field, value} -> Map.get(entry, field) == value end)

  defp save(entries) do
    body = %{"schema_version" => @schema_version, "grants" => entries}
    file = path()

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- atomic_write(file, Jason.encode!(body, pretty: true) <> "\n") do
      :ok
    end
  end

  # Rename, so a crash mid-write cannot leave a half-written permission file
  # that reads as "no grants".
  defp atomic_write(file, content) do
    tmp = file <> ".tmp"

    with :ok <- File.write(tmp, content, [:sync]),
         :ok <- File.chmod(tmp, 0o600) do
      File.rename(tmp, file)
    end
  end
end
