# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Binding do
  @moduledoc """
  A session's binding to a workspace and its sandbox list (ADR 049/050).

  A binding is immutable history: a new binding is created when a session
  starts or moves; the previous one is kept with `closed_at`/`reason`.
  `CodingAgent.Core.Session` stores the binding list and current id; Move
  (step 4) archives the old entry and appends the target binding, while Fork
  starts a new session with one fresh binding.
  """

  alias CodingAgent.Core.ID
  alias CodingAgent.Core.Workspace
  alias CodingAgent.Core.Workspace.Sandbox

  @typedoc "A session's workspace + sandbox binding."
  @type t :: %__MODULE__{
          id: String.t() | nil,
          workspace_name: String.t() | nil,
          project: String.t() | nil,
          root: String.t() | nil,
          manifest_hash: String.t() | nil,
          workspace: Workspace.t() | nil,
          sandboxes: [Sandbox.t()],
          created_at: DateTime.t() | nil,
          closed_at: DateTime.t() | nil,
          reason: term()
        }

  defstruct id: nil,
            workspace_name: nil,
            project: nil,
            root: nil,
            manifest_hash: nil,
            workspace: nil,
            sandboxes: [],
            created_at: nil,
            closed_at: nil,
            reason: nil

  @doc """
  Creates a binding for `workspace` and `sandboxes`.

  Options: `:id` (defaults to a fresh `binding-…` id), `:created_at`,
  `:closed_at`, `:reason`.
  """
  @spec new(Workspace.t(), [Sandbox.t()], keyword()) :: t()
  def new(%Workspace{} = workspace, sandboxes, opts \\ []) when is_list(sandboxes) do
    %__MODULE__{
      id: Keyword.get(opts, :id) || ID.new("binding"),
      workspace_name: workspace.name,
      project: workspace.project,
      root: Workspace.root(workspace),
      manifest_hash: workspace.manifest_hash,
      workspace: workspace,
      sandboxes: Enum.map(sandboxes, &Sandbox.from_map/1),
      created_at: Keyword.get(opts, :created_at) || DateTime.utc_now(),
      closed_at: Keyword.get(opts, :closed_at),
      reason: Keyword.get(opts, :reason)
    }
  end

  @doc """
  The single-sandbox compatibility binding for a legacy session root.

  The workspace and the one sandbox share the same root; `checkpoints` and
  `scratch` are forwarded to the sandbox so a lazily migrated session keeps
  its checkpoint stack in the new structure.
  """
  @spec for_root(String.t(), keyword()) :: t()
  def for_root(root, opts \\ []) when is_binary(root) do
    workspace = Workspace.from_root(root)

    sandbox_opts =
      opts
      |> Keyword.take([
        :repo,
        :member,
        :name,
        :ownership,
        :role,
        :branch,
        :ref,
        :base,
        :head_sha,
        :git_dir,
        :git_common_dir,
        :profile,
        :policy,
        :base_policy,
        :scratch,
        :checkpoints
      ])
      |> maybe_default_sandbox_id(opts)

    sandbox = Sandbox.from_root(root, sandbox_opts)

    new(workspace, [sandbox],
      id: Keyword.get(opts, :id),
      created_at: Keyword.get(opts, :created_at),
      closed_at: Keyword.get(opts, :closed_at),
      reason: Keyword.get(opts, :reason)
    )
  end

  # `for_root/2` uses `id:` for the BINDING id; the sandbox gets its own
  # `sandbox_id:` option (or the from_root default "local").
  defp maybe_default_sandbox_id(sandbox_opts, opts) do
    case Keyword.get(opts, :sandbox_id) do
      nil -> sandbox_opts
      id -> Keyword.put(sandbox_opts, :id, id)
    end
  end

  @doc """
  The active binding in a list: `current_id`, else the newest open one.

  Bindings that are already structs are used as-is: healing happens at the
  persistence boundary (`State.restore/1` / `State.new/1`), not on every
  hot-path lookup.
  """
  @spec active([t()], String.t() | nil) :: t() | nil
  def active(bindings, current_id \\ nil) when is_list(bindings) do
    bindings =
      if Enum.all?(bindings, &match?(%__MODULE__{}, &1)) do
        bindings
      else
        Enum.map(bindings, &from_map/1)
      end

    Enum.find(bindings, &(&1.id == current_id)) ||
      bindings |> Enum.reverse() |> Enum.find(&is_nil(&1.closed_at)) ||
      List.last(bindings)
  end

  @doc "The first (single-sandbox bridge) or named sandbox of a binding."
  @spec sandbox(t() | nil, String.t() | nil) :: Sandbox.t() | nil
  def sandbox(binding, id \\ nil)

  def sandbox(nil, _id), do: nil

  def sandbox(%__MODULE__{} = binding, nil), do: List.first(binding.sandboxes)

  def sandbox(%__MODULE__{} = binding, id) do
    Enum.find(binding.sandboxes, &Sandbox.matches_repo?(&1, id))
  end

  @doc "The workspace root of a binding."
  @spec root(t() | nil) :: String.t() | nil
  def root(nil), do: nil
  def root(%__MODULE__{root: root}) when is_binary(root), do: root
  def root(%__MODULE__{workspace: %Workspace{} = workspace}), do: Workspace.root(workspace)
  def root(%__MODULE__{}), do: nil

  @doc "The active sandbox root, falling back to the workspace root."
  @spec sandbox_root(t() | nil, String.t() | nil) :: String.t() | nil
  def sandbox_root(binding, sandbox_id \\ nil) do
    case sandbox(binding, sandbox_id) do
      %Sandbox{} = sandbox ->
        Sandbox.root(sandbox) || root(binding)

      _ ->
        root(binding)
    end
  end

  @doc "Heals a persisted/map shape into a binding struct (defaults filled)."
  @spec from_map(t() | map() | nil) :: t()
  def from_map(nil), do: %__MODULE__{}

  def from_map(%__MODULE__{} = binding) do
    binding
    |> Map.from_struct()
    |> heal_binding()
  end

  def from_map(binding) when is_map(binding), do: heal_binding(binding)

  defp heal_binding(map) do
    workspace = Workspace.from_map(Map.get(map, :workspace))
    sandboxes = map |> Map.get(:sandboxes, []) |> List.wrap() |> Enum.map(&Sandbox.from_map/1)

    %__MODULE__{
      id: Map.get(map, :id),
      workspace_name: Map.get(map, :workspace_name) || workspace.name,
      project: Map.get(map, :project) || workspace.project,
      root: Map.get(map, :root) || Workspace.root(workspace),
      manifest_hash: Map.get(map, :manifest_hash) || workspace.manifest_hash,
      workspace: workspace,
      sandboxes: sandboxes,
      created_at: Map.get(map, :created_at),
      closed_at: Map.get(map, :closed_at),
      reason: Map.get(map, :reason)
    }
  end
end
