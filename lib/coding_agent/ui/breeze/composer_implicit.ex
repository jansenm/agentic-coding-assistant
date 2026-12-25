# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.ComposerImplicit do
  @moduledoc """
  Breeze implicit for the coding-agent composer (ADR 056).

  Wraps `Breeze.Implicit.Textarea` so the default semantics are:

    * plain Enter ALWAYS inserts a newline (never sends);
    * Ctrl+Enter and Shift+Enter submit (plus Alt+Enter as legacy ESC-CR
      alias for Shift+Enter on terminals without modifier reporting);
    * editing, view and send bindings are all configurable via the same
      `ui.toml` `[keys]` keymap used by the rest of the UI.

  The view passes the effective keymap in the `composer-keymap` attribute
  (and the `send_input` spec in `composer-send` as a fallback); `init/3`
  stores it. Non-editing view actions (`toggle_tool_output`, `switch_agent`,
  `history_prev`/`history_next`, `interrupt`, `abort`) are routed back to the
  view as `{:key_action, action}` change events; editing actions are
  executed here through `Breeze.Implicit.TextEditor`. Printable text that
  resolves to no action is still delegated to Breeze's textarea implicit.
  Unbound non-printable keys are consumed so Breeze's built-in bindings
  cannot act as a hidden second authority (ADR 021).
  """

  @behaviour Breeze.Implicit

  alias Breeze.Implicit.{Textarea, TextEditor}
  alias CodingAgent.UI.Keymap

  @default_send_spec "ctrl-enter,shift-enter,alt-enter"

  @view_actions [
    :toggle_tool_output,
    :switch_agent,
    :history_prev,
    :history_next,
    :scroll_up,
    :scroll_down,
    :scroll_line_up,
    :scroll_line_down,
    :scroll_top,
    :scroll_bottom,
    :interrupt,
    :abort,
    :menu
  ]

  @editing_actions [
    :insert_newline,
    :backspace,
    :delete,
    :cursor_home,
    :cursor_end,
    :cursor_up,
    :cursor_down,
    :cursor_left,
    :cursor_right,
    :kill_to_end,
    :kill_word,
    :kill_line
  ]

  @bridge_key_names %{
    "Enter" => "enter",
    "\r" => "enter",
    "\n" => "enter",
    "Escape" => "esc",
    "Tab" => "tab",
    "\t" => "tab",
    "ShiftTab" => "back_tab",
    "BackTab" => "back_tab",
    "Backspace" => "backspace",
    "\x7f" => "backspace",
    "\b" => "backspace",
    "Delete" => "delete",
    "Insert" => "insert",
    "ArrowUp" => "up",
    "ArrowDown" => "down",
    "ArrowLeft" => "left",
    "ArrowRight" => "right",
    "Home" => "home",
    "End" => "end",
    "PageUp" => "page_up",
    "PageDown" => "page_down"
  }

  @impl true
  def init(items, root_attrs, last_state) do
    send_spec = Map.get(root_attrs, :"composer-send", @default_send_spec)
    send_patterns = parse_send_patterns(send_spec)

    keymap =
      case Map.get(root_attrs, :"composer-keymap") do
        %{} = keymap -> keymap
        _ -> fallback_keymap(send_spec, send_patterns)
      end

    # Disable Breeze's built-in submit-on-enter behavior for the delegate:
    # the built-in implicit consumes Enter and Shift+Enter; our wrapper owns
    # submit matching instead. The root element keeps br-submit so our
    # `{{:submit, ...}}` action routes back to the view.
    delegate_attrs =
      root_attrs
      |> Map.put(:"textarea-submit-on-enter", false)
      |> Map.delete(:"br-submit")

    case Textarea.init(items, delegate_attrs, last_state) do
      {:ok, state, opts} ->
        # Control chords (Ctrl+Enter / Alt+Enter; Ctrl+Shift+Enter via
        # shiftKey) must reach this implicit, and Tab must reach it so the
        # configured `switch_agent` binding is honored instead of Breeze's
        # default focus cycling. Breeze gates these behind capture flags.
        opts =
          opts
          |> Keyword.put(:captures_control_keys, true)
          |> Keyword.put(:captures_focus_keys, true)

        state = state |> Map.put(:keymap, keymap) |> Map.put(:send_patterns, send_patterns)
        {:ok, state, opts}
    end
  end

  @impl true
  def handle_event(:input, event, state) do
    case resolve_action(event, Map.get(state, :keymap, %{})) do
      :send_input ->
        TextEditor.submit(state)

      action when action in @view_actions ->
        {{:change, {:key_action, action}}, state}

      action when action in @editing_actions ->
        apply_editing_action(action, state)

      _other ->
        fallback_input(event, state)
    end
  end

  def handle_event(kind, event, state), do: Textarea.handle_event(kind, event, state)

  @impl true
  def handle_modifiers(type, flags, state), do: Textarea.handle_modifiers(type, flags, state)

  @impl true
  def animate(type, box, flags, state, ctx), do: Textarea.animate(type, box, flags, state, ctx)

  @doc """
  Translates a Breeze key event against a keymap, for callers that receive
  non-captured keys directly (for example Escape while the composer is
  focused).
  """
  @spec resolve_action(map(), map()) :: atom()
  def resolve_action(event, keymap) when is_map(event) and is_map(keymap) do
    case keymap_event(event) do
      nil -> :unbound
      ev -> Keymap.resolve(keymap, ev)
    end
  end

  def resolve_action(_event, _keymap), do: :unbound

  @doc """
  Whether `action` is owned by the Breeze composer implicit (send, editing
  or a view-routed keymap action). Used by the keymap coverage tripwire.
  """
  @spec handled_action?(atom()) :: boolean()
  def handled_action?(action) do
    action == :send_input or action in @view_actions or action in @editing_actions
  end

  defp parse_send_patterns(spec) when is_binary(spec), do: Keymap.parse_patterns(spec)
  defp parse_send_patterns(_), do: Keymap.parse_patterns(@default_send_spec)

  defp fallback_keymap(send_spec, send_patterns) when is_binary(send_spec) do
    {keymap, _unknown} = Keymap.merge(Keymap.defaults(), %{"send_input" => send_spec})
    keymap
  rescue
    _ -> Map.put(Keymap.defaults(), :send_input, send_patterns)
  end

  defp fallback_keymap(_send_spec, send_patterns),
    do: Map.put(Keymap.defaults(), :send_input, send_patterns)

  # Translate a Breeze key event into the UI keymap event grammar, so ANY
  # configured binding (not just Enter variants) can match — e.g. `ctrl-j`,
  # `ctrl-m`, a letter chord, or a special key.
  defp keymap_event(%{"key" => key}) when key in ["\e\r", "\e\n"],
    do: %{key: :enter, mod: :alt}

  defp keymap_event(%{"key" => <<cp>>} = event) when cp in 1..26 and cp not in [9, 10, 13] do
    letter = <<cp + 96>>
    build_keymap_event("ctrl_" <> letter, event)
  end

  defp keymap_event(%{"key" => key} = event) when is_binary(key) do
    case bridge_key_name(key) do
      nil -> nil
      name -> build_keymap_event(name, event)
    end
  end

  defp keymap_event(_event), do: nil

  defp bridge_key_name(key) do
    case Map.get(@bridge_key_names, key) do
      nil ->
        if String.length(key) == 1 and Regex.match?(~r/^[A-Za-z]$/, key),
          do: String.downcase(key),
          else: nil

      name ->
        name
    end
  end

  defp build_keymap_event(name, event) do
    ctrl? = truthy?(Map.get(event, "ctrlKey"))
    alt? = truthy?(Map.get(event, "altKey"))
    shift? = truthy?(Map.get(event, "shiftKey"))

    cond do
      ctrl? and name == "enter" ->
        %{key: :enter, mod: :ctrl}

      ctrl? and String.starts_with?(name, "ctrl_") ->
        bridge_pattern(name, :none)

      ctrl? ->
        bridge_pattern("ctrl_" <> name, :none)

      alt? ->
        bridge_pattern(name, :alt)

      shift? ->
        bridge_pattern(name, :shift)

      true ->
        bridge_pattern(name, :none)
    end
  end

  defp bridge_pattern(name, mod) do
    case Keymap.key_atom(name) do
      :unknown_key -> nil
      key -> %{key: key, mod: mod}
    end
  end

  defp truthy?(value), do: value in [true, "true"]

  # -- Editing actions (ADR 021: the keymap is the single authority) --------

  defp apply_editing_action(:insert_newline, state), do: TextEditor.insert_newline(state)
  defp apply_editing_action(:backspace, state), do: TextEditor.backspace(state)
  defp apply_editing_action(:delete, state), do: TextEditor.delete_forward(state)
  defp apply_editing_action(:cursor_home, state), do: TextEditor.move_line_start(state)
  defp apply_editing_action(:cursor_end, state), do: TextEditor.move_line_end(state)
  defp apply_editing_action(:cursor_up, state), do: TextEditor.move_vertical(state, -1)
  defp apply_editing_action(:cursor_down, state), do: TextEditor.move_vertical(state, 1)
  defp apply_editing_action(:cursor_left, state), do: TextEditor.move_left(state)
  defp apply_editing_action(:cursor_right, state), do: TextEditor.move_right(state)
  defp apply_editing_action(:kill_word, state), do: TextEditor.delete_previous_word(state)
  defp apply_editing_action(:kill_to_end, state), do: kill_to_end(state)
  defp apply_editing_action(:kill_line, state), do: kill_line(state)

  defp kill_to_end(state) do
    {before, rest} = String.split_at(state.value, state.cursor)

    value =
      case String.split(rest, "\n", parts: 2) do
        [_line_rest, after_line] -> before <> "\n" <> after_line
        [_line_rest] -> before
      end

    replace_text(state, value, state.cursor)
  end

  defp kill_line(state) do
    line_start = current_line_start(state.value, state.cursor)
    after_start = String.slice(state.value, line_start, String.length(state.value) - line_start)

    value =
      case String.split(after_start, "\n", parts: 2) do
        [_line, after_line] -> String.slice(state.value, 0, line_start) <> "\n" <> after_line
        [_line] -> String.slice(state.value, 0, line_start)
      end

    replace_text(state, value, line_start)
  end

  defp current_line_start(value, cursor) do
    before = String.slice(value, 0, cursor)

    case String.split(before, "\n") do
      [] -> 0
      segments -> String.length(before) - String.length(List.last(segments))
    end
  end

  defp replace_text(state, value, cursor) do
    next =
      state
      |> Map.merge(%{value: value, cursor: cursor, preferred_column: nil})
      |> TextEditor.normalize_state()

    if next.value == state.value do
      {:noreply, next}
    else
      {{:change, %{value: next.value, cursor: next.cursor}}, next}
    end
  end

  # -- Fallback to Breeze for plain printable text only ----------------------

  defp fallback_input(%{"key" => _key} = event, state) do
    cond do
      truthy?(Map.get(event, "__batched_printable__")) ->
        Textarea.handle_event(:input, event, state)

      plain_text_event?(event) ->
        Textarea.handle_event(:input, event, state)

      true ->
        {:noreply, state, consumed: true}
    end
  end

  defp fallback_input(event, state), do: Textarea.handle_event(:input, event, state)

  defp plain_text_event?(%{"key" => key} = event) when is_binary(key) do
    not modified_input?(event) and String.length(key) == 1 and printable_text?(key)
  end

  defp plain_text_event?(_event), do: false

  defp modified_input?(event) do
    truthy?(Map.get(event, "ctrlKey")) or truthy?(Map.get(event, "altKey")) or
      truthy?(Map.get(event, "metaKey"))
  end

  defp printable_text?(text) do
    text != "" and String.printable?(text) and
      Enum.all?(String.graphemes(text), fn grapheme ->
        grapheme not in ["\n", "\r", "\t", "\v", "\f"] and
          not Enum.any?(String.to_charlist(grapheme), fn cp -> cp in 0..31 or cp == 127 end)
      end)
  end
end
