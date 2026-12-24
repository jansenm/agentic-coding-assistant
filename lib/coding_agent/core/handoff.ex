# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Handoff do
  @moduledoc """
  Cross-project handoff artifacts and delivery (phase 04 step 5, ADR 054).

  A handoff is a reviewed Markdown document, never a transcript copy:

    * an agent or human creates a draft artifact via `draft/2` (or
      `draft_from_state/2`, which the `handoff` tool uses);
    * the human edits/approves it via `update/2` and `review/2`;
    * `deliver/2` starts a NEW session in the target workspace with only the
      artifact as visible user context plus lineage metadata.

  The new session gets fresh target config, `AGENTS.md`, agent definitions
  and permissions (fail-closed), no source transcript/TODOs/turn
  attribution/checkpoints/scratch/open tools/provider configuration, and
  the artifact content framed as untrusted context. The source session is
  never modified.
  """

  alias CodingAgent.Core.Handoff.Artifact
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.{State, Store, Transition}
  alias CodingAgent.Core.Workspace
  alias CodingAgent.Core.Workspace.WriterLock

  @max_content_bytes 64 * 1024
  @max_title_chars 200

  @doc "A blank handoff document with the required structure."
  @spec template() :: String.t()
  def template do
    """
    # Handoff: <target / task>

    > Do not include secrets, tokens, credentials, private keys, or raw
    > transcript dumps. Use repo-relative paths and identifiers.

    ## Goal / Task

    ## Current state

    ## Decisions / Constraints

    ## Relevant repositories
    - repo:
      branch:
      commit:
      ticket:
      paths:

    ## Open questions / Next steps

    ## Risks / Do not
    """
  end

  @doc "The template with the source session's repository metadata prefilled."
  @spec template(State.t()) :: String.t()
  def template(%State{} = state) do
    workspace = State.workspace(state) || Workspace.from_root(State.root(state))

    repos =
      state
      |> State.sandboxes()
      |> Enum.map_join("\n", fn sandbox ->
        label = CodingAgent.Core.Workspace.Sandbox.label(sandbox)

        "    - repo: #{label}\n" <>
          "      branch: #{sandbox.branch || "-"}\n" <>
          "      commit: #{sandbox.head_sha || "-"}\n" <>
          "      ticket: -\n" <>
          "      paths:"
      end)

    workspace_line = workspace.name || workspace.root || "-"
    project_line = workspace.project || "-"

    """
    # Handoff: <target / task>

    > Source workspace: #{workspace_line}
    > Source project: #{project_line}
    >
    > Do not include secrets, tokens, credentials, private keys, or raw
    > transcript dumps. Use repo-relative paths and identifiers.

    ## Goal / Task

    ## Current state

    ## Decisions / Constraints

    ## Relevant repositories
    #{if repos == "", do: "    - repo:\n      branch:\n      commit:\n      ticket:\n      paths:", else: repos}

    ## Open questions / Next steps

    ## Risks / Do not
    """
  end

  @doc """
  Creates a draft artifact for `source_session_id`. The source may be live
  or already persisted. Options: `:title`, `:content`, `:target_project`,
  `:id`.
  """
  @spec draft(String.t(), keyword()) :: {:ok, Artifact.t()} | {:error, term()}
  def draft(source_session_id, opts \\ []) when is_binary(source_session_id) and is_list(opts) do
    with {:ok, state} <- load_source(source_session_id) do
      draft_from_state(state, opts)
    end
  end

  @doc """
  Creates or updates a draft artifact from a loaded source state. Used by
  the agent's `handoff` tool and by `draft/2`.
  """
  @spec draft_from_state(State.t(), keyword()) :: {:ok, Artifact.t()} | {:error, term()}
  def draft_from_state(%State{} = state, opts \\ []) when is_list(opts) do
    case Keyword.get(opts, :artifact_id) do
      nil ->
        create_draft(state, opts)

      artifact_id when is_binary(artifact_id) ->
        with {:ok, artifact} <- get(artifact_id),
             :ok <- ensure_source(artifact, state.id) do
          update(
            artifact.id,
            Keyword.put(opts, :title, Keyword.get(opts, :title) || artifact.title)
          )
        end

      other ->
        {:error, {:invalid_handoff, {:artifact_id, other}}}
    end
  end

  defp create_draft(%State{} = state, opts) do
    workspace = State.workspace(state) || Workspace.from_root(State.root(state))

    source_workspace =
      Keyword.get(opts, :source_workspace) || workspace.name || workspace.root

    source_project = Keyword.get(opts, :source_project) || workspace.project
    title = Keyword.get(opts, :title) || "Handoff from #{source_workspace || state.id}"
    content = Keyword.get(opts, :content) || template(state)
    target_project = normalize_target_project(Keyword.get(opts, :target_project))
    id = Keyword.get(opts, :id) || CodingAgent.Core.ID.new("handoff")

    with :ok <- validate_id(id),
         :ok <- validate_title(title),
         :ok <- validate_content(content),
         :ok <- validate_target_project(target_project) do
      now = DateTime.utc_now()

      artifact = %Artifact{
        id: id,
        source_session_id: state.id,
        source_workspace: source_workspace,
        source_workspace_root: Workspace.root(workspace),
        source_project: source_project,
        target_project: target_project,
        target_workspace_root: nil,
        title: title,
        content: content,
        status: :draft,
        created_at: now,
        updated_at: now,
        reviewed_at: nil,
        delivered_session_id: nil
      }

      with :ok <- Store.insert_handoff(artifact) do
        {:ok, artifact}
      end
    end
  end

  @doc "Returns one artifact."
  @spec get(String.t()) :: {:ok, Artifact.t()} | {:error, term()}
  def get(id) when is_binary(id), do: Store.get_handoff(id)

  @doc "Lists artifacts newest first; `:source_session_id` and `:status` filter."
  @spec list(keyword()) :: [Artifact.t()]
  def list(opts \\ []), do: Store.list_handoffs(opts)

  @doc """
  Updates a draft artifact's title/content/target project and keeps it in
  `:draft` (a human review is required again after an edit).
  """
  @spec update(String.t(), keyword()) :: {:ok, Artifact.t()} | {:error, term()}
  def update(id, opts) when is_binary(id) and is_list(opts) do
    with {:ok, artifact} <- get(id),
         :ok <- ensure_not_delivered(artifact) do
      updated = apply_edits(artifact, opts)

      with :ok <- validate_title(updated.title),
           :ok <- validate_content(updated.content),
           :ok <- validate_target_project(updated.target_project) do
        now = DateTime.utc_now()

        updated = %{
          updated
          | status: :draft,
            reviewed_at: nil,
            updated_at: now
        }

        with :ok <- Store.put_handoff(updated) do
          {:ok, updated}
        end
      end
    end
  end

  @doc """
  Human review/approval. Optional `:title`, `:content` and `:target_project`
  edits are applied first; the artifact becomes `:reviewed` and only then
  may be delivered.
  """
  @spec review(String.t(), keyword()) :: {:ok, Artifact.t()} | {:error, term()}
  def review(id, opts \\ []) when is_binary(id) and is_list(opts) do
    with {:ok, artifact} <- get(id),
         :ok <- ensure_not_delivered(artifact) do
      edited = apply_edits(artifact, opts)

      with :ok <- validate_title(edited.title),
           :ok <- validate_content(edited.content),
           :ok <- validate_target_project(edited.target_project) do
        now = DateTime.utc_now()

        reviewed = %{
          edited
          | status: :reviewed,
            reviewed_at: now,
            updated_at: now
        }

        with :ok <- Store.put_handoff(reviewed) do
          {:ok, reviewed}
        end
      end
    end
  end

  @doc "Deletes an artifact."
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(id) when is_binary(id), do: Store.delete_handoff(id)

  @doc """
  Deletes handoff artifacts associated with a workspace (source or delivered
  target). Hosts/orchestrators call this when deleting a Gitspace workspace
  so no reviewed document outlives the workspace it belongs to.
  """
  @spec delete_for_workspace(Workspace.t() | String.t() | nil) :: :ok | {:error, term()}
  def delete_for_workspace(workspace) do
    case Workspace.root(workspace) do
      root when is_binary(root) and root != "" -> Store.delete_handoffs_for_workspace(root)
      _ -> {:error, :invalid_workspace}
    end
  end

  @doc "The Markdown export body for an artifact."
  @spec export_markdown(Artifact.t()) :: String.t()
  def export_markdown(%Artifact{content: content}), do: content

  @doc "Writes the artifact to a file (optional file export)."
  @spec export(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def export(id, path) when is_binary(id) and is_binary(path) do
    with {:ok, artifact} <- get(id) do
      path = Path.expand(path)

      case File.write(path, export_markdown(artifact)) do
        :ok -> {:ok, path}
        {:error, reason} -> {:error, {:export_failed, path, reason}}
      end
    end
  end

  @doc """
  Delivers a reviewed artifact by starting a new session in the target
  workspace. Target options are the same as Move/Fork (`workspace:` +
  `sandboxes:`, `target:`, `manifest:`, `manifest_path:`) plus `:model`,
  `:agent`, `:id`, `:interactive` and `:test_mode`.

  Returns `{:ok, live_state}`; the artifact's `delivered_session_id` is set.
  The source session is untouched and no transcript/checkpoints/scratch/
  permissions/provider config are copied.
  """
  @spec deliver(String.t(), keyword()) :: {:ok, State.t()} | {:error, term()}
  def deliver(id, opts \\ []) when is_binary(id) and is_list(opts) do
    new_id = Keyword.get(opts, :id) || Session.new_id()
    opts = Keyword.put(opts, :id, new_id)

    with {:ok, artifact} <- get(id),
         :ok <- deliverable(artifact),
         :ok <- ensure_new_session_id(new_id),
         :ok <- reserve_artifact(id) do
      case deliver_reserved(artifact, opts) do
        {:ok, live} ->
          {:ok, live}

        {:error, reason} ->
          _ = Store.release_handoff(id)
          {:error, reason}
      end
    end
  end

  defp deliver_reserved(artifact, opts) do
    with {:ok, state, meta} <- Transition.handoff(artifact, opts) do
      persist_and_start(state, artifact, meta, opts)
    end
  end

  defp reserve_artifact(id) do
    case Store.reserve_handoff(id) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_new_session_id(id) do
    cond do
      match?({:ok, _state}, Session.state(id)) ->
        {:error, :exists}

      true ->
        case Store.load(id) do
          {:ok, _existing} -> {:error, :exists}
          _ -> :ok
        end
    end
  end

  defp deliverable(%Artifact{delivered_session_id: session_id})
       when is_binary(session_id) and session_id != "" do
    {:error, :already_delivered}
  end

  defp deliverable(%Artifact{status: :reviewed}), do: :ok
  defp deliverable(%Artifact{status: :delivering}), do: {:error, :delivery_in_progress}
  defp deliverable(%Artifact{status: status}), do: {:error, {:not_reviewed, status}}

  defp ensure_not_delivered(%Artifact{status: :delivering}), do: {:error, :delivery_in_progress}
  defp ensure_not_delivered(%Artifact{delivered_session_id: nil}), do: :ok
  defp ensure_not_delivered(%Artifact{}), do: {:error, :already_delivered}

  defp ensure_source(%Artifact{source_session_id: source_id}, source_id), do: :ok

  defp ensure_source(%Artifact{source_session_id: other}, requested) do
    {:error, {:wrong_source_session, other, requested}}
  end

  defp apply_edits(%Artifact{} = artifact, opts) do
    %{
      artifact
      | title: Keyword.get(opts, :title, artifact.title),
        content: Keyword.get(opts, :content, artifact.content),
        target_project:
          if(Keyword.has_key?(opts, :target_project),
            do: normalize_target_project(Keyword.get(opts, :target_project)),
            else: artifact.target_project
          )
    }
  end

  defp normalize_target_project(nil), do: nil

  defp normalize_target_project(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_target_project(value), do: value

  defp validate_id(id) when is_binary(id) and id != "" do
    if CodingAgent.Core.Session.Scratch.valid_segment?(id),
      do: :ok,
      else: {:error, {:invalid_handoff, {:invalid_id, id}}}
  end

  defp validate_id(other), do: {:error, {:invalid_handoff, {:invalid_id, other}}}

  defp validate_title(title) when is_binary(title) do
    cond do
      String.trim(title) == "" ->
        {:error, {:invalid_handoff, :empty_title}}

      String.length(title) > @max_title_chars ->
        {:error, {:invalid_handoff, {:title_too_long, @max_title_chars}}}

      true ->
        :ok
    end
  end

  defp validate_title(other), do: {:error, {:invalid_handoff, {:invalid_title, other}}}

  defp validate_content(content) when is_binary(content) do
    cond do
      not String.valid?(content) ->
        {:error, {:invalid_handoff, :invalid_utf8}}

      String.trim(content) == "" ->
        {:error, {:invalid_handoff, :empty_content}}

      byte_size(content) > @max_content_bytes ->
        {:error, {:invalid_handoff, {:content_too_large, @max_content_bytes}}}

      true ->
        :ok
    end
  end

  defp validate_content(other), do: {:error, {:invalid_handoff, {:invalid_content, other}}}

  defp validate_target_project(nil), do: :ok

  defp validate_target_project(value) when is_binary(value) do
    if String.trim(value) == "",
      do: {:error, {:invalid_handoff, :empty_target_project}},
      else: :ok
  end

  defp validate_target_project(other),
    do: {:error, {:invalid_handoff, {:invalid_target_project, other}}}

  defp load_source(id) do
    case Session.state(id) do
      {:ok, %State{} = state} ->
        {:ok, state}

      {:error, _} ->
        Store.load(id)
    end
  end

  defp persist_and_start(state, artifact, meta, opts) do
    {result, started_pid} =
      try do
        case Store.save(state) do
          :ok ->
            case Session.resume(state,
                   test_mode: state.test_mode,
                   interactive: Keyword.get(opts, :interactive, false)
                 ) do
              {:ok, pid} ->
                case finish_handoff(state.id, artifact, meta) do
                  {:ok, live} -> {{:ok, live}, pid}
                  {:error, reason} -> {{:error, reason}, pid}
                end

              {:error, reason} ->
                {{:error, reason}, nil}
            end

          {:error, reason} ->
            {{:error, reason}, nil}
        end
      rescue
        error -> {{:error, {:handoff_failed, Exception.message(error)}}, nil}
      catch
        kind, reason -> {{:error, {:handoff_failed, {kind, reason}}}, nil}
      end

    case result do
      {:ok, live} ->
        {:ok, live}

      {:error, reason} ->
        cleanup_handoff(state.id, started_pid)
        {:error, reason}
    end
  end

  defp finish_handoff(session_id, artifact, meta) do
    with {:ok, live} <- Session.state(session_id),
         :ok <- Store.save(live),
         :ok <-
           Store.append_display(session_id, :handoff, artifact.content,
             meta: %{
               artifact_id: artifact.id,
               title: artifact.title,
               source_session_id: artifact.source_session_id,
               source_workspace: artifact.source_workspace,
               source_project: artifact.source_project,
               target_project: meta.project
             }
           ),
         {:ok, _updated} <- mark_delivered(artifact, session_id, meta) do
      {:ok, live}
    end
  rescue
    error -> {:error, {:handoff_failed, Exception.message(error)}}
  catch
    kind, reason -> {:error, {:handoff_failed, {kind, reason}}}
  end

  defp mark_delivered(artifact, session_id, meta) do
    now = DateTime.utc_now()

    case Store.complete_handoff(artifact.id, session_id, meta.workspace_root, now) do
      :ok ->
        {:ok,
         %{
           artifact
           | status: :reviewed,
             delivered_session_id: session_id,
             target_workspace_root: meta.workspace_root,
             updated_at: now
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp cleanup_handoff(session_id, started_pid) do
    if is_pid(started_pid) and Process.alive?(started_pid), do: stop_pid(started_pid)
    _ = Store.delete(session_id)
    _ = WriterLock.release(session_id)
    :ok
  end

  defp stop_pid(pid) do
    GenServer.stop(pid, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end
end
