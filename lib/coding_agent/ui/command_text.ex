# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.CommandText do
  @moduledoc """
  Lays a shell command out for READING, not for running.

  A command line is built in layers — `cd` into the checkout, `env -i` a
  constructed environment, then the command itself — and the layer that
  matters ends up at the right edge, where a narrow pane cuts it off. The
  tool a human is asked to approve is then unreadable exactly where it
  counts.

  So each operator gets its own line with a trailing ` \\` and the next layer
  is indented one step further:

      cd /work/agent-workspace/main && \\
         env -i HOME=/home/u PATH=/usr/bin \\
           git fetch --prune

  The important part ends up on a line of its own, so a pane too narrow for
  the first line no longer hides it.

  This is a display heuristic, not a shell parser: it splits on `&&`, `||`,
  `|` and `;` at top level (quotes are respected, nesting is not), lifts the
  assignments of an `env` call onto their own line, and wraps what is still
  too long. The text a tool RUNS never passes through here.
  """

  @operators ["&&", "||", ";", "|"]
  @indent 3
  @max_indent 9
  @default_width 72
  @min_budget 32

  @doc """
  The command as display lines: one per shell layer, indented by depth and
  wrapped to `width` where a layer is still too long.
  """
  @spec lines(String.t() | nil, pos_integer()) :: [String.t()]
  def lines(text, width \\ @default_width)

  def lines(nil, _width), do: []
  def lines("", _width), do: []

  def lines(text, width) when is_binary(text) and is_integer(width) and width > 0 do
    case String.trim(text) do
      "" ->
        []

      trimmed ->
        trimmed
        |> segments()
        |> Enum.with_index()
        |> Enum.flat_map(fn {{segment, op}, index} -> render(segment, op, index, width) end)
    end
  end

  def lines(other, _width), do: [to_string(other)]

  @doc """
  The same layout as one string, for callers that own a single span.
  """
  @spec text(String.t() | nil, pos_integer()) :: String.t()
  def text(value, width \\ @default_width), do: lines(value, width) |> Enum.join("\n")

  # -- segmentation ------------------------------------------------------------

  # `{text, op}` per layer, `op` being the operator that FOLLOWS the layer
  # (`nil` for the last one). Quotes are tracked so a `|` inside a pattern
  # does not split the command.
  defp segments(text), do: walk(text, "", nil, [])

  defp walk("", current, _quote, acc), do: Enum.reverse([{String.trim(current), nil} | acc])

  defp walk(<<q::utf8, rest::binary>>, current, nil, acc) when q in [?', ?"] do
    walk(rest, <<current::binary, q::utf8>>, q, acc)
  end

  defp walk(<<q::utf8, rest::binary>>, current, q, acc) do
    walk(rest, <<current::binary, q::utf8>>, nil, acc)
  end

  # A backslash escapes the next byte outside single quotes — keep the pair
  # together so `\;` is never read as a separator.
  defp walk(<<?\\, c::utf8, rest::binary>>, current, q, acc) when q != ?' do
    walk(rest, current <> <<?\\, c::utf8>>, q, acc)
  end

  defp walk(text, current, nil, acc) do
    case match_operator(text) do
      nil ->
        <<c::utf8, rest::binary>> = text
        walk(rest, current <> <<c::utf8>>, nil, acc)

      {op, rest} ->
        walk(rest, "", nil, [{String.trim(current), op} | acc])
    end
  end

  # Inside a quote there is no operator: copy the byte through verbatim.
  defp walk(<<c::utf8, rest::binary>>, current, quote, acc) do
    walk(rest, current <> <<c::utf8>>, quote, acc)
  end

  defp match_operator(text) do
    Enum.find_value(@operators, fn op ->
      if String.starts_with?(text, op) do
        {op, binary_part(text, byte_size(op), byte_size(text) - byte_size(op))}
      end
    end)
  end

  # -- rendering ---------------------------------------------------------------

  defp render(segment, op, index, width) do
    indent = String.duplicate(" ", min(index * @indent, @max_indent))

    segment
    |> parts()
    |> Enum.map(fn {text, depth} ->
      text
      |> wrap(max(width - byte_size(indent) - depth * @indent, @min_budget))
      |> Enum.map(&(String.duplicate(" ", depth * @indent) <> &1))
    end)
    |> List.flatten()
    |> put_continuations(op)
    |> Enum.map(&(indent <> &1))
  end

  # An `env` call is a layer of its own: the assignments are setup, the rest
  # is the command the human is actually approving — so the tail sits one
  # step deeper, where the eye lands first.
  defp parts("env " <> rest) do
    case split_env(rest) do
      {[], tail} -> [{"env " <> tail, 0}]
      {prefix, []} -> [{"env " <> Enum.join(prefix, " "), 0}]
      {prefix, tail} -> [{"env " <> Enum.join(prefix, " "), 0}, {Enum.join(tail, " "), 1}]
    end
  end

  defp parts(segment), do: [{segment, 0}]

  defp split_env(rest) do
    rest
    |> String.split(" ", trim: true)
    |> Enum.split_while(fn token ->
      String.starts_with?(token, "-") or String.contains?(token, "=")
    end)
  end

  defp wrap(text, budget) when byte_size(text) <= budget, do: [text]

  defp wrap(text, budget) do
    text
    |> String.split(" ")
    |> Enum.reduce({[], ""}, fn word, {lines, current} ->
      candidate = if current == "", do: word, else: current <> " " <> word

      if byte_size(candidate) <= budget or current == "" do
        {lines, candidate}
      else
        {lines ++ [current], word}
      end
    end)
    |> then(fn {lines, current} -> lines ++ [current] end)
  end

  # Every line but the last of a segment continues with a `\`; the last one
  # carries the operator that opens the next layer.
  defp put_continuations(lines, op) do
    last = length(lines) - 1

    lines
    |> Enum.with_index()
    |> Enum.map(fn {line, index} ->
      cond do
        index < last -> trim_trailing(line) <> " \\"
        is_binary(op) -> trim_trailing(line) <> " " <> op <> " \\"
        true -> trim_trailing(line)
      end
    end)
  end

  defp trim_trailing(line), do: String.trim_trailing(line)
end
