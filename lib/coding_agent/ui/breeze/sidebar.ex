# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.Sidebar do
  @moduledoc """
  The Breeze left panel: the session at a glance.

  A pure formatter over already-resolved values, mirroring the old
  `UI.Sidebar` order: where am I, who is doing the work, what is live now,
  what it has cost so far, and how to drive it. It reads no session, config
  or clock; the view mirrors the live values through session events.
  """

  alias CodingAgent.Core.Providers.Catalog
  alias CodingAgent.Core.Session.{Timing, Usage}
  alias CodingAgent.UI.Format

  @default_width 36
  @todo_cap 8
  @subagent_cap 8

  @type t :: %__MODULE__{
          scope_root: String.t() | nil,
          workspace: String.t() | nil,
          sandbox: String.t() | nil,
          session_id: String.t(),
          running_agent: String.t() | nil,
          next_agent: String.t() | nil,
          busy?: boolean(),
          model: String.t() | nil,
          effort: atom() | String.t() | nil,
          usage: Usage.t(),
          window: non_neg_integer(),
          soft: non_neg_integer(),
          hard: non_neg_integer(),
          window_source: atom() | nil,
          timing: Timing.t(),
          todos: [map()],
          subagents: map(),
          active_tab: String.t() | nil,
          provider_down?: boolean(),
          width: pos_integer()
        }

  defstruct scope_root: nil,
            workspace: nil,
            sandbox: nil,
            session_id: "",
            running_agent: nil,
            next_agent: nil,
            busy?: false,
            model: nil,
            effort: nil,
            usage: nil,
            window: 0,
            soft: 0,
            hard: 0,
            window_source: nil,
            timing: nil,
            todos: [],
            subagents: %{},
            active_tab: nil,
            provider_down?: false,
            width: @default_width

  @spec default_width() :: pos_integer()
  def default_width, do: @default_width

  @spec new(keyword()) :: t()
  def new(opts) do
    opts
    |> Keyword.put_new(:usage, Usage.new())
    |> Keyword.put_new(:timing, Timing.new())
    |> then(&struct!(__MODULE__, &1))
  end

  @doc "The panel lines, top to bottom, truncated to the panel width."
  @spec lines(t()) :: [String.t()]
  def lines(%__MODULE__{} = panel) do
    width = max(panel.width - 2, 8)

    ([heading(panel)] ++
       identity(panel) ++
       provider_line(panel) ++
       subagent_section(panel) ++
       todo_section(panel) ++
       [""] ++
       figures(panel) ++
       money_section(panel) ++
       help())
    |> Enum.map(&BackBreeze.String.truncate(to_string(&1), width))
  end

  defp heading(panel) do
    scope = panel.workspace || scope_name(panel.scope_root) || "—"
    "◆ #{scope}"
  end

  defp scope_name(root) when is_binary(root) and root != "" do
    case Path.basename(root) do
      "" -> root
      name -> name
    end
  end

  defp scope_name(_), do: nil

  defp identity(panel) do
    workspace = if is_binary(panel.workspace), do: [row("workspace", panel.workspace)], else: []
    root = if is_binary(panel.scope_root), do: [row("root", panel.scope_root)], else: []
    sandbox = if is_binary(panel.sandbox), do: [row("sandbox", panel.sandbox)], else: []

    workspace ++
      root ++
      sandbox ++
      [row("session", String.slice(to_string(panel.session_id), 0, 22))] ++
      agent_rows(panel.running_agent, panel.next_agent, panel.busy?) ++
      model_rows(panel.model)
  end

  defp agent_rows(running, next_agent, busy?) do
    cond do
      not busy? ->
        [row("agent", next_agent)]

      is_binary(running) and is_binary(next_agent) and running != next_agent ->
        [row("agent", "#{running} running"), row("", "#{next_agent} next")]

      is_binary(running) ->
        [row("agent", "#{running} running")]

      is_binary(next_agent) ->
        [row("agent", "#{next_agent} next")]

      true ->
        [row("agent", nil)]
    end
  end

  defp model_rows(model) do
    case split_model_spec(model) do
      {id, nil} -> [row("model", id)]
      {id, provider} -> [row("model", id), row("provider", provider)]
    end
  end

  @doc false
  def split_model_spec(model) when is_binary(model) and model != "" do
    case String.split(model, ":", parts: 2) do
      [provider, id] -> {id, provider}
      [id] -> {id, nil}
    end
  end

  def split_model_spec(_), do: {nil, nil}

  defp provider_line(%{provider_down?: true}), do: [row("health", "✖ unavailable")]
  defp provider_line(_), do: []

  defp subagent_section(panel) do
    running =
      panel.subagents
      |> Enum.reject(fn {_id, c} -> Map.get(c, :finished?, false) end)
      |> Enum.sort_by(fn {_id, c} -> Map.get(c, :agent) end)

    case running do
      [] ->
        []

      _ ->
        shown = Enum.take(running, @subagent_cap)
        hidden = length(running) - length(shown)

        [""] ++
          ["subagents"] ++
          Enum.map(shown, fn {id, c} ->
            marker = if id == panel.active_tab, do: "▸ ", else: "· "
            "#{marker}#{Map.get(c, :agent) || "?"} · #{Map.get(c, :model) || "-"}"
          end) ++
          if hidden > 0, do: ["… +#{hidden} more"], else: []
    end
  end

  defp todo_section(%__MODULE__{todos: []}), do: []

  defp todo_section(%__MODULE__{todos: todos}) when is_list(todos) do
    shown = Enum.take(todos, @todo_cap)
    hidden = max(length(todos) - @todo_cap, 0)

    [""] ++
      ["todo"] ++
      Enum.map(shown, &todo_line/1) ++
      if hidden > 0, do: ["… +#{hidden} more"], else: []
  end

  defp todo_section(_), do: []

  defp todo_line(todo) do
    status = to_string(todo["status"] || todo[:status] || "pending")
    content = to_string(todo["content"] || todo[:content] || "")

    glyph =
      case status do
        "completed" -> "✓"
        "in_progress" -> "◐"
        _ -> "○"
      end

    "#{glyph} #{content}"
  end

  defp figures(panel) do
    usage = panel.usage || Usage.new()
    last_in = Usage.last_input_tokens(usage)
    window = max(panel.window || 0, 1)
    pct = trunc(last_in * 100 / window)

    fallback? = panel.window_source == :fallback
    soft_suffix = if fallback?, do: " tok (assumed)", else: " tok"

    [
      row("effort", Format.effort_name(panel.effort)),
      row("tokens in", Format.k(Usage.input_tokens(usage)))
    ] ++
      cached_row(usage) ++
      [
        row("tokens out", Format.k(Usage.output_tokens(usage))),
        row("context", "#{Format.k(last_in)} (#{pct}% win)"),
        row("soft at", "#{Format.k(panel.soft)}#{soft_suffix}"),
        row("hard at", "#{Format.k(panel.hard)} tok")
      ] ++
      last_round_row(panel.timing) ++
      catalog_row(panel.window_source)
  end

  defp cached_row(usage) do
    case Usage.cached_tokens(usage) do
      0 ->
        []

      cached ->
        suffix =
          case Usage.cache_hit_ratio(usage) do
            nil -> ""
            ratio -> " (#{round(ratio * 100)}% hit)"
          end

        [row("cached in", "#{Format.k(cached)}#{suffix}")]
    end
  end

  defp last_round_row(%Timing{last: nil}), do: []
  defp last_round_row(nil), do: []

  defp last_round_row(%Timing{last: round}) do
    [
      row(
        "last round",
        "#{Timing.format_ms(round.llm_ms)} + #{Timing.format_ms(round.tool_ms)}"
      )
    ]
  end

  defp last_round_row(_), do: []

  defp catalog_row(source) when source in [nil, :configured, :loading], do: []
  defp catalog_row(_source), do: [row("catalog", Catalog.snapshot_age())]

  defp money_section(panel) do
    usage = panel.usage || Usage.new()

    case Format.money_rows(usage) do
      [] -> []
      rows -> Enum.map(rows, fn {label, value} -> row(label, value) end)
    end
  end

  defp help do
    ["", "ctrl-t tools · /sidebar hides"]
  end

  defp row(label, value) do
    value = if is_nil(value) or value == "", do: "-", else: to_string(value)
    label = label |> to_string() |> String.pad_trailing(10)
    "#{label} #{value}"
  end
end
