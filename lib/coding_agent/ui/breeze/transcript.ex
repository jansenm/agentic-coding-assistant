# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.Transcript do
  @moduledoc """
  Transcript entry formatting for the Breeze TUI (ADR 056).

  Inline mode appends completed entries to terminal scrollback; panel mode
  renders the bounded transcript list for tests/storybook. Both use the same
  role labels and colours.
  """

  @type role :: :user | :assistant | :reasoning | :tool | :info | :summary | :handoff
  @type entry :: %{role: role(), text: String.t(), label: String.t() | nil}

  @markdown_roles [:assistant, :reasoning, :summary]

  @spec format_for_scrollback(entry() | map()) :: String.t()
  def format_for_scrollback(%{text: text} = entry) do
    role = Map.get(entry, :role, :info)
    label = Map.get(entry, :label) || entry_label(role, Map.get(entry, :agent))
    color = role_color(role)

    IO.ANSI.format(
      [:reset, color, :bright, label, :reset, "  ", text, "\n"],
      true
    )
    |> IO.iodata_to_binary()
  end

  @doc """
  Render markdown for a transcript entry as Breeze text spans, stripping the
  leading `#` marker from headings while preserving Breeze's heading style.
  Reasoning entries use the muted variant: no heading/code colour pops out,
  and every span is italic so thinking stays visually subordinate to the
  agent's actual answer.
  """
  @spec render_markdown(String.t(), pos_integer(), role() | nil) :: [BackBreeze.TextSpan.t()]
  def render_markdown(text, width, role \\ nil) do
    spans =
      text
      |> Breeze.Markdown.render(width)
      |> Enum.map(fn
        %BackBreeze.TextSpan{style: %{background_color: 3}, text: span_text} = span ->
          stripped = Regex.replace(~r/^#+\s*/, span_text, "")
          padding = String.length(span_text) - String.length(stripped)

          %{span | text: stripped <> String.duplicate(" ", max(padding, 0))}

        span ->
          span
      end)

    if role == :reasoning, do: Enum.map(spans, &mute_span/1), else: spans
  end

  defp mute_span(%BackBreeze.TextSpan{style: style} = span) do
    style =
      style
      |> Map.drop([:foreground_color, :background_color])
      |> Map.put(:italic, true)

    %{span | style: style}
  end

  @spec panel_view(entry() | map(), pos_integer() | nil) :: map()
  def panel_view(entry, markdown_width \\ nil)

  def panel_view(%{text: text} = entry, markdown_width) do
    role = Map.get(entry, :role, :info)
    markdown? = role in @markdown_roles and is_integer(markdown_width) and markdown_width > 0

    markdown_spans =
      if markdown? do
        case Map.get(entry, :markdown_cache) do
          %{width: ^markdown_width, spans: spans} -> spans
          _ -> render_markdown(text, markdown_width, role)
        end
      end

    %{
      label: Map.get(entry, :label) || entry_label(role, Map.get(entry, :agent)),
      text: text,
      label_class: role_label_class(role),
      body_class: role_body_class(role),
      markdown?: markdown?,
      markdown_width: markdown_width,
      markdown_spans: markdown_spans
    }
  end

  @spec from_display(map()) :: entry()
  def from_display(%{kind: kind, text: text} = row) do
    seq = Map.get(row, :seq)
    base = %{role: map_kind(kind), text: text, id: "display-#{seq}"}

    base =
      case Map.get(row, :agent) do
        agent when is_binary(agent) and agent != "" -> Map.put(base, :agent, agent)
        _ -> base
      end

    case kind do
      :tool ->
        label =
          case Map.get(row, :meta) do
            {:tool, name, _args} -> "tool · #{name}"
            {:tool, name} -> "tool · #{name}"
            _ -> "tool"
          end

        base
        |> Map.put(:label, label)
        |> Map.put(:id, "tool-display-#{seq}")

      _ ->
        base
    end
  end

  defp entry_label(:user, agent) when is_binary(agent) and agent != "",
    do: "you → #{agent}"

  defp entry_label(:assistant, agent) when is_binary(agent) and agent != "", do: agent
  defp entry_label(:assistant, _agent), do: "agent"
  defp entry_label(role, _agent), do: role_label(role)

  @spec role_label(role()) :: String.t()
  def role_label(:user), do: "you"
  def role_label(:assistant), do: "agent"
  def role_label(:reasoning), do: "thinking"
  def role_label(:tool), do: "tool"
  def role_label(:info), do: "info"
  def role_label(:summary), do: "summary"
  def role_label(:handoff), do: "handoff"
  def role_label(_), do: "info"

  defp map_kind(:user), do: :user
  defp map_kind(:assistant), do: :assistant
  defp map_kind(:reasoning), do: :reasoning
  defp map_kind(:tool), do: :tool
  defp map_kind(:summary), do: :summary
  defp map_kind(:handoff), do: :handoff
  defp map_kind(_), do: :info

  defp role_color(:user), do: :cyan
  defp role_color(:assistant), do: :green
  defp role_color(:reasoning), do: :yellow
  defp role_color(:tool), do: :magenta
  defp role_color(:info), do: :blue
  defp role_color(:summary), do: :cyan
  defp role_color(:handoff), do: :cyan
  defp role_color(_), do: :blue

  defp role_label_class(:user), do: "bold text-primary"
  defp role_label_class(:assistant), do: "bold text-success"
  defp role_label_class(:reasoning), do: "italic text-muted"
  defp role_label_class(:tool), do: "bold text-accent"
  defp role_label_class(:summary), do: "bold text-primary"
  defp role_label_class(:handoff), do: "bold text-primary"
  defp role_label_class(_), do: "text-primary"

  defp role_body_class(:reasoning), do: "text-muted"
  defp role_body_class(:tool), do: "text-muted"
  defp role_body_class(_), do: "text"
end
