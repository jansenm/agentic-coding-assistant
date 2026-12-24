# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Tools.ListDir do
  @moduledoc """
  Read-only directory listing tool (slice 2a; ADR 030).

  The listing is a confined `ls` through `Tools.FileExec`; the profile
  decides what exists to be listed. Names are emitted one per line with
  directories marked by a trailing slash — the shape the previous BEAM
  implementation produced, so the model-visible contract is unchanged.
  """

  alias CodingAgent.Core.Tools

  @timeout_secs 30

  @doc "The tool name (the registry key and the model's call name)."
  @spec name() :: String.t()
  def name, do: "list_dir"

  @doc """
  The call arguments that name filesystem paths, for the permission gate.
  """
  @spec path_arguments() :: [Tools.path_argument()]
  def path_arguments, do: [path: "."]

  @spec tool(Tools.scope()) :: ReqLLM.Tool.t()
  def tool(scope) do
    ReqLLM.Tool.new!(
      name: "list_dir",
      description:
        "List the entries of a directory. " <>
          "Returns names, one per line, directories marked with a trailing slash. " <>
          "A file path is rejected as \"is a file, not a directory\".",
      parameter_schema:
        Tools.repo_parameter(scope) ++
          [
            path: [
              type: :string,
              required: false,
              default: ".",
              doc:
                "Directory to list (default: the sandbox root). Relative paths " <>
                  "resolve against the sandbox root; absolute paths are allowed " <>
                  "where the sandbox profile exposes them."
            ]
          ],
      callback: fn args -> execute(scope, args) end
    )
  end

  defp execute(scope, args) do
    with {:ok, scope} <- Tools.for_repo(scope, args), do: do_execute(scope, args)
  end

  defp do_execute(scope, args) do
    path = Map.get(args, :path) || Map.get(args, "path") || "."

    # `-p` marks directories with a trailing slash (POSIX); `-1` forces
    # one name per line even when stdout is not a tty. `FileExec.list/4`
    # adds `--` before the path, so a name starting with `-` is safe.
    case Tools.FileExec.list(scope, path, ["-1", "-p"], @timeout_secs) do
      {:ok, output} ->
        # `ls` prints a file's name exactly like a one-entry directory's
        # sole entry; probe the shape so the model is told it named a
        # file instead of being handed a misleading one-line listing.
        case Tools.FileExec.stat(scope, path, @timeout_secs) do
          :file ->
            Tools.error("#{path} is a file, not a directory")

          _dir_or_missing ->
            {:ok, output |> String.split("\n", trim: true) |> Enum.sort() |> Enum.join("\n")}
        end

      {:error, message} ->
        Tools.error("cannot list #{path}: #{strip_path_prefix(message, path)}")
    end
  end

  defp strip_path_prefix(message, path) do
    case String.split(message, ": ", parts: 2) do
      [^path, reason] -> reason
      _ -> message
    end
  end
end
