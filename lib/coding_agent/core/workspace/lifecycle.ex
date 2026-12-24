# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Lifecycle do
  @moduledoc """
  Host-facing workspace lifecycle hooks (ADR 054/055).

  Coding Agent does not own the Gitspace workspace lifecycle and never
  touches the Gitspace index. When the host/orchestrator deletes a Gitspace
  workspace (for example after `gitspace workspace rm`), it calls
  `purge_deleted/1` with that workspace root so Coding Agent's own store
  drops the sessions, display/message rows, scratch, checkpoints and handoff
  artifacts bound to the deleted workspace. This is the production hook the
  integration contract names; it is intentionally separate from the
  periodic reaper, which covers out-of-band deletions (`rm -rf`) after the
  grace period.
  """

  alias CodingAgent.Core.{Handoff, Session}
  alias CodingAgent.Core.Session.Store
  alias CodingAgent.Core.Workspace

  @doc """
  Immediately purges all Coding Agent state for a deleted workspace root.

  Live sessions attached to the workspace are stopped first; each session is
  then deleted through `Store.delete/1` (which cascades messages, display,
  scratch, checkpoint refs and handoffs referencing that session). Finally
  `Handoff.delete_for_workspace/1` removes artifacts whose recorded source
  or delivered-target root is the workspace, including artifacts whose
  sessions were already gone. The missing-workspace tracking entry is
  cleared too.
  """
  @spec purge_deleted(Workspace.context()) ::
          {:ok, %{sessions: non_neg_integer(), handoffs: non_neg_integer()}}
          | {:error, term()}
  def purge_deleted(workspace) do
    case Workspace.root(workspace) do
      root when is_binary(root) and root != "" ->
        root = Path.expand(root)
        handoff_ids_before = MapSet.new(Store.list_handoffs(), & &1.id)
        sessions = Store.list_in(root)

        Enum.each(sessions, fn summary ->
          Session.stop(summary.id)
          Store.delete(summary.id)
        end)

        result = Handoff.delete_for_workspace(root)
        _ = Store.clear_missing_workspace(root)

        handoff_ids_after = MapSet.new(Store.list_handoffs(), & &1.id)

        case result do
          :ok ->
            {:ok,
             %{
               sessions: length(sessions),
               handoffs: MapSet.size(MapSet.difference(handoff_ids_before, handoff_ids_after))
             }}

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, :invalid_workspace}
    end
  end
end
