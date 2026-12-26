# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Format do
  @moduledoc """
  How a NUMBER is spelled, for every surface that shows one.

  The session card and the `/stats` popup describe the same session — and
  before this module each had its own copy of the token abbreviation and
  the money rule: the same cost printed `$0.0040` in one and `$0.004` in
  the other as soon as one was edited. Formatting is not painting, so it
  does not live in a region module: the Breeze view reads from here, and a
  third reader (an export, a future panel) gets the same spelling.
  """

  @doc """
  A token count, abbreviated to fit a narrow column: `123`, `12.3k`,
  `29.0M` — one decimal, so two counts of the same magnitude stay
  comparable by column.
  """
  @spec k(number()) :: String.t()
  def k(n) when n < 1_000, do: "#{n}"
  def k(n) when n < 1_000_000, do: "#{trunc(n / 100) / 10}k"
  def k(n), do: "#{trunc(n / 100_000) / 10}M"

  @doc """
  A money amount. Sub-cent amounts are the interesting ones here (a
  cached 200k call is $0.004), so the precision follows the magnitude
  instead of a fixed four decimals that would print "$0.0000" for a real
  cost.
  """
  @spec money(number()) :: String.t()
  def money(n) do
    decimals = if n < 0.01, do: 5, else: if(n < 1, do: 4, else: 2)
    "$" <> :erlang.float_to_binary(n * 1.0, decimals: decimals)
  end

  @doc """
  The money rows: what was spent and what is left, or nothing at all.

  A cost of 0 means "no baseline yet" (the first account sample only
  re-bases), so it is not shown — no surface claims a measured zero.
  `(billed)` marks a DELTA of the provider's own account figure; without
  it the number came priced with the response.
  """
  @spec money_rows(map()) :: [{String.t(), String.t()}]
  def money_rows(usage) do
    spent =
      case usage.cost do
        c when is_number(c) and c > 0 ->
          [{"cost", money(c) <> basis_suffix(usage.cost_basis)}]

        _ ->
          []
      end

    left =
      case usage.balance do
        %{remaining: r} = b when is_number(r) ->
          [{"credits", money(r) <> allowance_suffix(b)}]

        _ ->
          []
      end

    spent ++ left
  end

  defp basis_suffix(:billed), do: " (billed)"
  defp basis_suffix(_), do: ""

  defp allowance_suffix(%{allowance: a}) when is_number(a) and a > 0, do: " / #{money(a)}"
  defp allowance_suffix(_), do: ""

  @doc """
  A byte count in the unit a person reads: `512 B`, `47 KB`, `1.5 MB`.

  Rounded rather than truncated — a 1023-byte file must not print `1023 B`
  next to a 1024-byte one printing `1 KB`.
  """
  @spec bytes(non_neg_integer()) :: String.t()
  def bytes(n) when n < 1024, do: "#{n} B"
  def bytes(n) when n < 1024 * 1024, do: "#{round(n / 1024)} KB"
  def bytes(n), do: "#{Float.round(n / 1024 / 1024, 1)} MB"

  @doc """
  How long ago `at` was, coarse enough for a palette row: `now`, `12m ago`,
  `3h ago`, `2d ago`.

  `now` is a parameter so a test can pin the bucket boundaries instead of
  racing the clock. A missing timestamp reads as `-`: a session whose file is
  unreadable has no age, and claiming "now" would be a lie.
  """
  @spec age(DateTime.t() | nil, DateTime.t()) :: String.t()
  def age(at, now \\ DateTime.utc_now())

  def age(%DateTime{} = at, %DateTime{} = now) do
    mins = div(DateTime.diff(now, at), 60)

    cond do
      mins < 1 -> "now"
      mins < 60 -> "#{mins}m ago"
      mins < 1440 -> "#{div(mins, 60)}h ago"
      true -> "#{div(mins, 1440)}d ago"
    end
  end

  def age(_at, _now), do: "-"

  @doc """
  The reasoning-effort label (ADR 029). The session stores req_llm's
  canonical atom; `nil` means no override on the wire, which reads as
  "default" (the provider's own default).
  """
  @spec effort_name(atom() | String.t() | nil) :: String.t()
  def effort_name(nil), do: "default"
  def effort_name(effort) when is_atom(effort), do: Atom.to_string(effort)
  def effort_name(effort), do: to_string(effort)

  @doc """
  A compact, home-relative path for narrow columns.

  Replaces `$HOME` with `~`; when that still does not fit in `width`, keeps
  the trailing path components (with as much of the parent component as
  fits) behind a single `…`. The full path stays available in detail
  views.
  """
  @spec short_path(String.t() | nil, pos_integer(), String.t() | nil) :: String.t()
  def short_path(path, width, home \\ nil)

  def short_path(nil, _width, _home), do: "-"

  def short_path(path, width, home)
      when is_binary(path) and is_integer(width) and width > 1 do
    home = home || System.get_env("HOME")

    display =
      cond do
        is_binary(home) and home != "" and path == home ->
          "~"

        is_binary(home) and home != "" and String.starts_with?(path, home <> "/") ->
          "~" <> String.replace_prefix(path, home, "")

        true ->
          path
      end

    if BackBreeze.Utils.string_length(display) <= width do
      display
    else
      compact_path(display, width)
    end
  end

  defp compact_path(display, width) do
    parts = String.split(display, "/", trim: true)

    case Enum.reverse(parts) do
      [] ->
        "…"

      [base | parents] ->
        cond do
          String.length(base) <= width - 2 ->
            keep_parent_suffix(base, parents, width)

          String.length(base) <= width ->
            base

          true ->
            "…" <> take_tail(base, width - 1)
        end
    end
  end

  defp keep_parent_suffix(base, [parent | _], width) when is_binary(parent) do
    # "…" + some tail of the parent + "/" + base
    room = width - String.length(base) - 2

    if room > 0 do
      "…" <> take_tail(parent, room) <> "/" <> base
    else
      base
    end
  end

  defp keep_parent_suffix(base, [], _width), do: base

  defp take_tail(_text, count) when count <= 0, do: ""
  defp take_tail(text, count), do: text |> String.graphemes() |> Enum.take(-count) |> Enum.join()
end
