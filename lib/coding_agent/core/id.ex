# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.ID do
  @moduledoc """
  ULID-shaped identifiers.

  A ULID is lexicographically sortable and carries 80 bits of randomness, so
  two VMs can generate ids without coordinating a counter. The session id
  names git checkpoint refs shared across worktrees, so collision resistance
  matters there; bindings use the same shape for the same reason.
  """

  @doc "A prefixed ULID-shaped id, e.g. `tui-…` or `binding-…`."
  @spec new(String.t()) :: String.t()
  def new(prefix) when is_binary(prefix), do: prefix <> "-" <> ulid()

  @doc "An unprefixed ULID-shaped id."
  @spec ulid() :: String.t()
  def ulid do
    ts = System.system_time(:millisecond)
    <<r1::unsigned-40, r2::unsigned-40>> = :crypto.strong_rand_bytes(10)
    base36(ts, 10) <> base36(r1, 8) <> base36(r2, 8)
  end

  defp base36(n, width), do: n |> Integer.to_string(36) |> String.pad_leading(width, "0")
end
