# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Workspace.Manifest do
  @moduledoc """
  Consumes the JSON contract of `gitspace workspace manifest [TARGET] --json`
  (phase 03/04 step 3).

  The coding agent does not share a codebase with Gitspace and does not parse
  markers itself: the manifest is the input, already built by Gitspace's
  normal index/read model. This module validates the envelope, maps workspace
  metadata and members to a `%Workspace{}` plus `%Workspace.Sandbox{}` list,
  and records the deterministic `shape` and a stable `manifest_hash` for the
  binding.

  Accepted inputs:

    * the full JSON envelope
      `{"schema_version": 1, "ok": true, "data": {...}}`;
    * a Gitspace error envelope (`"ok": false`), returned as
      `{:error, %{code:, message:, hint:, details:}}`;
    * a bare `data` map (host/orchestrator may pass the extracted data).

  Member git metadata (`git_dir`, `git_common_dir`) comes from the manifest;
  `Sandbox.from_manifest_member/1` keeps it without re-reading the checkout.
  """

  alias CodingAgent.Core.Workspace
  alias CodingAgent.Core.Workspace.Sandbox

  @schema_version 1

  @typedoc "A Gitspace error envelope or a local manifest validation error."
  @type error :: %{
          code: term(),
          message: String.t(),
          hint: String.t() | nil,
          details: term()
        }

  @typedoc "The manifest's effect on the session model."
  @type result :: %{workspace: Workspace.t(), sandboxes: [Sandbox.t()]}

  @doc "Parses a JSON manifest envelope/string."
  @spec from_json(String.t()) :: {:ok, result()} | {:error, error()}
  def from_json(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, decoded} when is_map(decoded) ->
        from_map(decoded)

      {:ok, _other} ->
        {:error, error(:invalid_manifest, "manifest JSON must be an object")}

      {:error, reason} ->
        {:error, error(:invalid_manifest, "invalid manifest JSON: #{Exception.message(reason)}")}
    end
  end

  def from_json(_other), do: {:error, error(:invalid_manifest, "manifest must be a JSON string")}

  @doc "Parses a manifest from a JSON file path."
  @spec from_file(String.t()) :: {:ok, result()} | {:error, error()}
  def from_file(path) when is_binary(path) do
    case File.read(path) do
      {:ok, body} ->
        from_json(body)

      {:error, reason} ->
        {:error,
         error(
           :manifest_unreadable,
           "cannot read workspace manifest #{Path.expand(path)}: #{:file.format_error(reason)}"
         )}
    end
  end

  @doc "Builds the workspace and sandbox list from a decoded manifest map."
  @spec from_map(map()) :: {:ok, result()} | {:error, error()}
  def from_map(map) when is_map(map) do
    cond do
      has_field?(map, :ok) or has_field?(map, :data) -> from_envelope(map)
      has_field?(map, :workspace) and has_field?(map, :members) -> from_data(map)
      true -> {:error, error(:invalid_manifest, "manifest envelope is missing `data`")}
    end
  end

  @doc """
  Compares two manifest `shape` lists. Returns `:ok` for identical member
  shape or `{:error, {:workspace_shape_mismatch, diffs}}` with one diff per
  changed/missing/extra member (by name).

  A BORROWED member is a symlink to a checkout that belongs to ANOTHER
  workspace, so only the TARGET side has to declare it: it is read-only, it
  is not a worktree this session created, and it is not something a move
  leaves behind. Its identity spelling and its path are not the moving
  session's business either — the target workspace decides which directory
  it borrows there, and the same repository may be borrowed from a different
  topic without changing anything the session can observe.

  The source side is a SNAPSHOT (the shape the session captured when it
  started), so it goes stale the moment a workspace gains a member: a
  session started before `breeze` was added still carries the old shape and
  would otherwise refuse every move for a member it never had. That is why a
  borrowed member missing on the source is not a difference.

  An OWNED member is a worktree this workspace created, so it must exist on
  both sides and all five fields must match.
  """
  @spec compare_shape([map()], [map()]) :: :ok | {:error, {:workspace_shape_mismatch, [map()]}}
  def compare_shape(source, target) when is_list(source) and is_list(target) do
    source_by_name = source |> Enum.map(&shape_tuple/1) |> Map.new(&{elem(&1, 0), &1})
    target_by_name = target |> Enum.map(&shape_tuple/1) |> Map.new(&{elem(&1, 0), &1})

    names =
      (Map.keys(source_by_name) ++ Map.keys(target_by_name))
      |> Enum.uniq()
      |> Enum.sort_by(&to_string/1)

    diffs =
      Enum.flat_map(names, fn name ->
        left = Map.get(source_by_name, name)
        right = Map.get(target_by_name, name)

        if same_member?(left, right) do
          []
        else
          [
            %{
              name: name,
              source: left && shape_map(left),
              target: right && shape_map(right)
            }
          ]
        end
      end)

    case diffs do
      [] -> :ok
      list -> {:error, {:workspace_shape_mismatch, list}}
    end
  end

  def compare_shape(_source, _target),
    do: {:error, error(:invalid_manifest, "manifest shape must be a list")}

  defp same_member?(nil, nil), do: true

  # The source snapshot predates the member: only the target has to declare
  # it, and only for a borrow (an owned member is the session's own worktree).
  defp same_member?(nil, right), do: borrowed?(right)

  # The target lacks a member the session had — that is a real difference
  # whatever its ownership is: a checkout this session could see would be
  # gone after the move.
  defp same_member?(_left, nil), do: false

  defp same_member?(left, right) do
    cond do
      left == right ->
        true

      borrowed?(left) and borrowed?(right) ->
        # name and kind: the member exists and is borrowed on both sides
        {elem(left, 0), elem(left, 2)} == {elem(right, 0), elem(right, 2)}

      true ->
        false
    end
  end

  # shape_tuple/1 puts the ownership in slot 2; a borrow is only comparable
  # loosely when BOTH sides are borrowed (owned vs borrowed still differs).
  defp borrowed?(tuple) when is_tuple(tuple) and tuple_size(tuple) == 5,
    do: elem(tuple, 2) == "borrowed"

  defp borrowed?(_tuple), do: false

  # -- Envelope ----------------------------------------------------------------

  defp from_envelope(map) do
    with :ok <- validate_envelope_ok(map),
         :ok <- validate_schema_version(map) do
      case get_field(map, :data) do
        %{} = data ->
          from_data(data)

        other ->
          {:error, error(:invalid_manifest, "manifest `data` must be an object", nil, other)}
      end
    end
  end

  defp validate_envelope_ok(map) do
    case get_field(map, :ok) do
      true -> :ok
      false -> {:error, envelope_error(map)}
      nil -> :ok
      other -> {:error, error(:invalid_manifest, "manifest `ok` must be a boolean", nil, other)}
    end
  end

  defp validate_schema_version(map) do
    case get_field(map, :schema_version) do
      nil ->
        :ok

      @schema_version ->
        :ok

      version ->
        {:error,
         error(
           :unsupported_manifest_version,
           "unsupported workspace manifest schema_version #{inspect(version)} " <>
             "(expected #{@schema_version})"
         )}
    end
  end

  defp envelope_error(map) do
    error_field = get_field(map, :error) || %{}

    error(
      get_field(error_field, :code) || :gitspace_error,
      get_field(error_field, :message) || "gitspace manifest failed",
      get_field(error_field, :hint),
      get_field(error_field, :details)
    )
  end

  # -- Data --------------------------------------------------------------------

  defp from_data(data) when is_map(data) do
    with {:ok, name} <- required_string(data, :workspace),
         {:ok, root} <- required_string(data, :path),
         {:ok, labels} <- labels(data),
         {:ok, members} <- members(data),
         {:ok, shape} <- shape(data) do
      sandboxes = Enum.map(members, &Sandbox.from_manifest_member/1)

      workspace =
        Workspace.new(
          name: name,
          project: get_field(data, :project),
          topic: get_field(data, :topic),
          root: root,
          marker_path: get_field(data, :marker_path),
          labels: labels,
          description: get_field(data, :description),
          members: members,
          shape: shape,
          manifest_hash: manifest_hash(data),
          gitspace?: true
        )

      {:ok, %{workspace: workspace, sandboxes: sandboxes}}
    end
  end

  defp required_string(data, field) do
    case get_field(data, field) do
      value when is_binary(value) and value != "" ->
        {:ok, value}

      other ->
        {:error,
         error(
           :invalid_manifest,
           "manifest field `#{field}` must be a non-empty string",
           nil,
           other
         )}
    end
  end

  defp labels(data) do
    case get_field(data, :labels) do
      nil ->
        {:ok, []}

      list when is_list(list) ->
        if Enum.all?(list, &is_binary/1) do
          {:ok, list}
        else
          {:error, error(:invalid_manifest, "manifest `labels` must be a list of strings")}
        end

      other ->
        {:error, error(:invalid_manifest, "manifest `labels` must be a list", nil, other)}
    end
  end

  defp shape(data) do
    case get_field(data, :shape) do
      nil ->
        {:ok, []}

      list when is_list(list) ->
        if Enum.all?(list, &is_map/1) do
          {:ok, list}
        else
          {:error, error(:invalid_manifest, "manifest `shape` entries must be objects")}
        end

      other ->
        {:error, error(:invalid_manifest, "manifest `shape` must be a list", nil, other)}
    end
  end

  defp members(data) do
    case get_field(data, :members) do
      list when is_list(list) ->
        list
        |> Enum.with_index()
        |> Enum.reduce_while({:ok, []}, fn {member, index}, {:ok, acc} ->
          case validate_member(member, index) do
            :ok -> {:cont, {:ok, [member | acc]}}
            {:error, _} = error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, members} -> {:ok, Enum.reverse(members)}
          error -> error
        end

      other ->
        {:error, error(:invalid_manifest, "manifest `members` must be a list", nil, other)}
    end
  end

  defp validate_member(member, index) when is_map(member) do
    name = get_field(member, :name) || get_field(member, :repo)
    path = get_field(member, :path)
    ownership = get_field(member, :ownership) || "owned"

    cond do
      not (is_binary(name) and name != "") ->
        {:error, error(:invalid_manifest, "manifest member #{index} is missing `name`/`repo`")}

      not (is_binary(path) and path != "") ->
        {:error, error(:invalid_manifest, "manifest member #{inspect(name)} is missing `path`")}

      not Sandbox.valid_ownership?(ownership) ->
        {:error,
         error(
           :invalid_manifest,
           "manifest member #{inspect(name)} has invalid ownership #{inspect(ownership)}"
         )}

      true ->
        :ok
    end
  end

  defp validate_member(other, index) do
    {:error, error(:invalid_manifest, "manifest member #{index} must be an object", nil, other)}
  end

  # -- Shapes and hashing ------------------------------------------------------

  defp shape_tuple(entry) when is_map(entry) do
    {
      get_field(entry, :name),
      get_field(entry, :repo_identity),
      get_field(entry, :ownership),
      get_field(entry, :role),
      get_field(entry, :location)
    }
  end

  defp shape_map({name, repo_identity, ownership, role, location}) do
    %{
      name: name,
      repo_identity: repo_identity,
      ownership: ownership,
      role: role,
      location: location
    }
  end

  # Stable content hash over the manifest data with object keys sorted at
  # every level, so the same workspace manifest hashes identically across
  # JSON key-order differences.
  defp manifest_hash(data) do
    :crypto.hash(:sha256, canonical_json(data))
    |> Base.encode16(case: :lower)
  end

  defp canonical_json(term) when is_map(term) do
    entries =
      term
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Enum.sort_by(&elem(&1, 0))

    "{" <>
      Enum.map_join(entries, ",", fn {key, value} ->
        Jason.encode!(key) <> ":" <> canonical_json(value)
      end) <> "}"
  end

  defp canonical_json(term) when is_list(term) do
    "[" <> Enum.map_join(term, ",", &canonical_json/1) <> "]"
  end

  defp canonical_json(term), do: Jason.encode!(term)

  # -- Field access (string or atom keys) -------------------------------------

  defp has_field?(map, key) when is_map(map) do
    Map.has_key?(map, key) or Map.has_key?(map, to_string(key))
  end

  defp get_field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        value

      :error ->
        Map.get(map, to_string(key))
    end
  end

  defp get_field(_other, _key), do: nil

  defp error(code, message, hint \\ nil, details \\ nil) do
    %{code: code, message: message, hint: hint, details: details}
  end
end
