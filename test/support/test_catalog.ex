# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.TestCatalog do
  @moduledoc """
  Small test-only model-catalog snapshot.

  Loading llm_db's packaged ~8 MB snapshot costs ~3 s per call. The suite only
  needs a handful of models and windows, so tests and `config/test.exs` use
  this tiny fixture instead. Production keeps the packaged snapshot and the
  refresh pipeline; the guard test in `CatalogTest` pins the fixture's models.
  """

  @snapshot_path Path.expand("../fixtures/catalog.json", __DIR__)

  @doc "Absolute path of the fixture snapshot."
  @spec snapshot_path() :: String.t()
  def snapshot_path, do: @snapshot_path

  @doc "Loads the fixture into llm_db's process-wide snapshot store."
  @spec load!() :: map()
  def load! do
    {:ok, snapshot} = LLMDB.load(snapshot_source: {:file, @snapshot_path})
    snapshot
  end

  @doc "Reads the raw fixture document via llm_db's snapshot reader."
  @spec document() :: map()
  def document do
    {:ok, document} = LLMDB.Snapshot.read(@snapshot_path)
    document
  end
end
