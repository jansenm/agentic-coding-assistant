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

  @doc """
  The same line laid out over as many rows as `width` needs.

  A question or an option label longer than the dialog used to be cut at the
  right edge with an ellipsis, so the half that decides the answer fell off
  the screen. Continuation rows get `:indent` cells of leading space, which
  keeps a long option's text under its own number instead of under the next
  one.

  A single word wider than the whole row is left as it is here and cut by
  `fit_line/2` afterwards — the one case where truncation is still the honest
  answer.
  """
  @spec wrap_line(line() | String.t(), pos_integer(), keyword()) :: [line()]
  def wrap_line(line, width, opts \\ []) when is_integer(width) and width > 0 do
    indent = opts |> Keyword.get(:indent, 0) |> max(0) |> min(width - 1)
    normalized = normalize_line(line)

    if spans_width(normalized.spans) <= width do
      [normalized]
    else
      {rows, current} =
        normalized.spans
        |> pieces()
        |> Enum.reduce({[], []}, fn piece, acc -> place(piece, acc, width, indent) end)

      rows
      |> Enum.reverse([current])
      |> Enum.with_index()
      |> Enum.map(fn {spans, index} -> line(indent_row(spans, index, indent)) end)
    end
  end

  @doc "Every line in `lines`, wrapped to `width` (see `wrap_line/3`)."
  @spec wrap_lines([term()], pos_integer(), keyword()) :: [line()]
  def wrap_lines(lines, width, opts \\ []) when is_list(lines) do
    Enum.flat_map(lines, &wrap_line(&1, width, opts))
  end

  @doc """
  Renders `text` as markdown and hands it back as dialog lines.

  The `question` tool's schema promises the question text is rendered as
  markdown, and it was not: the overlay built plain spans from the raw string,
  so `**bold**` and backticks reached the human literally. `Breeze.Markdown`
  is the renderer the transcript already uses; this is the translation of its
  spans into the dialog line model — one adapter, not a second markdown
  implementation.
  """
  @spec markdown_lines(String.t(), pos_integer()) :: [line()]
  def markdown_lines(text, width) when is_binary(text) and is_integer(width) and width > 0 do
    text
    |> Breeze.Markdown.render(width)
    |> markdown_rows()
  end

  defp markdown_rows(spans) do
    spans
    |> Enum.flat_map(fn span ->
      span.text
      |> String.split("\n", trim: false)
      |> Enum.map(&span(&1, markdown_class(span.style)))
      |> Enum.intersperse(:newline)
    end)
    |> Enum.chunk_by(&(&1 == :newline))
    |> Enum.reject(&(&1 == [:newline]))
    |> Enum.map(fn spans -> line(Enum.reject(spans, &(&1 == :newline))) end)
  end

  # `Breeze.Markdown` emits ANSI-derived style maps, not classes: a heading
  # carries a background colour, inline code a cyan foreground.
  defp markdown_class(style) do
    cond do
      Map.get(style, :background_color) -> "bold text-warning"
      Map.get(style, :bold) -> "bold"
      Map.get(style, :foreground_color) == 6 -> "text-accent"
      true -> nil
    end
  end

  defp pieces(spans) do
    Enum.flat_map(spans, fn span ->
      span.text
      |> String.split("\n", trim: false)
      |> Enum.map(fn segment ->
        segment
        |> String.split(~r/( +)/, include_captures: true, trim: true)
        |> Enum.map(&{span.class, &1})
      end)
      |> Enum.intersperse([:break])
      |> List.flatten()
    end)
  end

  defp place(:break, {rows, current}, _width, _indent), do: {[current | rows], []}

  defp place({class, text}, {rows, current}, width, indent) do
    size = BackBreeze.Utils.string_length(text)
    used = spans_width(current)

    cond do
      size == 0 -> {rows, current}
      used == 0 -> {rows, current ++ [span(text, class)]}
      used + size <= width -> {rows, current ++ [span(text, class)]}
      true -> place({class, text}, {[current | rows], []}, width, indent)
    end
  end

  defp indent_row(spans, 0, _indent), do: spans
  defp indent_row(spans, _index, 0), do: spans
  defp indent_row(spans, _index, indent), do: [span(String.duplicate(" ", indent), nil) | spans]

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
