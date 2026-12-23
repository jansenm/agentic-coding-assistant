# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Reaper do
  @moduledoc """
  Reconciles store rows against workspaces that no longer exist on disk
  (phase 04 step 5 follow-up, ADR 055).

  A workspace can disappear without any lifecycle notification — most
  commonly via `rm -rf`. On startup and periodically, this pass tracks
  missing workspace roots for a grace period (default 7 days) and only
  deletes after the grace elapsed:

    * persisted sessions whose active workspace root has been missing for
      at least the grace period are deleted (skipping live sessions;
      `Store.delete/1` cascades to messages, display, handoffs, scratch and
      checkpoint refs);
    * handoff artifacts whose source or delivered target workspace root has
      been missing for at least the grace period are deleted (skipping
      artifacts related to a live session, and falling back to session
      workspace roots for older rows).

  First-seen timestamps live in the store (`missing_workspaces`). A root
  that reappears before the grace expires clears its tracking entry, so a
  temporarily unavailable mount or a workspace recreated in time loses
  nothing. The check is deliberately path-existence based and fail-safe for
  unreadable stores (nothing is deleted when no rows can be listed).
  """

  alias CodingAgent.Core.Session.Store

  @interval_ms 30 * 60 * 1000
  @initial_delay_ms 2_000
  @grace_ms 7 * 24 * 60 * 60 * 1000

  @doc "How often the reaper scans, in milliseconds; `:never` disables the timer."
  @spec interval_ms() :: pos_integer() | :never
  def interval_ms, do: Keyword.get(config(), :interval_ms, @interval_ms)

  @doc "Delay before the startup scan, in milliseconds; `:never` disables it."
  @spec initial_delay_ms() :: non_neg_integer() | :never
  def initial_delay_ms, do: Keyword.get(config(), :initial_delay_ms, @initial_delay_ms)

  @doc "How long a missing workspace root is kept before cleanup (default 7 days)."
  @spec grace_ms() :: non_neg_integer()
  def grace_ms, do: Keyword.get(config(), :grace_ms, @grace_ms)

  @doc """
  Runs one reconciliation pass. Options (primarily for tests):

    * `:exists?` — `fn root -> boolean` (default `File.dir?/1`);
    * `:live?` — `fn session_id -> boolean` (default Registry lookup);
    * `:now` — `DateTime` or unix milliseconds (default `DateTime.utc_now/0`);
    * `:grace_ms` — override the configured grace period.

  Returns `%{sessions:, handoffs:, pending:}` where `pending` is the count
  of missing workspace roots still inside their grace period.
  """
  @spec run(keyword()) :: %{
          sessions: non_neg_integer(),
          handoffs: non_neg_integer(),
          pending: non_neg_integer()
        }
  def run(opts \\ []) do
    exists? = Keyword.get(opts, :exists?, &File.dir?/1)
    live? = Keyword.get(opts, :live?, &live_session?/1)
    now_ms = normalize_now(Keyword.get(opts, :now))
    grace = Keyword.get(opts, :grace_ms, grace_ms())

    session_summaries = Store.list()
    session_roots = Map.new(session_summaries, &{&1.id, &1.workspace_root})
    handoffs = Store.list_handoffs()

    missing_roots =
      (missing_session_roots(session_summaries, exists?) ++
         Enum.flat_map(handoffs, &missing_artifact_roots(&1, session_roots, exists?)))
      |> Enum.uniq()
      |> MapSet.new()

    tracked =
      case Store.list_missing_workspaces() do
        {:ok, entries} ->
          Map.new(entries, &{&1.root, DateTime.to_unix(&1.first_seen, :millisecond)})

        {:error, _} ->
          %{}
      end

    # A root that reappeared — or no longer has any store rows — is no
    # longer a deletion candidate.
    tracked
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(missing_roots, &1))
    |> Enum.each(&Store.clear_missing_workspace/1)

    first_seen =
      Enum.reduce(missing_roots, %{}, fn root, acc ->
        case Store.mark_missing_workspace(root, DateTime.from_unix!(now_ms, :millisecond)) do
          {:ok, %{first_seen: seen}} ->
            Map.put(acc, root, DateTime.to_unix(seen, :millisecond))

          {:error, _} ->
            acc
        end
      end)

    eligible =
      first_seen
      |> Enum.filter(fn {_root, seen} -> now_ms - seen >= grace end)
      |> Map.new(fn {root, _seen} -> {root, true} end)

    deleted_sessions =
      Enum.count(session_summaries, fn summary ->
        root = normalize_root(summary.workspace_root)

        Map.has_key?(eligible, root) and not live?.(summary.id) and
          Store.delete(summary.id) == :ok
      end)

    deleted_handoffs =
      Enum.count(handoffs, fn artifact ->
        stale_artifact?(artifact, session_roots, eligible, live?) and
          Store.delete_handoff(artifact.id) == :ok
      end)

    prune_unreferenced_tracking()

    %{
      sessions: deleted_sessions,
      handoffs: deleted_handoffs,
      pending: MapSet.size(missing_roots) - map_size(eligible)
    }
  end

  defp missing_session_roots(summaries, exists?) do
    summaries
    |> Enum.flat_map(fn summary ->
      root = normalize_root(summary.workspace_root)
      if root != nil and not exists?.(root), do: [root], else: []
    end)
  end

  defp missing_artifact_roots(artifact, session_roots, exists?) do
    artifact
    |> artifact_roots(session_roots)
    |> Enum.filter(fn root -> not exists?.(root) end)
  end

  defp artifact_roots(artifact, session_roots) do
    direct =
      [artifact.source_workspace_root, artifact.target_workspace_root]
      |> Enum.map(&normalize_root/1)
      |> Enum.reject(&is_nil/1)

    fallback =
      [artifact.source_session_id, artifact.delivered_session_id]
      |> Enum.reject(&is_nil/1)
      |> Enum.flat_map(fn id -> List.wrap(Map.get(session_roots, id)) end)
      |> Enum.map(&normalize_root/1)
      |> Enum.reject(&is_nil/1)

    Enum.uniq(direct ++ fallback)
  end

  defp stale_artifact?(artifact, session_roots, eligible, live?) do
    refs =
      [artifact.source_session_id, artifact.delivered_session_id]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if Enum.any?(refs, live?) do
      false
    else
      roots = artifact_roots(artifact, session_roots)

      cond do
        roots != [] ->
          Enum.any?(roots, &Map.has_key?(eligible, &1))

        refs != [] ->
          # Legacy artifact with no recorded root: stale only when none of
          # the referenced session rows still exist to resolve a root.
          Enum.all?(refs, fn id -> not Map.has_key?(session_roots, id) end)

        true ->
          false
      end
    end
  end

  defp prune_unreferenced_tracking do
    remaining_sessions = Store.list()
    remaining_handoffs = Store.list_handoffs()
    remaining_roots = Map.new(remaining_sessions, &{&1.id, &1.workspace_root})

    referenced =
      (missing_session_roots(remaining_sessions, fn _ -> false end) ++
         Enum.flat_map(remaining_handoffs, &artifact_roots(&1, remaining_roots)))
      |> MapSet.new()

    case Store.list_missing_workspaces() do
      {:ok, entries} ->
        entries
        |> Enum.map(& &1.root)
        |> Enum.reject(&MapSet.member?(referenced, &1))
        |> Enum.each(&Store.clear_missing_workspace/1)

      {:error, _} ->
        :ok
    end
  end

  defp normalize_root(root) when is_binary(root) and root != "", do: Path.expand(root)
  defp normalize_root(_root), do: nil

  defp normalize_now(%DateTime{} = now), do: DateTime.to_unix(now, :millisecond)
  defp normalize_now(ms) when is_integer(ms), do: ms
  defp normalize_now(nil), do: DateTime.to_unix(DateTime.utc_now(), :millisecond)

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
