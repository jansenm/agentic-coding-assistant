# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Tools.Handoff do
  @moduledoc """
  Draft/revise a reviewed Markdown handoff artifact (phase 04 step 5, ADR 054).

  The tool is session-scoped (not repo-bound) and intercepted by the
  session: it writes a draft to the Coding-Agent store, never to the
  workspace. A draft is not deliverable until a human edits/approves it
  through `CodingAgent.Core.Handoff.review/2`.
  """

  alias CodingAgent.Core.Tools

  @tool_name "handoff"

  @doc "Whether `name` is the handoff tool."
  @spec name() :: String.t()
  def name, do: @tool_name

  @doc "The call arguments that name filesystem paths (none)."
  @spec path_arguments() :: [Tools.path_argument()]
  def path_arguments, do: []

  @spec tool(Tools.scope()) :: ReqLLM.Tool.t()
  def tool(_scope) do
    ReqLLM.Tool.new!(
      name: @tool_name,
      description: """
      Draft or revise a Markdown handoff document for transferring work to a
      different project/workspace. The document is stored as an artifact in
      the Coding-Agent store; a human must review/approve it before it can
      start a new session. Never include secrets, tokens, credentials, or
      raw transcript dumps.

      Required structure:
      1. Goal / Task
      2. Current state
      3. Decisions / Constraints
      4. Relevant repositories (repo-relative paths, branches, commits, tickets)
      5. Open questions / Next steps
      6. Risks / Do not

      Send the complete Markdown document in `content`. Pass `artifact_id` to
      revise an existing draft for this session; omit it to create a new one.
      `title` and `target_project` are optional metadata (a title defaults to
      the source workspace; a target project, when set, must match the
      delivery workspace).
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "content" => %{
            "type" => "string",
            "description" => "The complete Markdown handoff document"
          },
          "title" => %{
            "type" => "string",
            "description" => "Optional short title (defaults to the source workspace)"
          },
          "target_project" => %{
            "type" => "string",
            "description" => "Optional target project name; delivery fails if it does not match"
          },
          "artifact_id" => %{
            "type" => "string",
            "description" => "Optional existing draft id for this session to revise"
          }
        },
        "required" => ["content"]
      },
      callback: fn _args ->
        Tools.error(
          "the handoff tool is handled by the session, not executed; " <>
            "this call reached execution, which is a bug"
        )
      end
    )
  end

  @doc """
  Parses tool arguments into `%{content:, title:, target_project:, artifact_id:}`
  (nil optional values allowed), or `{:error, reason}`.
  """
  @spec parse(map()) ::
          {:ok,
           %{
             content: String.t(),
             title: String.t() | nil,
             target_project: String.t() | nil,
             artifact_id: String.t() | nil
           }}
          | {:error, String.t()}
  def parse(args) when is_map(args) do
    content = get(args, :content)

    cond do
      not is_binary(content) or String.trim(content) == "" ->
        {:error, "`content` must be a non-empty Markdown string"}

      true ->
        with {:ok, title} <- optional_string(args, :title, "title"),
             {:ok, target_project} <- optional_string(args, :target_project, "target_project"),
             {:ok, artifact_id} <- optional_string(args, :artifact_id, "artifact_id") do
          {:ok,
           %{
             content: content,
             title: title,
             target_project: target_project,
             artifact_id: artifact_id
           }}
        end
    end
  end

  def parse(_args), do: {:error, "`handoff` arguments must be an object"}

  defp optional_string(args, key, label) do
    case get(args, key) do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        if String.trim(value) == "",
          do: {:error, "`#{label}` must not be empty (omit it or pass a non-empty string)"},
          else: {:ok, value}

      other ->
        {:error, "`#{label}` must be a string, got: #{inspect(other)}"}
    end
  end

  defp get(args, key), do: Map.get(args, key) || Map.get(args, Atom.to_string(key))
end
