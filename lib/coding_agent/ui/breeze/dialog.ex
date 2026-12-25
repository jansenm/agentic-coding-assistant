# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.Dialog do
  @moduledoc """
  Shared building blocks for overlay dialogs: styled lines, spans and the
  bottom-anchored shortcut bar.

  Overlays used to be plain strings rendered uniformly as `text-muted`. A
  dialog line is now a map with a list of spans:

      %{class: nil, spans: [%{class: "text-primary", text: "Sessions"}]}

  Plain strings still normalize to a muted line, so unmigrated overlays
  keep working. The shortcut rows mirror `Breeze.Blocks.keybinding_bar`:
  the key is `text-accent bold`, the label follows with a space, and items
  are separated by a muted middle dot (` · `).
  """

  @key_class "text-accent bold"
  @label_class "text"
  @muted_class "text-muted"
  @separator " · "
  @separator_width 3

  @type span :: %{text: String.t(), class: String.t() | nil}
  @type line :: %{spans: [span()], class: String.t() | nil}
  @type keybinding :: %{key: String.t(), label: String.t()}

  @doc "A styled span."
  @spec span(String.t() | term(), String.t() | nil) :: span()
  def span(text, class \\ nil) do
    %{text: to_string(text), class: class}
  end

  @doc "A styled dialog line."
  @spec line([span()], keyword()) :: line()
  def line(spans, opts \\ []) when is_list(spans) do
    %{class: Keyword.get(opts, :class), spans: Enum.map(spans, &normalize_span/1)}
  end

  @doc "A blank line."
  @spec blank() :: line()
  def blank, do: line([])

  @doc "A plain muted line (the compatibility shape for unmigrated overlays)."
  @spec plain(String.t() | term()) :: line()
  def plain(text), do: line([span(text, @muted_class)])

  @doc "A bold primary heading line."
  @spec heading(String.t()) :: line()
  def heading(text), do: line([span(text, "bold text-primary")])

  @doc "A label/value meta line."
  @spec meta(String.t(), String.t() | term(), keyword()) :: line()
  def meta(label, value, opts \\ []) do
    value_class = Keyword.get(opts, :value_class, "text")
    line([span(label, "text-primary"), span(" ", nil), span(value, value_class)])
  end

  @doc "Normalizes a string or line map into the internal line shape."
  @spec normalize_line(String.t() | line() | map() | nil) :: line()
  def normalize_line(nil), do: blank()
  def normalize_line(text) when is_binary(text), do: plain(text)

  def normalize_line(%{spans: spans} = line) when is_list(spans) do
    %{class: Map.get(line, :class), spans: Enum.map(spans, &normalize_span/1)}
  end

  def normalize_line(%{text: text} = line) do
    line([span(text, Map.get(line, :class) || @muted_class)])
  end

  def normalize_line(other), do: plain(other)

  @doc "Normalizes a list of overlay lines."
  @spec normalize_lines([term()]) :: [line()]
  def normalize_lines(lines) when is_list(lines), do: Enum.map(lines, &normalize_line/1)

  @doc """
  Fits one line to `width` terminal cells, truncating spans and appending an
  ellipsis when needed. Keeps the line model intact for the renderer.
  """
  @spec fit_line(line(), pos_integer()) :: line()
  def fit_line(%{spans: spans} = line, width) when is_integer(width) and width > 0 do
    total = spans_width(spans)

    if total <= width do
      map_line_class(line, spans)
    else
      {kept, _left} = truncate_spans(spans, max(width - 1, 0))
      ellipsis = %{text: "…", class: ellipsis_class(spans)}
      map_line_class(line, kept ++ [ellipsis])
    end
  end

  def fit_line(other, width), do: fit_line(normalize_line(other), width)

  @doc "The visible width of a line."
  @spec line_width(line()) :: non_neg_integer()
  def line_width(%{spans: spans}), do: spans_width(spans)
  def line_width(other), do: other |> normalize_line() |> line_width()

  @doc "The visible text of a line (for assertions and fitting)."
  @spec line_text(line()) :: String.t()
  def line_text(%{spans: spans}), do: Enum.map_join(spans, "", & &1.text)
  def line_text(other), do: other |> normalize_line() |> line_text()

  @doc """
  The shortcut bar rows for a dialog footer, without a leading blank line.

  `keybindings` is a list of `%{key: ..., label: ...}` maps (the same shape
  the main view's `keybinding_bar` consumes). Items wrap at `width` cells.
  """
  @spec keybinding_lines([keybinding()], pos_integer()) :: [line()]
  def keybinding_lines(keybindings, width \\ 80) when is_list(keybindings) do
    keybindings
    |> Enum.map(&keybinding_item/1)
    |> chunk_rows(max(width, 10))
    |> Enum.map(fn row ->
      spans =
        row
        |> Enum.map(& &1.spans)
        |> Enum.intersperse([span(@separator, @muted_class)])
        |> List.flatten()

      line(spans)
    end)
  end

  @doc """
  The pinned dialog footer: one blank separator row followed by the wrapped
  shortcut rows. Empty when there are no keybindings.
  """
  @spec footer_lines([keybinding()], pos_integer()) :: [line()]
  def footer_lines([], _width), do: []

  def footer_lines(keybindings, width) do
    [blank() | keybinding_lines(keybindings, width)]
  end

  defp keybinding_item(%{key: key, label: label}) do
    key = to_string(key)
    label = to_string(label || key)

    spans = [
      span(key, @key_class),
      span(" " <> label, @label_class)
    ]

    %{spans: spans, width: String.length(key) + 1 + String.length(label)}
  end

  defp keybinding_item({key, label}), do: keybinding_item(%{key: key, label: label})

  defp chunk_rows(items, width) do
    {rows, current, _used} =
      Enum.reduce(items, {[], [], 0}, fn item, {rows, current, used} ->
        needed =
          if current == [], do: item.width, else: used + @separator_width + item.width

        if current != [] and needed > width do
          {[current | rows], [item], item.width}
        else
          {rows, current ++ [item], needed}
        end
      end)

    case current do
      [] -> Enum.reverse(rows)
      _ -> Enum.reverse([current | rows])
    end
  end

  defp normalize_span(%{text: text} = span) do
    %{text: to_string(text), class: Map.get(span, :class)}
  end

  defp normalize_span(text), do: span(text, nil)

  defp map_line_class(line, spans) do
    %{class: Map.get(line, :class), spans: spans}
  end

  defp spans_width(spans) do
    Enum.reduce(spans, 0, fn span, acc ->
      acc + BackBreeze.Utils.string_length(span.text)
    end)
  end

  defp truncate_spans(spans, width) do
    {kept, left} =
      Enum.reduce_while(spans, {[], width}, fn span, {acc, left} ->
        span_width = BackBreeze.Utils.string_length(span.text)

        cond do
          left <= 0 ->
            {:halt, {acc, 0}}

          span_width <= left ->
            {:cont, {acc ++ [span], left - span_width}}

          true ->
            text = BackBreeze.String.truncate(span.text, left)
            {:halt, {acc ++ [%{span | text: text}], left - BackBreeze.Utils.string_length(text)}}
        end
      end)

    {kept, left}
  end

  defp ellipsis_class([]), do: @muted_class
  defp ellipsis_class(spans), do: List.last(spans).class
end
