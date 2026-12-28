# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.Transcript do
  @moduledoc """
  Transcript entry formatting and pure viewport layout for the Breeze TUI.

  Inline mode appends completed entries to terminal scrollback; panel mode
  renders a line-based, tail-anchored viewport. The scroll model is the one
  from ADR 028, ported to Breeze:

    * heights are measured from the actual wrapped lines (the same
      `BackBreeze.TextLayout` the renderer uses), not estimated;
    * measurement is lazy and tail-first — only the entries needed to cover
      the requested window are measured;
    * the offset counts lines ABOVE the bottom edge (`0` = follow the tail),
      so the viewport can clip entries at both edges line-accurately.

  The rendered viewport paints the exact lines `viewport/4` measured, so
  measurement and paint cannot drift apart.
  """

  alias BackBreeze.{TextLayout, TextSpan}
  alias CodingAgent.UI.Display

  @type role :: :user | :assistant | :reasoning | :tool | :info | :summary | :handoff
  @type entry :: %{role: role(), text: String.t(), label: String.t() | nil}
  @type line :: %{kind: :label | :body | :padding, class: String.t(), spans: [TextSpan.t()]}
  @type selected_entry :: {map(), integer(), pos_integer()}

  @markdown_roles [:assistant, :reasoning, :summary]

  # The dimmed colour class for subordinate content (see
  # `role_body_class/1`): thinking and tool output.
  @dim_class "text-8"

  # Roles whose CONTENT is supporting material, not the answer.
  @dim_roles [:reasoning, :tool]

  @spec format_for_scrollback(entry() | map()) :: String.t()
  def format_for_scrollback(%{text: text} = entry) do
    role = Map.get(entry, :role, :info)
    label = Map.get(entry, :label) || entry_label(role, Map.get(entry, :agent))
    label_style = [role_color(role), :bright]

    # Scrollback is painted by the TERMINAL, not by Breeze, so the `text-8`
    # class does not exist here. Supporting content (thinking, tool output) is
    # dimmed with bright black — the same grey index — while the label keeps
    # the role's own colour so the entry stays identifiable.
    IO.ANSI.format(
      [
        :reset,
        label_style,
        label,
        :reset,
        "  ",
        body_style(role),
        text,
        :reset,
        "\n"
      ],
      true
    )
    |> IO.iodata_to_binary()
  end

  # The body's ANSI prefix: dim for supporting content, nothing (inherit the
  # terminal's default) for the answer itself.
  defp body_style(role) when role in @dim_roles, do: [:black, :bright]
  defp body_style(_role), do: []

  @doc """
  Render markdown for a transcript entry as Breeze text spans, stripping the
  leading `#` marker from headings while preserving Breeze's heading style.
  Reasoning entries use the muted variant: no heading/code colour pops out,
  and every span is italic so thinking stays visually subordinate to the
  agent's actual answer.
  """
  @spec render_markdown(String.t(), pos_integer(), role() | nil, String.t() | nil) ::
          [TextSpan.t()]
  def render_markdown(text, width, role \\ nil, cache_id \\ nil) do
    spans =
      text
      |> markdown_spans(width, cache_id)
      |> Enum.map(fn
        %TextSpan{style: %{background_color: 3}, text: span_text} = span ->
          stripped = Regex.replace(~r/^#+\s*/, span_text, "")
          padding = String.length(span_text) - String.length(stripped)

          %{span | text: stripped <> String.duplicate(" ", max(padding, 0))}

        span ->
          span
      end)

    if role == :reasoning, do: Enum.map(spans, &mute_span/1), else: spans
  end

  defp mute_span(%TextSpan{style: style} = span) do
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
          %{width: ^markdown_width, spans: spans} ->
            spans

          _ ->
            render_markdown(text, markdown_width, role, Map.get(entry, :id))
        end
      end

    %{
      role: role,
      label: Map.get(entry, :label) || entry_label(role, Map.get(entry, :agent)),
      text: text,
      label_class: role_label_class(role),
      body_class: role_body_class(role),
      markdown?: markdown?,
      markdown_width: markdown_width,
      markdown_spans: markdown_spans
    }
  end

  @doc """
  A stored display row as a transcript entry.

  `Store.display/1` returns maps (`%{kind:, text:, seq:, agent:, meta:}`) and
  `Display.child_entries/1` returns tuples; both mean the same transcript
  entry, so both arrive here and the two shapes are decided in one place
  instead of once per caller.
  """
  @spec from_display(map() | Display.entry()) :: entry()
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
            {:tool, name, _args} -> tool_label(name)
            {:tool, name} -> tool_label(name)
            _ -> "tool"
          end

        base
        |> Map.put(:label, label)
        |> Map.put(:id, "tool-display-#{seq}")

      _ ->
        base
    end
  end

  def from_display({:user, text, agent}), do: %{role: :user, text: text, agent: agent}
  def from_display({:assistant, text, agent}), do: %{role: :assistant, text: text, agent: agent}
  def from_display({:info, text, agent}), do: %{role: :info, text: text, agent: agent}
  def from_display({:user, text}), do: %{role: :user, text: text}
  def from_display({:assistant, text}), do: %{role: :assistant, text: text}
  def from_display({:reasoning, text}), do: %{role: :reasoning, text: text}
  def from_display({:info, text}), do: %{role: :info, text: text}
  def from_display({:summary, text}), do: %{role: :summary, text: text}

  def from_display({:tool, id, name, content}),
    do: %{
      role: :tool,
      id: id,
      label: tool_label(name),
      text: content,
      content: content
    }

  # A shape neither the store nor the tab layer promises: keep it visible and
  # recognisable instead of dropping the row.
  def from_display(other), do: %{role: :info, text: inspect(other)}

  @doc "The label a tool entry carries: `tool · <name>`."
  @spec tool_label(String.t()) :: String.t()
  def tool_label(name), do: "tool · #{name}"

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
  # bright black = the terminal's grey (ANSI 8), the inline twin of the
  # panel's `text-8`; thinking must not be as loud as the answer.
  defp role_color(:reasoning), do: :black
  defp role_color(:tool), do: :magenta
  defp role_color(:info), do: :blue
  defp role_color(:summary), do: :cyan
  defp role_color(:handoff), do: :cyan
  defp role_color(_), do: :blue

  defp role_label_class(:user), do: "bold text-primary"
  defp role_label_class(:assistant), do: "bold text-success"
  defp role_label_class(:reasoning), do: "italic " <> @dim_class
  defp role_label_class(:tool), do: "bold text-accent"
  defp role_label_class(:summary), do: "bold text-primary"
  defp role_label_class(:handoff), do: "bold text-primary"
  defp role_label_class(_), do: "text-primary"

  # Supporting content — thinking AND tool output — is subordinate to the
  # answer, and `text-muted` cannot express that: with the default theme
  # (`system16`, no palette probe) `muted` IS
  # the foreground, so the class paints the same colour as `text` and the
  # trace reads as part of the answer (measured: `color(:muted) == 7`,
  # `color(:text) == 7`). ANSI index 8 is the terminal's own grey — dimmer
  # than the body everywhere, theme-independent, and about 80% of the
  # foreground's presence.
  defp role_body_class(:reasoning), do: @dim_class
  defp role_body_class(:tool), do: @dim_class
  defp role_body_class(_), do: "text"

  # -- layout / viewport (ADR 028, ported to Breeze) --------------------------

  @doc """
  Lay out one entry as flat painted lines at `width`.

  The label is one or more wrapped lines, the body is wrapped by the same
  `BackBreeze.TextLayout` the renderer uses, and one blank padding line is
  the entry's air below it (the Breeze entry box's `padding-bottom-1`).
  """
  @spec layout_entry(map(), pos_integer()) :: %{height: pos_integer(), lines: [line()]}
  def layout_entry(entry, width) when is_integer(width) and width > 0 do
    view = panel_view(entry, width)

    label_lines =
      view.label
      |> binary_lines(width)
      |> Enum.map(&line(:label, view.label_class, &1))

    body_lines =
      if view.markdown? do
        view.markdown_spans
        |> span_lines(width)
        |> Enum.map(fn spans -> %{kind: :body, class: view.body_class, spans: spans} end)
      else
        view.text
        |> binary_lines(width)
        |> Enum.map(&line(:body, view.body_class, &1))
      end

    lines = label_lines ++ body_lines ++ [%{kind: :padding, class: "", spans: []}]
    %{height: length(lines), lines: lines}
  end

  defp line(kind, class, text) do
    %{kind: kind, class: class, spans: [TextSpan.new(text, %{})]}
  end

  # The Breeze template trims trailing newlines/spaces from binary content;
  # mirror that here so the measured lines match what the row paints.
  defp binary_lines(text, width) do
    text
    |> to_string()
    |> String.trim_trailing("\n  ")
    |> TextLayout.prepare(width, :auto, 0)
    |> then(fn prepared ->
      TextLayout.visible_lines(prepared, 0, prepared.raw_line_count)
    end)
  end

  defp span_lines(spans, width) do
    prepared = TextLayout.prepare(spans, width, :auto, 0)

    prepared
    |> TextLayout.visible_lines(0, prepared.raw_line_count)
    |> Enum.map(fn segments ->
      Enum.map(segments, fn
        %TextSpan{} = span -> span
        {text, style} -> %TextSpan{text: text, style: style}
      end)
    end)
  end

  @doc "Measured height of one entry at `width` (cached; see ADR 028)."
  @spec height(map(), pos_integer()) :: pos_integer()
  def height(entry, width) when is_integer(width) and width > 0 do
    case cache_key(entry) do
      nil ->
        layout_entry(entry, width).height

      key ->
        hash = content_hash(entry)

        case cache_get(key) do
          {^width, ^hash, measured} ->
            measured

          _ ->
            measured = layout_entry(entry, width).height
            cache_put(key, {width, hash, measured})
            measured
        end
    end
  end

  @doc """
  Eager total height — the test primitive and benchmark baseline (ADR 028).
  Production paths use the lazy tail-first walk in `viewport/4`.
  """
  @spec total_height([map()], pos_integer()) :: non_neg_integer()
  def total_height(entries, width) do
    Enum.reduce(entries, 0, &(&2 + height(&1, width)))
  end

  @doc """
  Viewport model (classic scroll): `offset` counts lines ABOVE the bottom
  edge (`0` = follow the tail). Returns `{clamped_offset, selected}` where
  each selected entry carries its PANE-RELATIVE top row (`0` = the pane's
  first row; negative when the entry starts above the pane and is clipped).

  Measurement is lazy and tail-first: only entries needed to cover
  `offset + height` lines from the tail are measured. When the walk reaches
  the head the accumulated lines ARE the total, so the offset clamps to
  `max(total - height, 0)`.
  """
  @spec viewport([map()], pos_integer(), non_neg_integer(), pos_integer()) ::
          {non_neg_integer(), [selected_entry()]}
  def viewport([], _height, _offset, _width), do: {0, []}

  def viewport(entries, height, offset, width)
      when is_integer(height) and height > 0 and is_integer(width) and width > 0 do
    offset = max(offset, 0)

    {measured, total_or_covered, exhausted?} =
      measure_from_tail(entries, width, offset + height)

    clamped =
      if exhausted? do
        min(offset, max(total_or_covered - height, 0))
      else
        offset
      end

    # Top edge counted from the transcript bottom. Normally the pane is a
    # window of `height` above the bottom at `offset`; when content is
    # shorter than the pane it is the content's own top, so short content
    # sits at the pane top instead of floating at the bottom.
    pane_top =
      if exhausted? do
        min(height + clamped, total_or_covered)
      else
        height + clamped
      end

    selected =
      measured
      |> Enum.filter(fn {_entry, acc, h} -> acc < pane_top and acc + h > pane_top - height end)
      |> Enum.map(fn {entry, acc, h} -> {entry, pane_top - acc - h, h} end)

    {clamped, selected}
  end

  @doc """
  The exact painted lines for a viewport selection returned by
  `viewport/4` — clipped line-accurately at both top and bottom.
  """
  @spec visible_lines([selected_entry()], pos_integer(), pos_integer()) :: [line()]
  def visible_lines(selected, height, width) when is_integer(height) and height > 0 do
    selected
    |> Enum.flat_map(fn {entry, top, _h} ->
      lines = layout_entry(entry, width).lines
      total = length(lines)
      first = max(0, -top)
      last_exclusive = min(total, height - top)

      if first < last_exclusive do
        Enum.slice(lines, first, last_exclusive - first)
      else
        []
      end
    end)
    |> Enum.take(height)
  end

  @doc "Convenience wrapper: viewport clamp + exact visible lines."
  @spec viewport_lines([map()], pos_integer(), non_neg_integer(), pos_integer()) ::
          {non_neg_integer(), [line()]}
  def viewport_lines(entries, height, offset, width) do
    {clamped, selected} = viewport(entries, height, offset, width)
    {clamped, visible_lines(selected, height, width)}
  end

  defp measure_from_tail(entries, width, target) do
    entries
    |> Enum.reverse()
    |> measure(0, [], width, target)
  end

  defp measure([], acc, measured, _width, _target), do: {measured, acc, true}

  defp measure(_rest, acc, measured, _width, target) when acc >= target,
    do: {measured, acc, false}

  defp measure([entry | rest], acc, measured, width, target) do
    h = height(entry, width)
    # prepend: the walk goes tail -> head, so `measured` ends in list order
    measure(rest, acc + h, [{entry, acc, h} | measured], width, target)
  end

  # -- incremental markdown for the live stream --------------------------------

  # The streaming entry is re-rendered on every 60 ms tick while it grows, and a
  # full `Breeze.Markdown.render/2` of it costs 36 ms at 16 KiB and 107 ms at
  # 79 KiB — measured, and past a certain length a single tick costs more than
  # the interval, so the view process saturates and keystrokes queue behind it.
  #
  # A transcript entry is rendered once and cached (`markdown_cache`), but the
  # live one is rebuilt from `stream` on every render, so it never was. This is
  # that cache: the part of the text that cannot change any more — everything
  # before the last blank line that is not inside an open code fence — is
  # rendered once and kept, and a tick renders only what follows it. Text that
  # arrives out of order (an edit, a rewrite) misses and is rendered whole.
  @stream_markdown_cache :breeze_stream_markdown

  # Only the streaming entries are worth caching: a fixed entry already has
  # `markdown_cache`, and caching every id would grow the table without bound.
  defp stream_cache_key(nil, _width), do: nil

  defp stream_cache_key(id, width) when is_binary(id) do
    if String.starts_with?(id, "__stream") or String.starts_with?(id, "__child-stream"),
      do: {id, width},
      else: nil
  end

  defp markdown_spans(text, width, id) do
    case stream_cache_key(id, width) do
      nil ->
        Breeze.Markdown.render(text, width)

      key ->
        # A fence that is still open makes everything after it unstable: there
        # is no block boundary left to cut at, so there is nothing to keep. That
        # is the state while code is streaming, and it is rendered whole.
        if fence_parity(text) == 0 do
          cached(key, text, width)
        else
          Breeze.Markdown.render(text, width)
        end
    end
  end

  defp cached(key, text, width) do
    case stream_cache_get(key) do
      {prefix, spans} ->
        if String.starts_with?(text, prefix) and byte_size(prefix) <= byte_size(text) do
          tail = binary_part(text, byte_size(prefix), byte_size(text) - byte_size(prefix))
          {chunk, rest} = stable_tail(tail)
          kept = join(spans, render_block(chunk, width))
          stream_cache_put(key, {prefix <> chunk, kept})
          join(kept, render_block(rest, width))
        else
          remember(key, text, width)
        end

      :miss ->
        remember(key, text, width)
    end
  end

  # What is remembered is the text up to the last stable block boundary, not
  # the whole answer: the paragraph that is still being written has to be
  # rendered again next tick, and a prefix that ends mid-paragraph would be
  # frozen with a line break the final text does not have.
  defp remember(key, text, width) do
    {prefix, rest} = stable_tail(text)
    spans = Breeze.Markdown.render(prefix, width)
    stream_cache_put(key, {prefix, spans})
    join(spans, render_block(rest, width))
  end

  defp render_block("", _width), do: []
  defp render_block(chunk, width), do: Breeze.Markdown.render(chunk, width)

  # `Breeze.Markdown` renders block by block and keeps the blank line BETWEEN
  # blocks inside a span; rendering two halves separately drops it. One blank
  # line is what a whole render shows, so that is what is put back.
  defp join([], more), do: more
  defp join(kept, []), do: kept
  defp join(kept, more), do: kept ++ [TextSpan.new("\n\n", %{}) | more]

  # Splits `tail` at its last paragraph boundary that leaves the fence state
  # closed:
  #
  #   {stable, rest} — `stable` can be appended to the cached prefix, `rest` is
  #   rendered fresh on every tick. A fence that is still open, or a text that
  #   is still one growing paragraph, yields `{"", tail}`: nothing is cached
  #   until the structure settles.
  defp stable_tail(tail) do
    {cut, _parity, _offset} =
      tail
      |> String.split("\n", trim: false)
      |> Enum.reduce({0, 0, 0}, fn line, {cut, parity, offset} ->
        next = offset + byte_size(line) + 1
        parity = if String.starts_with?(line, "```"), do: 1 - parity, else: parity

        if line == "" and parity == 0,
          do: {next, parity, next},
          else: {cut, parity, next}
      end)

    stable = binary_part(tail, 0, min(cut, byte_size(tail)))
    rest = binary_part(tail, byte_size(stable), byte_size(tail) - byte_size(stable))
    {stable, rest}
  end

  defp fence_parity(text) do
    text
    |> String.split("\n", trim: false)
    |> Enum.count(&String.starts_with?(&1, "```"))
    |> rem(2)
  end

  defp stream_cache_get(key) do
    case :ets.lookup(@stream_markdown_cache, key) do
      [{^key, value}] -> value
      [] -> :miss
    end
  rescue
    _ -> :miss
  end

  defp stream_cache_put(key, value) do
    :ets.insert(@stream_markdown_cache, {key, value})
  rescue
    _ ->
      ensure_stream_cache_table()
      :ets.insert(@stream_markdown_cache, {key, value})
  end

  defp ensure_stream_cache_table do
    if :ets.whereis(@stream_markdown_cache) == :undefined do
      try do
        :ets.new(@stream_markdown_cache, [:named_table, :public, :set, read_concurrency: true])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  # -- measured-height cache ---------------------------------------------------

  @height_cache :breeze_transcript_heights

  defp cache_key(entry) do
    case Map.get(entry, :id) do
      id when is_binary(id) and id != "" -> {:entry, id}
      _ -> nil
    end
  end

  defp content_hash(entry) do
    :erlang.phash2({
      Map.get(entry, :role),
      Map.get(entry, :label),
      Map.get(entry, :agent),
      Map.get(entry, :text)
    })
  end

  defp cache_get(key) do
    case :ets.lookup(@height_cache, key) do
      [{^key, value}] -> value
      [] -> :not_found
    end
  rescue
    _ -> :not_found
  end

  defp cache_put(key, value) do
    :ets.insert(@height_cache, {key, value})
  rescue
    _ ->
      ensure_cache_table()
      :ets.insert(@height_cache, {key, value})
  end

  # Lazy creation is racy under parallel renders: create only when absent
  # and treat "already exists" as success.
  defp ensure_cache_table do
    if :ets.whereis(@height_cache) == :undefined do
      try do
        :ets.new(@height_cache, [:named_table, :public, :set, read_concurrency: true])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end
end
