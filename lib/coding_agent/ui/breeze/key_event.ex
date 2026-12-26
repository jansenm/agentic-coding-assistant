# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Breeze.KeyEvent do
  @moduledoc """
  Predicates over raw Breeze key events.

  Two places read the same event map: the composer implicit decides whether a
  key is plain printable text to hand to Breeze's textarea, and the view
  decides the same thing for its own prompt buffers (palette filter, rename,
  free-text answers, workspace wizard). Both had their own copy of the
  modifier flags, the printable-text test and the `true | "true"` coercion for
  Breeze's boolean-typed fields; a terminal that reports `"true"` and one that
  reports `true` must not be handled differently by only one of them.

  Breeze sends modifier state as raw JSON, so a flag is either a boolean or
  the string Breeze's own encoder produced — hence `truthy?/1` rather than a
  boolean match.
  """

  @typedoc "A raw key event as Breeze delivers it."
  @type event :: %{optional(String.t()) => term()}

  @doc """
  Whether a Breeze-supplied flag is set: `true` or the string `"true"`.

  Breeze types these fields as booleans, but the value crosses the JSON
  boundary, so both spellings arrive.
  """
  @spec truthy?(term()) :: boolean()
  def truthy?(value), do: value in [true, "true"]

  @doc """
  Whether the event carries a modifier that makes it a chord rather than
  typed text (`ctrl`, `alt`, `meta`).

  `shift` is deliberately absent: Shift is how you type capitals and
  punctuation, and Shift+Enter is a send binding, not text.
  """
  @spec modified?(event()) :: boolean()
  def modified?(event) do
    truthy?(Map.get(event, "ctrlKey")) or truthy?(Map.get(event, "altKey")) or
      truthy?(Map.get(event, "metaKey"))
  end

  @doc """
  Whether `text` is printable as typed input: non-empty, valid UTF-8, and free
  of control characters.

  Newline and tab are excluded on purpose — they are editing actions, and a
  terminal that reports a pasted newline as a key must not insert it twice.
  """
  @spec printable_text?(term()) :: boolean()
  def printable_text?(text) when is_binary(text) do
    text != "" and String.printable?(text) and
      Enum.all?(String.graphemes(text), fn grapheme ->
        grapheme not in ["\n", "\r", "\t", "\v", "\f"] and
          not Enum.any?(String.to_charlist(grapheme), fn cp -> cp in 0..31 or cp == 127 end)
      end)
  end

  def printable_text?(_text), do: false

  @doc """
  Whether the event is a single typed character: no chord, exactly one
  grapheme, printable.
  """
  @spec plain_text?(event()) :: boolean()
  def plain_text?(%{"key" => key} = event) when is_binary(key) do
    not modified?(event) and single_grapheme?(key)
  end

  def plain_text?(_event), do: false

  @doc """
  Whether `key` is exactly one printable grapheme.

  A batched paste arrives as one event whose `key` already holds several
  characters; Breeze marks it with `__batched_printable__` and the caller
  decides, so this test is the single-character case only.
  """
  @spec single_grapheme?(term()) :: boolean()
  def single_grapheme?(key), do: String.length(key) == 1 and printable_text?(key)

  @doc """
  Whether Breeze flagged the event as a batch of printable text rather than a
  single key press.
  """
  @spec batched_printable?(event()) :: boolean()
  def batched_printable?(event), do: truthy?(Map.get(event, "__batched_printable__"))

  @doc """
  The text to insert for a plain-input event, or `nil`.

  `nil` means "the caller keeps the key" — a chord, a control sequence, an
  editing key. Both the composer and the view's prompt buffers route typed
  text through this one decision so a terminal's batching cannot reach one
  without the other.
  """
  @spec printable_input(event()) :: String.t() | nil
  def printable_input(%{"key" => key} = event) when is_binary(key) do
    cond do
      modified?(event) -> nil
      batched_printable?(event) -> if printable_text?(key), do: key, else: nil
      single_grapheme?(key) -> key
      true -> nil
    end
  end

  def printable_input(_event), do: nil
end
