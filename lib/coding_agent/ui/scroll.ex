# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Scroll do
  @moduledoc """
  How far ONE page key moves a viewport.

  A full pane is the wrong step: `height - 1` lines of a 30-row transcript
  leave a single row of context, so the reader loses the thread and has to
  scroll back to re-find it. The step is therefore a FRACTION of the pane,
  leaving the rest as overlap — and it is configurable, because "how much
  overlap I need" is a reading habit, not a constant.

  `ui.toml`:

      [scroll]
      page_percent = 70    # default: a page key moves 70% of the visible rows
      page_lines = 10      # > 0 overrides the percentage with a fixed count

  The step is clamped to `height - 1`, so it can never jump past the whole
  pane, and never below one line.
  """

  alias CodingAgent.Core.UserConfig

  @default_percent 70

  @typedoc "The resolved page step: a percentage, or a fixed line count when > 0."
  @type t :: %{page_percent: pos_integer(), page_lines: non_neg_integer()}

  @doc "Reads `ui.toml [scroll]` (global layer), degrading to the defaults."
  @spec load() :: t()
  def load do
    section =
      case UserConfig.load_safe(nil) do
        {:ok, cfg} -> Map.get(cfg.ui, "scroll", %{})
        {:error, _reason} -> %{}
      end

    from_map(section)
  end

  @doc "Normalizes a `[scroll]` section; anything unusable falls back to the default."
  @spec from_map(map() | nil) :: t()
  def from_map(nil), do: default()

  def from_map(%{} = section) do
    %{
      page_percent: percent(Map.get(section, "page_percent")),
      page_lines: lines(Map.get(section, "page_lines"))
    }
  end

  def from_map(_), do: default()

  @doc "The built-in step: 70% of the pane, no fixed override."
  @spec default() :: t()
  def default, do: %{page_percent: @default_percent, page_lines: 0}

  @doc """
  Lines one page key moves in a `height`-row viewport under `opts`.

  A fixed `:page_lines` wins over the percentage; both are clamped to
  `height - 1` so a page never covers the whole pane and always moves at
  least one line.
  """
  @spec page_step(pos_integer(), t() | keyword()) :: pos_integer()
  def page_step(height, opts \\ %{}) when is_integer(height) and height > 0 do
    cfg = normalize(opts)
    ceiling = max(height - 1, 1)

    step =
      case cfg.page_lines do
        0 -> max(div(height * cfg.page_percent, 100), 1)
        lines -> lines
      end

    min(step, ceiling)
  end

  defp normalize(%{} = opts) do
    %{
      page_percent: percent(Map.get(opts, :page_percent)),
      page_lines: lines(Map.get(opts, :page_lines))
    }
  end

  defp normalize(opts) when is_list(opts) do
    %{
      page_percent: percent(Keyword.get(opts, :page_percent)),
      page_lines: lines(Keyword.get(opts, :page_lines))
    }
  end

  defp normalize(_), do: default()

  defp percent(value) when is_integer(value) and value > 0 and value <= 100, do: value

  defp percent(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> percent(n)
      _ -> @default_percent
    end
  end

  defp percent(_), do: @default_percent

  defp lines(value) when is_integer(value) and value >= 0, do: value

  defp lines(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> 0
    end
  end

  defp lines(_), do: 0
end
