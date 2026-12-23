# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Reaper do
  @moduledoc """
  Reconciles store rows against workspaces that no longer exist on disk
  (phase 04 step 5 follow-up, ADR 055).

  A workspace can disappear without any lifecycle notification — most
  commonly via `rm -rf`. On startup and periodically, this pass:

    * deletes persisted sessions whose active workspace root is missing
      (skipping live sessions; `Store.delete/1` cascades to messages,
      display, handoffs, scratch and checkpoint refs);
    * deletes handoff artifacts whose source or delivered target workspace
      root is missing (skipping artifacts related to a live session, and
      falling back to session workspace roots for older rows).

  The check is deliberately path-existence based: a non-existent workspace
  root is treated as deleted. It is fail-safe for unreadable stores
  (nothing is deleted when no rows can be listed).
  """

  alias CodingAgent.Core.Session.Store

  @interval_ms 30 * 60 * 1000
  @initial_delay_ms 2_000

  @doc "How often the reaper scans, in milliseconds; `:never` disables the timer."
  @spec interval_ms() :: pos_integer() | :never
  def interval_ms, do: Keyword.get(config(), :interval_ms, @interval_ms)

  @doc "Delay before the startup scan, in milliseconds; `:never` disables it."
  @spec initial_delay_ms() :: non_neg_integer() | :never
  def initial_delay_ms, do: Keyword.get(config(), :initial_delay_ms, @initial_delay_ms)

  @doc """
  Runs one reconciliation pass. Options (primarily for tests):

    * `:exists?` — `fn root -> boolean` (default `File.dir?/1`);
    * `:live?` — `fn session_id -> boolean` (default Registry lookup).

  Returns `%{sessions: deleted_session_count, handoffs: deleted_handoff_count}`.
  """
  @spec run(keyword()) :: %{sessions: non_neg_integer(), handoffs: non_neg_integer()}
  def run(opts \\ []) do
    exists? = Keyword.get(opts, :exists?, &File.dir?/1)
    live? = Keyword.get(opts, :live?, &live_session?/1)

    session_summaries = Store.list()
    session_roots = Map.new(session_summaries, &{&1.id, &1.workspace_root})

    deleted_sessions =
      Enum.count(session_summaries, fn summary ->
        stale_session?(summary, exists?, live?) and delete_session(summary.id)
      end)

    deleted_handoffs =
      Store.list_handoffs()
      |> Enum.count(fn artifact ->
        stale_artifact?(artifact, session_roots, exists?, live?) and
          Store.delete_handoff(artifact.id) == :ok
      end)

    %{sessions: deleted_sessions, handoffs: deleted_handoffs}
  end

  defp stale_session?(summary, exists?, live?) do
    root = summary.workspace_root

    is_binary(root) and root != "" and not exists?.(root) and not live?.(summary.id)
  end

  defp delete_session(id) do
    Store.delete(id) == :ok
  end

  defp stale_artifact?(artifact, session_roots, exists?, live?) do
    refs =
      [artifact.source_session_id, artifact.delivered_session_id]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if Enum.any?(refs, live?) do
      false
    else
      direct =
        [artifact.source_workspace_root, artifact.target_workspace_root]
        |> Enum.filter(&present?/1)

      fallback =
        refs
        |> Enum.flat_map(fn id -> List.wrap(Map.get(session_roots, id)) end)
        |> Enum.filter(&present?/1)

      roots = Enum.uniq(direct ++ fallback)

      cond do
        roots != [] ->
          Enum.any?(roots, fn root -> not exists?.(root) end)

        refs != [] ->
          # Legacy artifact with no recorded roots: stale only when none of
          # the referenced session rows still exist to resolve a root.
          Enum.all?(refs, fn id -> not Map.has_key?(session_roots, id) end)

        true ->
          false
      end
    end
  end

  defp present?(value), do: is_binary(value) and value != ""

  defp live_session?(id) do
    case Registry.lookup(CodingAgent.Registry, {:session, id}) do
      [{pid, _}] -> Process.alive?(pid)
      _ -> false
    end
  rescue
    _ -> false
  end

  defp config, do: Application.get_env(:coding_agent, :workspace_reaper, [])
end
