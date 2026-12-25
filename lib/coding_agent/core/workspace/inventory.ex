# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Inventory do
  @moduledoc """
  Host-side workspace inventory for the project/workspace/session navigator
  (phase 05).

  The normal source is `gitspace workspace ls --json --all`: Gitspace owns
  target resolution and the index, while this module only consumes the JSON
  contract. Workspaces that only exist in the Coding Agent session index
  (plain-directory fallbacks, deleted/offline Gitspace workspaces) are merged
  in so the navigator never hides a session's workspace. Nothing here reads
  the Gitspace index or parses `.gitspace.json` directly.
  """

  alias CodingAgent.Core.Session.Store
  alias CodingAgent.Core.Workspace

  defmodule Entry do
    @moduledoc "One navigator row for a project workspace."

    @type t :: %__MODULE__{
            name: String.t() | nil,
            project: String.t() | nil,
            topic: String.t() | nil,
            root: String.t() | nil,
            labels: [String.t()],
            member_count: non_neg_integer() | nil,
            members: [map()],
            dirty: non_neg_integer(),
            source: :gitspace | :sessions | :current
          }

    defstruct name: nil,
              project: nil,
              topic: nil,
              root: nil,
              labels: [],
              member_count: nil,
              members: [],
              dirty: 0,
              source: :sessions
  end

  @typedoc "Gitspace CLI runner: `fn env, cwd -> {:ok, json_or_map} | {:error, reason}`."
  @type runner :: (map(), String.t() -> {:ok, map() | String.t()} | {:error, term()})

  @gitspace_timeout_ms 5_000

  @type snapshot :: %{entries: [Entry.t()], warning: String.t() | nil}

  @doc """
  Lists known workspaces, Gitspace first then session-index-only entries and
  an optional `:current` workspace. Sorted by project and name.

  Options:
    * `:include_sessions` — include session-index-only roots (default true;
      the workspace navigator passes false to keep Workspaces and Sessions
      separate);
    * `:include_current` — include the `:current` workspace (default true).
  """
  @spec list(keyword()) :: [Entry.t()]
  def list(opts \\ []), do: snapshot(opts).entries

  @doc """
  Like `list/1`, but carries a user-visible warning when the optional
  Gitspace inventory probe fails or times out (the session-index entries are
  still returned unless `include_sessions: false`).
  """
  @spec snapshot(keyword()) :: snapshot()
  def snapshot(opts \\ []) do
    {gitspace, warning} = gitspace_entries(opts)
    include_sessions? = Keyword.get(opts, :include_sessions, true)
    include_current? = Keyword.get(opts, :include_current, true)
    sessions = if include_sessions?, do: session_entries(), else: []
    current = if include_current?, do: current_entries(Keyword.get(opts, :current)), else: []

    entries =
      (gitspace ++ sessions ++ current)
      |> Enum.reduce(%{}, fn entry, acc ->
        key = key(entry)
        Map.update(acc, key, entry, fn existing -> merge_entry(existing, entry) end)
      end)
      |> Map.values()
      |> Enum.sort_by(fn entry ->
        {to_string(entry.project || ""), to_string(entry.name || entry.root || "")}
      end)

    %{entries: entries, warning: warning_for_mode(warning, include_sessions?)}
  end

  defp warning_for_mode(warning, false) when is_binary(warning) do
    String.replace(warning, "showing session workspaces only", "no Gitspace workspaces")
  end

  defp warning_for_mode(warning, _include_sessions?), do: warning

  @doc "The default Gitspace CLI runner for `workspace ls --json --all`."
  @spec default_gitspace_runner(map(), String.t(), pos_integer()) ::
          {:ok, String.t()} | {:error, term()}
  def default_gitspace_runner(env, cwd, timeout_ms \\ @gitspace_timeout_ms) do
    case System.find_executable("gitspace") do
      nil ->
        {:error, :gitspace_unavailable}

      exe ->
        try do
          cmd_env =
            env
            |> Enum.filter(fn {key, value} -> is_binary(key) and is_binary(value) end)

          task =
            Task.async(fn ->
              System.cmd(exe, ["workspace", "ls", "--json", "--all"],
                cd: cwd,
                env: cmd_env,
                stderr_to_stdout: true
              )
            end)

          case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
            {:ok, {output, status}} ->
              if status == 0 and is_binary(output) and String.trim(output) != "" do
                {:ok, output}
              else
                {:error, {:gitspace_failed, status}}
              end

            nil ->
              {:error, :gitspace_timeout}

            {:exit, reason} ->
              {:error, {:gitspace_unavailable, reason}}
          end
        rescue
          error -> {:error, {:gitspace_unavailable, Exception.message(error)}}
        catch
          kind, reason -> {:error, {:gitspace_unavailable, {kind, reason}}}
        end
    end
  end

  defp gitspace_entries(opts) do
    timeout = Keyword.get(opts, :timeout, @gitspace_timeout_ms)

    runner =
      Keyword.get(opts, :gitspace_runner) ||
        fn env, cwd -> default_gitspace_runner(env, cwd, timeout) end

    env = Keyword.get(opts, :env, %{})
    cwd = Keyword.get(opts, :cwd) || File.cwd!()

    case runner.(env, cwd) do
      {:ok, payload} ->
        entries =
          payload
          |> parse_payload()
          |> Enum.map(&entry_from_gitspace/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.map(&%{&1 | source: :gitspace})

        {entries, nil}

      {:error, reason} ->
        {[], warning_for(reason)}

      other ->
        {[], warning_for({:invalid_runner_result, other})}
    end
  rescue
    error -> {[], warning_for({:gitspace_unavailable, Exception.message(error)})}
  catch
    kind, reason -> {[], warning_for({:gitspace_unavailable, {kind, reason}})}
  end

  defp warning_for(:gitspace_unavailable),
    do: "gitspace CLI unavailable — showing session workspaces only"

  defp warning_for(:gitspace_timeout),
    do: "gitspace workspace list timed out — showing session workspaces only"

  defp warning_for({:gitspace_unavailable, _reason}),
    do: "gitspace CLI unavailable — showing session workspaces only"

  defp warning_for({:gitspace_failed, status}),
    do: "gitspace workspace list failed (exit #{status}) — showing session workspaces only"

  defp warning_for(_reason),
    do: "gitspace workspace list failed — showing session workspaces only"

  defp parse_payload(payload) when is_binary(payload) do
    case Jason.decode(payload) do
      {:ok, decoded} when is_map(decoded) -> parse_payload(decoded)
      _ -> []
    end
  end

  defp parse_payload(%{"ok" => false}), do: []

  defp parse_payload(%{ok: false}), do: []

  defp parse_payload(%{"data" => %{"workspaces" => list}}) when is_list(list), do: list
  defp parse_payload(%{data: %{workspaces: list}}) when is_list(list), do: list
  defp parse_payload(%{"workspaces" => list}) when is_list(list), do: list
  defp parse_payload(%{workspaces: list}) when is_list(list), do: list
  defp parse_payload(_), do: []

  defp entry_from_gitspace(ws) when is_map(ws) do
    get = fn key ->
      Map.get(ws, key) || Map.get(ws, Atom.to_string(key))
    end

    name = get.(:name)
    root = get.(:path) || marker_root(get.(:marker_path))
    {split_project, split_topic} = split_name(name)

    if is_binary(name) or is_binary(root) do
      %Entry{
        name: name || root,
        project: get.(:project) || split_project,
        topic: get.(:topic) || split_topic,
        root: expand(root),
        labels: normalize_labels(get.(:labels)),
        member_count: member_count(get.(:members), get.(:member_details)),
        members: normalize_members(get.(:member_details)),
        dirty: normalize_non_neg(get.(:dirty)),
        source: :gitspace
      }
    end
  end

  defp entry_from_gitspace(_), do: nil

  defp session_entries do
    Store.list_workspaces()
    |> Enum.map(fn ref ->
      {fallback_project, fallback_topic} = split_name(ref.workspace_name)

      %Entry{
        name: ref.workspace_name || ref.root,
        project: ref.project || fallback_project,
        topic: fallback_topic,
        root: expand(ref.root),
        source: :sessions
      }
    end)
  end

  defp current_entries(nil), do: []

  defp current_entries(%Workspace{} = workspace) do
    if is_nil(workspace.name) and is_nil(workspace.root) do
      []
    else
      {split_project, split_topic} = split_name(workspace.name)

      [
        %Entry{
          name: workspace.name || workspace.root,
          project: workspace.project || split_project,
          topic: workspace.topic || split_topic,
          root: expand(workspace.root),
          labels: workspace.labels || [],
          member_count: if(length(workspace.members) > 0, do: length(workspace.members)),
          source: :current
        }
      ]
    end
  end

  defp current_entries(%{} = map), do: current_entries(Workspace.from_map(map))
  defp current_entries(root) when is_binary(root), do: current_entries(Workspace.from_root(root))
  defp current_entries(_), do: []

  defp merge_entry(existing, incoming) do
    %Entry{
      name: incoming.name || existing.name,
      project: incoming.project || existing.project,
      topic: incoming.topic || existing.topic,
      root: incoming.root || existing.root,
      labels:
        if(incoming.labels == [] and existing.labels != [],
          do: existing.labels,
          else: incoming.labels
        ),
      member_count: incoming.member_count || existing.member_count,
      members: if(incoming.members == [], do: existing.members, else: incoming.members),
      dirty: max(incoming.dirty || 0, existing.dirty || 0),
      source:
        cond do
          incoming.source == :gitspace -> :gitspace
          existing.source == :gitspace -> :gitspace
          incoming.source == :current -> :current
          true -> existing.source
        end
    }
  end

  defp key(%Entry{} = entry) do
    cond do
      is_binary(entry.root) and entry.root != "" -> {:root, entry.root}
      is_binary(entry.name) -> {:name, entry.name}
      true -> {:unknown, entry}
    end
  end

  defp split_name(name) when is_binary(name) do
    case String.split(name, "@", parts: 2) do
      [project, topic] when project != "" and topic != "" -> {project, topic}
      _ -> {nil, nil}
    end
  end

  defp split_name(_), do: {nil, nil}

  defp marker_root(nil), do: nil
  defp marker_root(path) when is_binary(path), do: Path.dirname(path)
  defp marker_root(_), do: nil

  defp normalize_labels(list) when is_list(list) do
    Enum.map(list, fn
      label when is_binary(label) -> label
      %{"name" => name} when is_binary(name) -> name
      %{name: name} when is_binary(name) -> name
      other -> to_string(other)
    end)
  end

  defp normalize_labels(_), do: []

  defp member_count(count, _details) when is_integer(count) and count >= 0, do: count
  defp member_count(_count, details) when is_list(details), do: length(details)
  defp member_count(_, _), do: nil

  defp normalize_members(details) when is_list(details),
    do: Enum.filter(details, &is_map/1)

  defp normalize_members(_details), do: []

  defp normalize_non_neg(value) when is_integer(value) and value >= 0, do: value
  defp normalize_non_neg(_), do: 0

  defp expand(root) when is_binary(root) and root != "", do: Path.expand(root)
  defp expand(_), do: nil
end
