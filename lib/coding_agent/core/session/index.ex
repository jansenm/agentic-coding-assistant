# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.Index do
  @moduledoc """
  Read-side session index records (phase 02 step 1, ADR 057).

  `Core.Session.Store` maintains these rows as columns/tables alongside the
  durable session state so listings, filters and the future Control API can
  answer without decoding state BLOBs (ADR 020 R9). The state remains the
  source of truth; the index is rebuilt atomically on every `Store.save/1`.
  """

  defmodule Summary do
    @moduledoc "One indexed session row for listings and filtering."
    @enforce_keys [:id, :saved_at, :status]
    @type status :: :idle | :running | :interrupted | :error

    @type t :: %__MODULE__{
            id: String.t(),
            saved_at: DateTime.t(),
            model: String.t() | nil,
            status: status(),
            workspace_root: String.t() | nil,
            workspace_name: String.t() | nil,
            project: String.t() | nil,
            binding_id: String.t() | nil,
            size: non_neg_integer(),
            title: String.t() | nil,
            agent: String.t() | nil,
            parent_session_id: String.t() | nil,
            lineage_kind: :root | :fork | :handoff | nil,
            forked_workspace: String.t() | nil,
            handoff_id: String.t() | nil,
            handoff_source_workspace: String.t() | nil,
            handoff_source_project: String.t() | nil,
            binding_count: non_neg_integer(),
            sandbox_count: non_neg_integer(),
            checkpoint_count: non_neg_integer()
          }

    defstruct [
      :id,
      :saved_at,
      :model,
      :status,
      :workspace_root,
      :workspace_name,
      :project,
      :binding_id,
      :size,
      :title,
      :agent,
      :parent_session_id,
      :lineage_kind,
      :forked_workspace,
      :handoff_id,
      :handoff_source_workspace,
      :handoff_source_project,
      binding_count: 0,
      sandbox_count: 0,
      checkpoint_count: 0
    ]
  end

  defmodule Binding do
    @moduledoc "One indexed binding of a session (current and historical)."

    @type t :: %__MODULE__{
            binding_id: String.t(),
            workspace_name: String.t() | nil,
            project: String.t() | nil,
            root: String.t() | nil,
            manifest_hash: String.t() | nil,
            current?: boolean(),
            open?: boolean(),
            created_at: DateTime.t() | nil,
            closed_at: DateTime.t() | nil,
            reason: String.t() | nil,
            sandbox_count: non_neg_integer(),
            sandboxes: [CodingAgent.Core.Session.Index.Sandbox.t()]
          }

    defstruct [
      :binding_id,
      :workspace_name,
      :project,
      :root,
      :manifest_hash,
      :created_at,
      :closed_at,
      :reason,
      sandbox_count: 0,
      sandboxes: [],
      current?: false,
      open?: true
    ]
  end

  defmodule Sandbox do
    @moduledoc "One indexed sandbox inside a session binding."

    @type t :: %__MODULE__{
            sandbox_id: String.t(),
            repo: String.t() | nil,
            member: String.t() | nil,
            name: String.t() | nil,
            root: String.t() | nil,
            ownership: String.t() | nil,
            role: String.t() | nil,
            branch: String.t() | nil,
            ref: String.t() | nil,
            head_sha: String.t() | nil,
            checkpoint_count: non_neg_integer(),
            checkpoints: [CodingAgent.Core.Session.Index.Checkpoint.t()]
          }

    defstruct [
      :sandbox_id,
      :repo,
      :member,
      :name,
      :root,
      :ownership,
      :role,
      :branch,
      :ref,
      :head_sha,
      checkpoint_count: 0,
      checkpoints: []
    ]
  end

  defmodule Checkpoint do
    @moduledoc "One indexed checkpoint row for a sandbox."

    @type t :: %__MODULE__{
            seq: non_neg_integer(),
            ref: String.t() | nil,
            commit: String.t() | nil,
            tree: String.t() | nil,
            staged_tree: String.t() | nil,
            at: integer() | nil
          }

    defstruct [:seq, :ref, :commit, :tree, :staged_tree, :at]
  end

  defmodule WorkspaceRef do
    @moduledoc "A workspace observed in the session index (bindings history)."

    @type t :: %__MODULE__{
            project: String.t() | nil,
            workspace_name: String.t() | nil,
            root: String.t() | nil
          }

    defstruct [:project, :workspace_name, :root]
  end

  defmodule Detail do
    @moduledoc "The indexed summary plus binding/sandbox/checkpoint history."

    @type t :: %__MODULE__{
            summary: CodingAgent.Core.Session.Index.Summary.t(),
            bindings: [CodingAgent.Core.Session.Index.Binding.t()]
          }

    defstruct [:summary, bindings: []]
  end

  @doc "The active binding id in a State, using the same rule as State.active_binding/1."
  @spec active_binding_id(CodingAgent.Core.Session.State.t()) :: String.t() | nil
  def active_binding_id(%CodingAgent.Core.Session.State{} = state) do
    case CodingAgent.Core.Session.State.active_binding(state) do
      %{id: id} -> id
      _ -> nil
    end
  end
end
