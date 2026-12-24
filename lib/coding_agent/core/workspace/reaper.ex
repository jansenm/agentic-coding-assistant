# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Reaper do
  @moduledoc """
  Reconciles store rows against persisted session-workspace roots that no
  longer exist on disk (phase 04 step 5 follow-up, ADR 055).

  A session workspace root — a Gitspace workspace root, a member checkout or
  a plain fallback directory — can disappear without any lifecycle
  notification, most commonly via `rm -rf`. On startup and periodically,
  this pass tracks these missing session workspace roots for a grace period
  (default 7 days) and only deletes after the grace elapsed:

    * persisted sessions whose active workspace root has been missing for
      at least the grace period are deleted (skipping live sessions;
      `Store.delete/1` cascades to messages, display, handoffs, scratch and
      checkpoint refs);
    * handoff artifacts whose source or delivered target workspace root has
      been missing for at least the grace period are deleted (skipping
      artifacts related to a live session, and falling back to session
      workspace roots for older rows);
    * legacy rootless orphan artifacts (no recorded roots and no surviving
      referenced session row) are tracked separately in `missing_handoffs`
      and get the same grace period instead of being deleted on the first
      scan.

  First-seen timestamps live in the store (`missing_workspaces` and
  `missing_handoffs`). A root that reappears before the grace expires clears
  its tracking entry, so a temporarily unavailable mount or a workspace
  recreated in time loses nothing. The check is deliberately path-existence
  based and fail-safe for unreadable stores (nothing is deleted when no rows
  can be listed). Liveness lookup failures abort the destructive part of a
  pass rather than treating every session as dead.
  """

  require Logger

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

  @doc "How long a missing session workspace root is kept before cleanup (default 7 days)."
  @spec grace_ms() :: non_neg_integer()
  def grace_ms, do: Keyword.get(config(), :grace_ms, @grace_ms)

  @doc """
  Runs one reconciliation pass. Options (primarily for tests):

    * `:exists?` — `fn root -> boolean` (default `File.dir?/1`);
    * `:live?` — `fn session_id -> boolean` (default Registry lookup);
    * `:now` — `DateTime` or unix milliseconds (default `DateTime.utc_now/0`);
    * `:grace_ms` — override the configured grace period.

  Returns `%{sessions:, handoffs:, pending:, pending_roots:, pending_handoffs:}`
  where `pending` is the total still inside grace, split into missing session
  workspace roots (`pending_roots`) and legacy rootless orphan handoff
  artifacts (`pending_handoffs`).
  """
  @spec run(keyword()) :: %{
          sessions: non_neg_integer(),
          handoffs: non_neg_integer(),
          pending: non_neg_integer(),
          pending_roots: non_neg_integer(),
          pending_handoffs: non_neg_integer()
        }
  def run(opts \\ []) do
    exists? = Keyword.get(opts, :exists?, &File.dir?/1)
    live? = Keyword.get(opts, :live?, &live_session?/1)
    now_ms = normalize_now(Keyword.get(opts, :now))
    grace = Keyword.get(opts, :grace_ms, grace_ms())

    # A delivery reservation whose process died expires into `reviewed`
    # instead of staying `delivering` forever (ADR 054).
    _ = Store.recover_stale_handoffs(DateTime.from_unix!(now_ms, :millisecond))

    session_summaries = Store.list()
    session_roots = Map.new(session_summaries, &{&1.id, &1.workspace_root})
    handoffs = Store.list_handoffs()

    missing_session_root_list = missing_session_roots(session_summaries, exists?)

    missing_roots =
      (missing_session_root_list ++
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

    first_seen = mark_missing_roots(missing_roots, now_ms)
    eligible_roots = eligible_map(first_seen, now_ms, grace)

    orphan_ids =
      handoffs
      |> Enum.filter(&legacy_orphan?(&1, session_roots))
      |> Map.new(&{&1.id, true})

    tracked_handoffs =
      case Store.list_missing_handoffs() do
        {:ok, entries} ->
          Map.new(entries, &{&1.id, DateTime.to_unix(&1.first_seen, :millisecond)})

        {:error, _} ->
          %{}
      end

    tracked_handoffs
    |> Map.keys()
    |> Enum.reject(&Map.has_key?(orphan_ids, &1))
    |> Enum.each(&Store.clear_missing_handoff/1)

    first_seen_handoffs = mark_missing_handoffs(orphan_ids, now_ms)

    eligible_handoffs =
      first_seen_handoffs
      |> Enum.filter(fn {_id, seen} -> now_ms - seen >= grace end)
      |> Map.new(fn {id, _seen} -> {id, true} end)

    session_candidates =
      Enum.filter(session_summaries, fn summary ->
        Map.has_key?(eligible_roots, normalize_root(summary.workspace_root))
      end)

    handoff_candidates =
      Enum.filter(
        handoffs,
        &stale_artifact?(&1, session_roots, eligible_roots, eligible_handoffs)
      )

    case liveness(session_candidates, handoff_candidates, live?) do
      {:ok, session_live, handoff_live} ->
        deleted_session_ids =
          session_candidates
          |> Enum.filter(fn summary -> Map.get(session_live, summary.id) == false end)
          |> Enum.filter(fn summary -> Store.delete(summary.id) == :ok end)
          |> Map.new(&{&1.id, true})

        deleted_sessions = map_size(deleted_session_ids)

        deleted_handoffs =
          Enum.count(handoff_candidates, fn artifact ->
            refs = artifact_refs(artifact)
            live? = Enum.any?(refs, fn id -> Map.get(handoff_live, id, false) end)
            cascaded? = Enum.any?(refs, &Map.has_key?(deleted_session_ids, &1))

            cond do
              live? -> false
              cascaded? -> false
              true -> Store.delete_handoff(artifact.id) == :ok
            end
          end)

        prune_unreferenced_tracking()

        pending_roots =
          Enum.count(Enum.uniq(missing_session_root_list), fn root ->
            not Map.has_key?(eligible_roots, root)
          end)

        pending_handoffs = map_size(orphan_ids) - map_size(eligible_handoffs)

        %{
          sessions: deleted_sessions,
          handoffs: deleted_handoffs,
          pending: pending_roots + pending_handoffs,
          pending_roots: pending_roots,
          pending_handoffs: pending_handoffs
        }

      :error ->
        Logger.warning(
          "workspace reaper: session liveness lookup unavailable; skipping destructive pass"
        )

        pending_roots =
          Enum.count(Enum.uniq(missing_session_root_list), fn root ->
            not Map.has_key?(eligible_roots, root)
          end)

        pending_handoffs = map_size(orphan_ids) - map_size(eligible_handoffs)

        %{
          sessions: 0,
          handoffs: 0,
          pending: pending_roots + pending_handoffs,
          pending_roots: pending_roots,
          pending_handoffs: pending_handoffs
        }
    end
  end

  defp mark_missing_roots(missing_roots, now_ms) do
    Enum.reduce(missing_roots, %{}, fn root, acc ->
      case Store.mark_missing_workspace(root, DateTime.from_unix!(now_ms, :millisecond)) do
        {:ok, %{first_seen: seen}} ->
          Map.put(acc, root, DateTime.to_unix(seen, :millisecond))

        {:error, _} ->
          acc
      end
    end)
  end

  defp mark_missing_handoffs(orphan_ids, now_ms) do
    Enum.reduce(orphan_ids, %{}, fn {id, _}, acc ->
      case Store.mark_missing_handoff(id, DateTime.from_unix!(now_ms, :millisecond)) do
        {:ok, %{first_seen: seen}} ->
          Map.put(acc, id, DateTime.to_unix(seen, :millisecond))

        {:error, _} ->
          acc
      end
    end)
  end

  defp eligible_map(first_seen, now_ms, grace) do
    first_seen
    |> Enum.filter(fn {_key, seen} -> now_ms - seen >= grace end)
    |> Map.new(fn {key, _seen} -> {key, true} end)
  end

  # Check liveness for every candidate before deleting anything. A lookup
  # failure (registry unavailable) aborts the destructive pass instead of
  # misreading every session as not live.
  defp liveness(session_candidates, handoff_candidates, live?) do
    session_live =
      Enum.reduce_while(session_candidates, {:ok, %{}}, fn summary, {:ok, acc} ->
        case check_live(live?, summary.id) do
          {:ok, live} -> {:cont, {:ok, Map.put(acc, summary.id, live)}}
          :error -> {:halt, :error}
        end
      end)

    with {:ok, session_live} <- session_live do
      refs =
        handoff_candidates
        |> Enum.flat_map(&artifact_refs/1)
        |> Enum.uniq()

      Enum.reduce_while(refs, {:ok, session_live, %{}}, fn id, {:ok, sl, acc} ->
        case check_live(live?, id) do
          {:ok, live} -> {:cont, {:ok, sl, Map.put(acc, id, live)}}
          :error -> {:halt, :error}
        end
      end)
    end
  end

  defp check_live(live?, id) do
    try do
      case live?.(id) do
        true -> {:ok, true}
        false -> {:ok, false}
        :error -> :error
        {:error, _} -> :error
        other -> {:ok, other not in [nil, false]}
      end
    rescue
      _ -> :error
    catch
      _, _ -> :error
    end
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

  defp artifact_refs(artifact) do
    [artifact.source_session_id, artifact.delivered_session_id]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp legacy_orphan?(artifact, session_roots) do
    refs = artifact_refs(artifact)

    refs != [] and artifact_roots(artifact, session_roots) == [] and
      Enum.all?(refs, fn id -> not Map.has_key?(session_roots, id) end)
  end

  defp stale_artifact?(artifact, session_roots, eligible_roots, eligible_handoffs) do
    refs = artifact_refs(artifact)
    roots = artifact_roots(artifact, session_roots)

    cond do
      roots != [] ->
        Enum.any?(roots, &Map.has_key?(eligible_roots, &1))

      refs != [] ->
        legacy_orphan?(artifact, session_roots) and Map.has_key?(eligible_handoffs, artifact.id)

      true ->
        false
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

    remaining_orphans =
      remaining_handoffs
      |> Enum.filter(&legacy_orphan?(&1, remaining_roots))
      |> Map.new(&{&1.id, true})

    case Store.list_missing_handoffs() do
      {:ok, entries} ->
        entries
        |> Enum.map(& &1.id)
        |> Enum.reject(&Map.has_key?(remaining_orphans, &1))
        |> Enum.each(&Store.clear_missing_handoff/1)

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
    case Process.whereis(CodingAgent.Registry) do
      nil ->
        :error

      _registry ->
        case Registry.lookup(CodingAgent.Registry, {:session, id}) do
          [{pid, _}] -> Process.alive?(pid)
          _ -> false
        end
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp config, do: Application.get_env(:coding_agent, :workspace_reaper, [])
end
