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

  @spec format_for_scrollback(entry() | map()) :: String.t()
  def format_for_scrollback(%{text: text} = entry) do
    role = Map.get(entry, :role, :info)
    label = Map.get(entry, :label) || role_label(role)
    color = role_color(role)

    IO.ANSI.format(
      [:reset, color, :bright, label, :reset, "  ", text, "\n"],
      true
    )
    |> IO.iodata_to_binary()
  end

  @spec panel_view(entry() | map()) :: map()
  def panel_view(%{text: text} = entry) do
    role = Map.get(entry, :role, :info)

    %{
      label: Map.get(entry, :label) || role_label(role),
      text: text,
      label_class: role_label_class(role),
      body_class: role_body_class(role)
    }
  end

  @spec from_display(map()) :: entry()
  def from_display(%{kind: kind, text: text} = row) do
    base = %{role: map_kind(kind), text: text}

    case kind do
      :tool ->
        label =
          case Map.get(row, :meta) do
            {:tool, name, _args} -> "tool · #{name}"
            {:tool, name} -> "tool · #{name}"
            _ -> "tool"
          end

        Map.put(base, :label, label)

      _ ->
        base
    end
  end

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
  defp role_label_class(:reasoning), do: "italic text-warning"
  defp role_label_class(:tool), do: "bold text-accent"
  defp role_label_class(:summary), do: "bold text-primary"
  defp role_label_class(:handoff), do: "bold text-primary"
  defp role_label_class(_), do: "text-primary"

  defp role_body_class(:reasoning), do: "text-muted"
  defp role_body_class(:tool), do: "text-muted"
  defp role_body_class(_), do: "text"
end
