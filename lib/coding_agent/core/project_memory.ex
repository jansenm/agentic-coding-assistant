# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.ProjectMemory do
  @moduledoc """
  Project memory: the `AGENTS.md` long-term-memory tier (memory.rst).

  Knowledge written down as a file in the repository, pulled back into the
  system prompt at session start. The file lives in *your* project —
  versioned, greppable, edited with the same tools the agent uses — so the
  loader is small on purpose: no exotic memory system.

  Kept out of the session loop (P3 factoring): the session asks for the
  section and composes; the file I/O and its failure policy live here.

  ## Nested files (subdirectories)

  A session reads ONLY ``<workspace_root>/AGENTS.md``. The workspace root
  is the directory the session was started in — we do not walk up to a repo
  root; a session in a subdirectory reads that subdirectory's own file.

  The ``AGENTS.md`` convention also places files in subdirectories, and
  those apply when the agent works *there*. So the section TELLS the
  model that subdirectories below the sandbox root may carry their own
  ``AGENTS.md`` and to read them with ``read_file`` when it works there.
  Walking down to collect them instead would be unbounded (a monorepo
  can have hundreds, most irrelevant to the work at hand) and would
  invert the granularity: a package's file applies in the package, not
  at the sandbox root.

  Policy, unchanged from when this lived in `Session`:

    * a missing `AGENTS.md` is the normal case, not an error;
    * an oversized file is truncated to 64 KiB with a warning;
    * an unreadable file degrades to a warning and no section.
  """

  require Logger

  @agents_file "AGENTS.md"
  @max_bytes 64 * 1024

  @doc """
  Appends the project-memory section to `prompt`. User < workspace < sandbox
  layers are read in that order; a nil/empty context, no readable file or
  only unreadable files leave `prompt` unchanged.
  """
  @spec append(
          String.t(),
          CodingAgent.Core.Workspace.context(),
          CodingAgent.Core.Workspace.context() | [CodingAgent.Core.Workspace.context()] | nil
        ) :: String.t()
  def append(prompt, workspace, sandboxes \\ []) do
    case load(workspace, sandboxes) do
      nil -> prompt
      section -> prompt <> "\n\n" <> section
    end
  end

  @doc """
  The project-memory section for the workspace context (plus optional
  sandbox/list), or `nil` when there is no readable memory to add. The
  workspace AGENTS.md is the middle layer; each sandbox's AGENTS.md follows
  it. A directory shared by both layers is read once.
  """
  @spec load(
          CodingAgent.Core.Workspace.context(),
          CodingAgent.Core.Workspace.context() | [CodingAgent.Core.Workspace.context()] | nil
        ) :: String.t() | nil
  def load(workspace, sandboxes \\ []) do
    contexts = [workspace | List.wrap(sandboxes)]
    roots = CodingAgent.Core.Workspace.roots(workspace, List.wrap(sandboxes))

    entries =
      contexts
      |> Enum.with_index()
      |> Enum.flat_map(fn {context, index} ->
        case CodingAgent.Core.Workspace.root(context) do
          nil ->
            []

          root ->
            root = Path.expand(root)

            root
            |> read()
            |> Enum.map(fn {path, text} ->
              {layer_label(root, index, contexts), path, text}
            end)
        end
      end)
      |> dedup_by_path(roots)

    case entries do
      [] -> nil
      files -> section(files, roots)
    end
  end

  # The directories to read: one per distinct context root (workspace first,
  # then sandboxes). A file in a parent (outside the workspace) is not ours.
  @doc false
  @spec dirs(String.t()) :: [String.t()]
  def dirs(root), do: [Path.expand(root)]

  defp dedup_by_path(entries, roots) do
    {kept, _seen} =
      Enum.reduce(entries, {[], MapSet.new()}, fn {label, path, text}, {acc, seen} ->
        if MapSet.member?(seen, path) do
          {acc, seen}
        else
          {acc ++ [{label, path, text}], MapSet.put(seen, path)}
        end
      end)

    # one distinct root keeps the historical single-file label
    if length(roots) <= 1 do
      Enum.map(kept, fn {_label, path, text} -> {Path.basename(path), path, text} end)
    else
      kept
    end
  end

  defp layer_label(root, 0, _contexts), do: "workspace/" <> Path.basename(root)

  defp layer_label(_root, index, contexts) do
    context = Enum.at(contexts, index)
    label = CodingAgent.Core.Workspace.Sandbox.label(context)
    label <> "/AGENTS.md"
  end

  # One readable AGENTS.md as `[{path, text}]`, or `[]` when absent /
  # unreadable / oversized beyond the cap.
  defp read(dir) do
    file = Path.join(dir, @agents_file)

    if File.regular?(file) do
      case File.read(file) do
        {:ok, bytes} when byte_size(bytes) <= @max_bytes ->
          [{file, bytes}]

        {:ok, bytes} ->
          Logger.warning("AGENTS.md larger than 64 KiB; truncated for the system prompt")
          [{file, binary_part(bytes, 0, @max_bytes)}]

        {:error, reason} ->
          Logger.warning("AGENTS.md unreadable: #{inspect(reason)}")
          []
      end
    else
      []
    end
  end

  # The section: an intro, one labelled sub-section per file (labelled by
  # its path relative to the git root, so the model sees the sandbox), and a
  # pointer to deeper files it must read itself.
  defp section(files, _roots) do
    body =
      Enum.map_join(files, "\n\n", fn {label, _path, text} ->
        "## #{label}\n\n#{String.trim_trailing(text)}"
      end)

    """
    # Project memory (AGENTS.md)

    Conventions and context for this project, written by the team.

    #{body}

    ## Deeper files

    Subdirectories below the working directory may have their own `AGENTS.md`.
    Read them with the `read_file` tool when you work there — they are not
    included above.
    """
  end

  # A file's label is relative (workspace/<name> or <sandbox>/<name>), so no
  # absolute host path is leaked into the prompt.
end
