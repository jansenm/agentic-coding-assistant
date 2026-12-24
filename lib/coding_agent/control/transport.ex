# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Control.Transport do
  @moduledoc """
  Elixir-node transport helpers for the Control API (phase 02 step 2, ADR 058).

  The service side starts a short-name distribution with a stable name
  (`coding_agent_<user>@localhost` by default) and publishes the actual
  `Node.self()` in a private runtime file under the state dir. Clients start
  a short-lived local node if needed, connect to that node, and can retry
  with `reconnect/1` across a service restart. The default host is
  `localhost` because the service pins EPMD and distribution to loopback;
  the machine hostname may resolve to a non-loopback address where the
  loopback-only EPMD/node cannot be reached.

  Distribution safety is deliberately environment-driven (the systemd unit
  in phase 03 sets loopback interface/EPMD and `HOME` for the shared
  `~/.erlang.cookie`): no cookie is stored in config or in the runtime file.
  """

  alias CodingAgent.Core.Config

  @runtime_filename "control.node"
  @node_regex ~r/^[A-Za-z0-9_.-]+@[A-Za-z0-9_.-]+$/
  @default_host "localhost"

  @doc "Path of the node runtime file (override with `:runtime_path`)."
  @spec runtime_path(keyword()) :: String.t()
  def runtime_path(opts \\ []) do
    Keyword.get(opts, :runtime_path) || Path.join(Config.state_dir(), @runtime_filename)
  end

  @doc "Default service node name: `coding_agent_<user>@localhost`."
  @spec default_node_name(keyword()) :: String.t()
  def default_node_name(opts \\ []) do
    user =
      Keyword.get(opts, :user) || System.get_env("USER") || System.get_env("LOGNAME") || "user"

    host = Keyword.get(opts, :host) || @default_host
    "coding_agent_#{sanitize_name(to_string(user))}@#{host}"
  end

  @doc """
  Starts the service-side node distribution (or reuses an already-live node),
  writes the runtime file with mode 0600 and returns the actual node.
  """
  @spec start(keyword()) :: {:ok, node()} | {:error, term()}
  def start(opts \\ []) when is_list(opts) do
    requested = Keyword.get(opts, :name) || default_node_name(opts)

    with {:ok, node} <- ensure_server_distribution(requested),
         :ok <- write_runtime(runtime_path(opts), node) do
      {:ok, node}
    end
  end

  @doc "Stops the local distribution and removes the runtime file."
  @spec stop(keyword()) :: :ok
  def stop(opts \\ []) when is_list(opts) do
    _ = stop_distribution()
    _ = File.rm(runtime_path(opts))
    :ok
  end

  @doc "Stops a client-side distribution without touching the service runtime file."
  @spec disconnect() :: :ok
  def disconnect do
    stop_distribution()
  end

  @doc "Status of the local distribution and the service runtime file."
  @spec status(keyword()) :: %{
          alive?: boolean(),
          node: node() | nil,
          runtime_path: String.t(),
          runtime_node: node() | nil
        }
  def status(opts \\ []) do
    path = runtime_path(opts)

    runtime_node =
      case read_runtime_node(opts) do
        {:ok, node} -> node
        _ -> nil
      end

    %{
      alive?: Node.alive?(),
      node: if(Node.alive?(), do: Node.self(), else: nil),
      runtime_path: path,
      runtime_node: runtime_node
    }
  end

  @doc "Reads the service node atom from the runtime file."
  @spec read_runtime_node(keyword()) :: {:ok, node()} | {:error, term()}
  def read_runtime_node(opts \\ []) do
    path = runtime_path(opts)

    case File.read(path) do
      {:ok, contents} ->
        name = String.trim(contents)

        if Regex.match?(@node_regex, name),
          do: {:ok, String.to_atom(name)},
          else: {:error, :invalid_runtime_file}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Connects to the node named in the runtime file. Starts a short-lived local
  client node if distribution is not already running.
  """
  @spec connect(keyword()) :: {:ok, node()} | {:error, term()}
  def connect(opts \\ []) when is_list(opts) do
    with {:ok, node} <- read_runtime_node(opts),
         {:ok, _self} <- ensure_client_distribution(opts) do
      if connect_to(node) do
        {:ok, node}
      else
        {:error, {:unreachable, node}}
      end
    end
  end

  @doc """
  Retries `connect/1` until the service node is reachable or `:timeout`
  (default 5 s; `:interval` default 100 ms) elapses. Each attempt re-reads
  the runtime file, so a restarted service that rewrites it is picked up.
  """
  @spec reconnect(keyword()) :: {:ok, node()} | {:error, {:timeout, term()}}
  def reconnect(opts \\ []) when is_list(opts) do
    timeout = Keyword.get(opts, :timeout, 5_000)
    interval = Keyword.get(opts, :interval, 100)
    deadline = System.monotonic_time(:millisecond) + timeout
    do_reconnect(opts, interval, deadline)
  end

  # -- Internals --------------------------------------------------------------

  defp do_reconnect(opts, interval, deadline) do
    case connect(opts) do
      {:ok, node} ->
        {:ok, node}

      {:error, reason} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:timeout, reason}}
        else
          Process.sleep(interval)
          do_reconnect(opts, interval, deadline)
        end
    end
  end

  defp ensure_server_distribution(requested) do
    if Node.alive?() do
      {:ok, Node.self()}
    else
      start_distribution(node_atom(requested))
    end
  end

  defp ensure_client_distribution(opts) do
    if Node.alive?() do
      {:ok, Node.self()}
    else
      user =
        opts
        |> Keyword.get(:user)
        |> Kernel.||(System.get_env("USER") || System.get_env("LOGNAME") || "user")

      host = Keyword.get(opts, :host) || @default_host

      name =
        "coding_agent_client_#{sanitize_name(to_string(user))}_#{System.unique_integer([:positive])}@#{host}"

      start_distribution(node_atom(name))
    end
  end

  defp start_distribution(node_atom) do
    try do
      case Node.start(node_atom, :shortnames) do
        {:ok, _pid} -> {:ok, Node.self()}
        {:error, reason} -> {:error, reason}
      end
    rescue
      error -> {:error, Exception.message(error)}
    catch
      kind, reason -> {:error, {kind, reason}}
    end
  end

  defp stop_distribution do
    if Node.alive?() do
      try do
        _ = Node.stop()
        :ok
      catch
        _, _ -> :ok
      end
    else
      :ok
    end
  end

  defp connect_to(node) do
    try do
      Node.connect(node) == true
    catch
      _, _ -> false
    end
  end

  defp write_runtime(path, node) do
    dir = Path.dirname(path)
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, Atom.to_string(node) <> "\n"),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, path),
         :ok <- File.chmod(path, 0o600) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        {:error, reason}
    end
  end

  defp node_atom(name) when is_atom(name) do
    string = Atom.to_string(name)
    if String.contains?(string, "@"), do: name, else: node_atom("#{string}@#{@default_host}")
  end

  defp node_atom(name) when is_binary(name) do
    string = if String.contains?(name, "@"), do: name, else: "#{name}@#{@default_host}"
    String.to_atom(string)
  end

  defp sanitize_name(value) do
    sanitized =
      value
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9_]/, "_")
      |> String.slice(0, 32)

    if sanitized == "", do: "user", else: sanitized
  end
end
