# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace do
  @moduledoc """
  The workspace half of the session context model (ADR 049/050).

  A workspace is the visible unit of work: a Gitspace workspace (project +
  topic, root, marker path, labels, description, manifest members) or the
  single-directory fallback used when no Gitspace manifest was supplied.
  It is **not** a git checkout; the checkouts are `Workspace.Sandbox`
  entries inside a `Binding`.

  `from_root/1` is the single-sandbox compatibility fallback: it turns the
  directory a session was started in into a workspace with that root.
  `Core.Workspace.Manifest` consumes the Gitspace manifest JSON and
  `Core.Workspace.Resolver` resolves manifest/env/fallback at the host edge;
  the rest of the core reads the workspace root through `root/1`.
  """

  alias CodingAgent.Core.Workspace.Sandbox

  @typedoc """
  Anything that identifies a workspace context: a workspace, a member
  sandbox, a binding, a map carrying a `:root`, a legacy path, or nil
  (globals only).
  """
  @type context :: t() | Sandbox.t() | %{root: String.t() | nil} | String.t() | nil

  @typedoc "Workspace metadata from the manifest or the single-directory fallback."
  @type t :: %__MODULE__{
          name: String.t() | nil,
          project: String.t() | nil,
          topic: String.t() | nil,
          root: String.t() | nil,
          marker_path: String.t() | nil,
          labels: [String.t()],
          description: String.t() | nil,
          members: [map()],
          shape: [map()],
          manifest_hash: String.t() | nil,
          gitspace?: boolean(),
          env_source: :manifest | :env | :fallback | nil
        }

  defstruct name: nil,
            project: nil,
            topic: nil,
            root: nil,
            marker_path: nil,
            labels: [],
            description: nil,
            members: [],
            shape: [],
            manifest_hash: nil,
            gitspace?: false,
            env_source: nil

  @doc "Builds a workspace from keyword/map options."
  @spec new(keyword() | map()) :: t()
  def new(opts) do
    opts = Map.new(opts)

    %__MODULE__{
      name: Map.get(opts, :name),
      project: Map.get(opts, :project),
      topic: Map.get(opts, :topic),
      root: expand_root(Map.get(opts, :root)),
      marker_path: expand_path(Map.get(opts, :marker_path)),
      labels: List.wrap(Map.get(opts, :labels)),
      description: Map.get(opts, :description),
      members: List.wrap(Map.get(opts, :members)),
      shape: List.wrap(Map.get(opts, :shape)),
      manifest_hash: Map.get(opts, :manifest_hash),
      gitspace?:
        Map.get(opts, :gitspace?, false) == true or is_binary(Map.get(opts, :manifest_hash)),
      env_source: Map.get(opts, :env_source)
    }
  end

  @doc """
  The single-directory fallback workspace: a root, its basename as the name,
  and a marker path only when a `.gitspace.json` actually exists there. No
  marker parsing happens here — `Core.Workspace.Manifest` consumes the
  host-supplied Gitspace manifest JSON.
  """
  @spec from_root(String.t() | nil) :: t()
  def from_root(nil), do: %__MODULE__{}

  def from_root(root) when is_binary(root) do
    root = Path.expand(root)
    marker = Path.join(root, ".gitspace.json")

    %__MODULE__{
      name: basename(root),
      root: root,
      marker_path: if(File.regular?(marker), do: marker, else: nil)
    }
  end

  @doc """
  Resolves the filesystem root of a workspace context.

  Accepts a workspace, a sandbox, a binding, a map with `:root`, or a legacy
  path string. This is the single compatibility bridge for the existing
  config/memory/prompt/gate functions: a path is still accepted while every
  caller with a context passes the structured value.
  """
  @spec root(context()) :: String.t() | nil
  def root(%__MODULE__{root: root}), do: expand_root(root)
  def root(%Sandbox{root: root}), do: expand_root(root)

  # Avoid a compile-time struct dependency on Core.Binding (Binding embeds
  # Workspace); the binding clause only matches its struct tag.
  def root(%{__struct__: binding, root: root}) when binding == CodingAgent.Core.Binding,
    do: expand_root(root)

  def root(%{root: root}), do: expand_root(root)
  def root(root) when is_binary(root), do: Path.expand(root)
  def root(nil), do: nil

  @doc "Like `root/1`, but a missing root resolves to the current directory."
  @spec root!(context()) :: String.t()
  def root!(context), do: root(context) || File.cwd!()

  @doc """
  Derives the deterministic workspace shape from member maps.

  Gitspace emits the canonical shape in its manifest; this helper lets the
  creation-result and inventory-member fallbacks build the same shape when
  that manifest command is unavailable. Shape keys match the manifest
  contract (string keys).
  """
  @spec shape_from_members([map()]) :: [map()]
  def shape_from_members(members) when is_list(members) do
    members
    |> Enum.map(fn member ->
      get = fn key -> Map.get(member, key) || Map.get(member, Atom.to_string(key)) end
      ownership = get.(:ownership) || "owned"
      path = get.(:path)
      rel_path = get.(:rel_path)

      location =
        cond do
          ownership == "owned" and is_binary(rel_path) and rel_path != "" ->
            rel_path

          is_binary(path) and path != "" and ownership == "owned" ->
            Path.expand(path)

          is_binary(path) and path != "" ->
            Path.expand(path)

          true ->
            nil
        end

      %{
        "name" => get.(:name) || get.(:repo),
        "repo_identity" => get.(:remote_key) || get.(:remote) || get.(:repo) || get.(:name),
        "ownership" => ownership,
        "role" => get.(:role),
        "location" => location
      }
    end)
    |> Enum.sort_by(fn member ->
      {
        member["name"] || "",
        member["repo_identity"] || "",
        member["ownership"] || "",
        member["role"] || "",
        member["location"] || ""
      }
    end)
  end

  @doc """
  Builds a workspace and its sandboxes from a Gitspace manifest map/envelope
  (delegates to `Core.Workspace.Manifest`).
  """
  @spec from_manifest(map()) ::
          {:ok, %{workspace: t(), sandboxes: [Sandbox.t()]}} | {:error, map()}
  def from_manifest(manifest), do: CodingAgent.Core.Workspace.Manifest.from_map(manifest)

  @doc """
  Resolves the session's workspace context from an explicit manifest, the
  `GITSPACE_*` environment or the single-directory fallback.
  """
  @spec detect(keyword()) :: {:ok, map()} | {:error, term()}
  def detect(opts \\ []), do: CodingAgent.Core.Workspace.Resolver.resolve(opts)

  @doc """
  The distinct roots of a workspace context plus optional sandbox/list:
  workspace root first, then each sandbox root in order. Used by the config,
  definitions and memory layers to avoid reading the same directory twice.
  """
  @spec roots(context(), context() | [context()]) :: [String.t()]
  def roots(context, sandboxes \\ []) do
    [context | List.wrap(sandboxes)]
    |> Enum.map(&root/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc "Heals a persisted/map shape into a workspace struct (defaults filled)."
  @spec from_map(t() | map() | nil) :: t()
  def from_map(nil), do: %__MODULE__{}

  def from_map(%__MODULE__{} = workspace) do
    workspace
    |> Map.from_struct()
    |> Map.take(Map.keys(%__MODULE__{}))
    |> new()
  end

  def from_map(workspace) when is_map(workspace) do
    workspace
    |> Map.take(Map.keys(%__MODULE__{}) -- [:__struct__])
    |> Map.new(fn {key, value} -> {key, value} end)
    |> new()
  end

  defp expand_root(nil), do: nil
  defp expand_root(root) when is_binary(root), do: Path.expand(root)
  defp expand_root(root), do: root

  defp expand_path(nil), do: nil
  defp expand_path(path) when is_binary(path), do: Path.expand(path)
  defp expand_path(path), do: path

  defp basename(root) do
    case Path.basename(root) do
      "" -> root
      name -> name
    end
  end
end
