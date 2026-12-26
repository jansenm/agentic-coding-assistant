# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.Sidebar do
  @moduledoc """
  The Breeze left panel: the session at a glance.

  A pure formatter over already-resolved values. The upper group carries
  identity and configuration: project/topic, sandbox, session, agents/model,
  effort/catalog; the lower group carries measurements that react to input
  (tokens, context, limits, last-round timing, cost/credits) and is anchored
  near the composer in panel mode. `panel_lines/2` owns the gap between the
  two groups.
  """

  alias CodingAgent.Core.Providers.Catalog
  alias CodingAgent.Core.Session.{Timing, Usage}
  alias CodingAgent.UI.Format

  @min_width 38
  @max_width 56
  @width_ratio 0.35
  # Below this terminal width the panel is dropped and the content column
  # takes the whole screen; the content column itself never goes below
  # @min_content_width.
  @sidebar_min_screen 64
  @min_content_width 20
  @default_width @min_width
  @label_width 10
  @todo_cap 8
  @subagent_cap 8
  @row_labels [
    "project",
    "topic",
    "cwd",
    "sandbox",
    "sandboxes",
    "session",
    "agent",
    "model",
    "provider",
    "health",
    "effort",
    "catalog",
    "tokens in",
    "cached in",
    "tokens out",
    "context",
    "soft at",
    "hard at",
    "last round",
    "cost",
    "credits"
  ]
  @title_class "text-primary"
  @value_class "text-muted"
  @heading_class "bold text-primary"

  @type t :: %__MODULE__{
          workspace: String.t() | nil,
          workspace_kind: :gitspace | :directory | nil,
          workspace_project: String.t() | nil,
          workspace_topic: String.t() | nil,
          workspace_root: String.t() | nil,
          sandbox: String.t() | nil,
          sandboxes: [map()],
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

  defstruct workspace: nil,
            workspace_kind: nil,
            workspace_project: nil,
            workspace_topic: nil,
            workspace_root: nil,
            sandbox: nil,
            sandboxes: [],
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

  @doc "The default width when no terminal size is known."
  @spec default_width() :: pos_integer()
  def default_width, do: @default_width

  @doc """
  The responsive panel width for a terminal: 35% of the screen, clamped to
  38..56 columns.
  """
  @spec width_for(pos_integer() | nil) :: pos_integer()
  def width_for(screen_width) when is_integer(screen_width) and screen_width > 0 do
    screen_width
    |> Kernel.*(@width_ratio)
    |> round()
    |> max(@min_width)
    |> min(@max_width)
  end

  def width_for(_screen_width), do: @default_width

  @typedoc """
  The horizontal split for one terminal width.

    * `sidebar?` — the panel is shown at all: the user wants it AND the
      terminal is wide enough to leave a usable content column.
    * `sidebar` — its column width (0 when hidden).
    * `content` — what is left for the transcript/deck, never below
      `#{@min_content_width}` so a narrow terminal still renders something.
  """
  @type widths :: %{
          sidebar?: boolean(),
          sidebar: non_neg_integer(),
          content: pos_integer()
        }

  @doc """
  The one place the sidebar/content split is computed (screen width in, the
  user's sidebar toggle, three widths out).

  Every view that needs the content width asks here: `render/1`, the
  transcript height, the markdown width and the overlay width all used to
  carry their own copy of this arithmetic plus the `#{@sidebar_min_screen}`
  threshold.
  """
  @spec layout_widths(pos_integer() | nil, boolean()) :: widths
  def layout_widths(screen_width, sidebar_requested? \\ true)

  def layout_widths(screen_width, sidebar_requested?)
      when is_integer(screen_width) and screen_width > 0 do
    sidebar? = sidebar_requested? and screen_width >= @sidebar_min_screen
    sidebar = if sidebar?, do: width_for(screen_width), else: 0

    %{
      sidebar?: sidebar?,
      sidebar: sidebar,
      content: max(screen_width - sidebar, @min_content_width)
    }
  end

  def layout_widths(_screen_width, sidebar_requested?) do
    layout_widths(@sidebar_min_screen, sidebar_requested?)
  end

  @spec new(keyword()) :: t()
  def new(opts) do
    opts
    |> Keyword.put_new(:usage, Usage.new())
    |> Keyword.put_new(:timing, Timing.new())
    |> then(&struct!(__MODULE__, &1))
  end

  @doc "The full panel lines, top group followed by bottom group."
  @spec lines(t()) :: [String.t()]
  def lines(%__MODULE__{} = panel) do
    width = content_width(panel)
    top_lines(panel, width) ++ [""] ++ bottom_lines(panel, width)
  end

  @doc "The full panel lines with styled title/value segments."
  @spec styled_lines(t()) :: [map()]
  def styled_lines(%__MODULE__{} = panel), do: panel |> lines() |> Enum.map(&style_line/1)

  @doc "Top and bottom groups padded to exactly `height` lines so the lower group sits at the bottom."
  @spec panel_lines(t(), pos_integer()) :: [String.t()]
  def panel_lines(%__MODULE__{} = panel, height) when is_integer(height) and height > 0 do
    width = content_width(panel)
    top = top_lines(panel, width)
    bottom = bottom_lines(panel, width)
    gap = height - length(top) - length(bottom)

    cond do
      gap >= 0 ->
        top ++ List.duplicate("", gap) ++ bottom

      length(bottom) >= height ->
        Enum.take(bottom, height)

      true ->
        top = Enum.take(top, height - length(bottom))
        top ++ bottom
    end
  end

  def panel_lines(%__MODULE__{} = panel, _height), do: lines(panel)

  @doc "`panel_lines/2` with styled title/value segments."
  @spec panel_styled_lines(t(), pos_integer()) :: [map()]
  def panel_styled_lines(%__MODULE__{} = panel, height) do
    panel |> panel_lines(height) |> Enum.map(&style_line/1)
  end

  @doc "Identity/configuration group anchored at the top of the sidebar."
  @spec top_lines(t(), pos_integer() | nil) :: [String.t()]
  def top_lines(%__MODULE__{} = panel, width \\ nil) do
    width = width || content_width(panel)

    identity(panel, width) ++
      provider_line(panel, width) ++
      subagent_section(panel, width) ++
      todo_section(panel, width) ++
      config_lines(panel, width)
  end

  @doc "Measurements/input-reaction group anchored near the composer."
  @spec bottom_lines(t(), pos_integer() | nil) :: [String.t()]
  def bottom_lines(%__MODULE__{} = panel, width \\ nil) do
    width = width || content_width(panel)
    figures(panel, width) ++ money_section(panel, width) ++ help()
  end

  defp content_width(panel), do: max(panel.width - 2, 8)

  defp identity(panel, width) do
    sandbox = sandbox_rows(panel, width)

    workspace_context_rows(panel, width) ++
      sandbox ++
      row_lines("session", String.slice(to_string(panel.session_id), 0, 22), width) ++
      agent_rows(panel.running_agent, panel.next_agent, panel.busy?, width) ++
      model_rows(panel.model, width)
  end

  defp workspace_context_rows(%{workspace_kind: :directory} = panel, width) do
    root = panel.workspace_root || panel.workspace
    available = max(width - @label_width - 1, 8)
    row_lines("cwd", Format.short_path(root, available), width)
  end

  defp workspace_context_rows(panel, width) do
    cond do
      is_binary(panel.workspace_project) or is_binary(panel.workspace_topic) ->
        project_rows = row_lines("project", panel.workspace_project, width)

        topic_rows =
          if is_binary(panel.workspace_topic),
            do: row_lines("topic", panel.workspace_topic, width),
            else: []

        project_rows ++ topic_rows

      true ->
        {project, topic} = split_workspace(panel.workspace)
        topic_rows = if is_binary(topic), do: row_lines("topic", topic, width), else: []
        row_lines("project", project, width) ++ topic_rows
    end
  end

  defp sandbox_rows(%{sandboxes: [_ | _] = sandboxes}, width) when length(sandboxes) > 1 do
    row_lines("sandboxes", "#{length(sandboxes)} repos", width) ++
      Enum.flat_map(sandboxes, fn sandbox ->
        label = sandbox[:repo] || sandbox[:id] || "sandbox"
        mode = if sandbox[:read_only], do: "ro", else: "rw"
        # One compact badge per repo; branch context belongs in `/where`
        # and approvals, not in the narrow sidebar where a long branch wraps
        # the whole block.
        fit_line("  #{label} (#{mode})", width)
      end)
  end

  defp sandbox_rows(%{sandbox: sandbox}, width) when is_binary(sandbox) and sandbox != "",
    do: row_lines("sandbox", sandbox, width)

  defp sandbox_rows(%{sandboxes: [single | _]}, width) do
    row_lines("sandbox", single[:repo] || single[:id] || "sandbox", width)
  end

  defp sandbox_rows(_panel, _width), do: []

  defp split_workspace(workspace) when is_binary(workspace) and workspace != "" do
    case String.split(workspace, "@", parts: 2) do
      [project, topic] when topic != "" -> {project, topic}
      [project] -> {project, nil}
    end
  end

  defp split_workspace(_), do: {nil, nil}

  defp agent_rows(running, next_agent, busy?, width) do
    cond do
      not busy? ->
        row_lines("agent", next_agent, width)

      is_binary(running) and is_binary(next_agent) and running != next_agent ->
        row_lines("agent", "#{running} running", width) ++
          row_lines("", "#{next_agent} next", width)

      is_binary(running) ->
        row_lines("agent", "#{running} running", width)

      is_binary(next_agent) ->
        row_lines("agent", "#{next_agent} next", width)

      true ->
        row_lines("agent", nil, width)
    end
  end

  defp model_rows(model, width) do
    case split_model_spec(model) do
      {id, nil} ->
        row_lines("model", id, width)

      {id, provider} ->
        row_lines("model", id, width) ++ row_lines("provider", provider, width)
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

  defp provider_line(%{provider_down?: true}, width),
    do: row_lines("health", "✖ unavailable", width)

  defp provider_line(_, _width), do: []

  defp subagent_section(panel, width) do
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
          Enum.flat_map(shown, fn {id, c} ->
            marker = if id == panel.active_tab, do: "▸ ", else: "· "

            fit_line(
              "#{marker}#{Map.get(c, :agent) || "?"} · #{Map.get(c, :model) || "-"}",
              width
            )
          end) ++
          if hidden > 0, do: ["… +#{hidden} more"], else: []
    end
  end

  defp todo_section(%__MODULE__{todos: []}, _width), do: []

  defp todo_section(%__MODULE__{todos: todos}, width) when is_list(todos) do
    shown = Enum.take(todos, @todo_cap)
    hidden = max(length(todos) - @todo_cap, 0)

    [""] ++
      ["todo"] ++
      Enum.flat_map(shown, &fit_line(todo_line(&1), width)) ++
      if hidden > 0, do: ["… +#{hidden} more"], else: []
  end

  defp todo_section(_, _width), do: []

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

  defp config_lines(panel, width) do
    [""] ++
      row_lines("effort", Format.effort_name(panel.effort), width) ++
      catalog_row(panel.window_source, width)
  end

  defp figures(panel, width) do
    usage = panel.usage || Usage.new()
    last_in = Usage.last_input_tokens(usage)
    window = max(panel.window || 0, 1)
    pct = trunc(last_in * 100 / window)

    fallback? = panel.window_source == :fallback
    soft_suffix = if fallback?, do: " tok (assumed)", else: " tok"

    row_lines("tokens in", Format.k(Usage.input_tokens(usage)), width) ++
      cached_row(usage, width) ++
      row_lines("tokens out", Format.k(Usage.output_tokens(usage)), width) ++
      row_lines("context", "#{Format.k(last_in)} (#{pct}% win)", width) ++
      row_lines("soft at", "#{Format.k(panel.soft || 0)}#{soft_suffix}", width) ++
      row_lines("hard at", "#{Format.k(panel.hard || 0)} tok", width) ++
      last_round_row(panel.timing, width)
  end

  defp cached_row(usage, width) do
    case Usage.cached_tokens(usage) do
      0 ->
        []

      cached ->
        suffix =
          case Usage.cache_hit_ratio(usage) do
            nil -> ""
            ratio -> " (#{round(ratio * 100)}% hit)"
          end

        row_lines("cached in", "#{Format.k(cached)}#{suffix}", width)
    end
  end

  defp last_round_row(%Timing{last: nil}, _width), do: []
  defp last_round_row(nil, _width), do: []

  defp last_round_row(%Timing{last: round}, width) do
    row_lines(
      "last round",
      "#{Timing.format_ms(round.llm_ms)} + #{Timing.format_ms(round.tool_ms)}",
      width
    )
  end

  defp last_round_row(_, _width), do: []

  defp catalog_row(source, _width) when source in [nil, :configured, :loading], do: []

  defp catalog_row(_source, width), do: row_lines("catalog", Catalog.snapshot_age(), width)

  defp money_section(panel, width) do
    usage = panel.usage || Usage.new()

    case Format.money_rows(usage) do
      [] -> []
      rows -> Enum.flat_map(rows, fn {label, value} -> row_lines(label, value, width) end)
    end
  end

  defp row_lines(label, value, width) do
    label = to_string(label)
    value = normalize_value(value)
    line = String.pad_trailing(label, @label_width) <> " " <> value

    cond do
      BackBreeze.Utils.string_length(line) <= width ->
        [line]

      label == "" ->
        indent = String.duplicate(" ", @label_width + 1)
        indent_value_lines(value, width, indent)

      true ->
        [label] ++ indent_value_lines(value, width, "  ")
    end
  end

  defp normalize_value(value) when is_nil(value) or value == "", do: "-"
  defp normalize_value(value), do: to_string(value)

  defp indent_value_lines(value, width, indent) do
    available = max(width - BackBreeze.Utils.string_length(indent), 1)

    value
    |> wrap_value(available)
    |> Enum.map(&(indent <> &1))
  end

  defp fit_line(text, width) do
    text = to_string(text)

    if BackBreeze.Utils.string_length(text) <= width do
      [text]
    else
      wrap_value(text, width)
    end
  end

  defp style_line(""), do: %{parts: []}

  defp style_line("/sidebar hides") do
    %{
      parts: [
        %{class: "text-accent bold", text: "/sidebar"},
        %{class: "text", text: " hides"}
      ]
    }
  end

  defp style_line(line) when line in ["sandboxes", "subagents", "todo"],
    do: %{parts: [%{class: @heading_class, text: line}]}

  defp style_line(line) do
    cond do
      String.starts_with?(line, " ") ->
        %{parts: [%{class: @value_class, text: line}]}

      label = row_prefix(line) ->
        value = String.slice(line, 11, max(String.length(line) - 11, 0))
        parts = [%{class: @title_class, text: label}]
        parts = if value == "", do: parts, else: parts ++ [%{class: @value_class, text: value}]
        %{parts: parts}

      line in @row_labels ->
        %{parts: [%{class: @title_class, text: line}]}

      true ->
        %{parts: [%{class: @value_class, text: line}]}
    end
  end

  defp row_prefix(line) do
    if String.length(line) > 11 do
      label = line |> String.slice(0, 10) |> String.trim_trailing()
      separator = String.slice(line, 10, 1)

      if label in @row_labels and separator == " " do
        String.slice(line, 0, 11)
      end
    end
  end

  defp help do
    ["", "/sidebar hides"]
  end

  # Break at path/word-ish separators first so long workspace and path values
  # stay readable; only split mid-token when a single token exceeds the width.
  defp wrap_value(value, width) do
    width = max(width, 1)

    value
    |> to_string()
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      line
      |> tokens()
      |> Enum.reduce([], &place_token(&2, &1, width))
      |> Enum.map(&String.trim_trailing/1)
      |> Enum.reject(&(&1 == ""))
      |> case do
        [] -> [""]
        lines -> lines
      end
    end)
  end

  defp tokens(text) do
    case Regex.scan(~r/[^\/@\-\s]+[\/@\-\s]*|[\/@\-\s]+/u, text) |> List.flatten() do
      [] -> if text == "", do: [], else: [text]
      tokens -> tokens
    end
  end

  defp place_token([], token, width), do: split_oversized(token, width)

  defp place_token(lines, token, width) do
    {init, [current]} = Enum.split(lines, -1)
    candidate = current <> token

    if BackBreeze.Utils.string_length(candidate) <= width do
      init ++ [candidate]
    else
      init ++ [String.trim_trailing(current)] ++ split_oversized(token, width)
    end
  end

  defp split_oversized(text, width) do
    text
    |> String.graphemes()
    |> Enum.reduce([], fn grapheme, lines ->
      case lines do
        [] ->
          [grapheme]

        _ ->
          {init, [current]} = Enum.split(lines, -1)
          candidate = current <> grapheme

          if BackBreeze.Utils.string_length(candidate) <= width do
            init ++ [candidate]
          else
            init ++ [current, grapheme]
          end
      end
    end)
    |> case do
      [] -> [""]
      lines -> lines
    end
  end
end
