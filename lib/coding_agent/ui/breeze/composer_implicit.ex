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
    * send bindings are configurable via the same `ui.toml` `[keys]`
      `send_input` action used by the ExRatatui keymap.

  The view passes the effective `send_input` spec string in the
  `composer-send` attribute (`CodingAgent.UI.Keymap.spec/2`); `init/3`
  parses it once. Every other key is delegated verbatim to Breeze's
  textarea implicit (editing, paste, wrap, cursor, etc.).
  """

  @behaviour Breeze.Implicit

  alias Breeze.Implicit.{Textarea, TextEditor}
  alias CodingAgent.UI.{Bridge, Keymap}

  @default_send_spec "ctrl-enter,shift-enter,alt-enter"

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
    send_patterns =
      root_attrs
      |> Map.get(:"composer-send", @default_send_spec)
      |> parse_send_patterns()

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
        # shiftKey) must reach this implicit; Breeze gates them behind
        # captures_control_keys.
        opts = Keyword.put(opts, :captures_control_keys, true)
        {:ok, Map.put(state, :send_patterns, send_patterns), opts}
    end
  end

  @impl true
  def handle_event(:input, event, state) do
    if send_event?(event, Map.get(state, :send_patterns, [])) do
      TextEditor.submit(state)
    else
      Textarea.handle_event(:input, event, state)
    end
  end

  def handle_event(kind, event, state), do: Textarea.handle_event(kind, event, state)

  @impl true
  def handle_modifiers(type, flags, state), do: Textarea.handle_modifiers(type, flags, state)

  @impl true
  def animate(type, box, flags, state, ctx), do: Textarea.animate(type, box, flags, state, ctx)

  defp parse_send_patterns(spec) when is_binary(spec), do: Keymap.parse_patterns(spec)
  defp parse_send_patterns(_), do: Keymap.parse_patterns(@default_send_spec)

  defp send_event?(event, patterns) do
    case keymap_event(event) do
      nil ->
        false

      ev ->
        Enum.any?(patterns, fn pattern ->
          pattern.key == ev.key and normalized_mod(pattern) == ev.mod
        end)
    end
  end

  defp normalized_mod(%{mod: nil}), do: :none
  defp normalized_mod(%{mod: mod}), do: mod

  # Translate a Breeze key event into the same keymap event grammar the
  # ExRatatui bridge/keymap use, so ANY configured `send_input` binding
  # (not just Enter variants) can match — e.g. `ctrl-j`, `ctrl-m`, a letter
  # chord, or a special key.
  defp keymap_event(%{"key" => key}) when key in ["\e\r", "\e\n"],
    do: %{key: :enter, mod: :alt}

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
    case Bridge.key_atom(name) do
      :unknown_key -> nil
      key -> %{key: key, mod: mod}
    end
  end

  defp truthy?(value), do: value in [true, "true"]
end
