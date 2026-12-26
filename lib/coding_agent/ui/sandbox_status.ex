# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.SandboxStatus do
  @moduledoc """
  The `/sandbox` snapshot: what the network is doing for each sandbox, and
  why.

  Three facts per repository, deliberately kept apart because they are
  decided in three different places:

    * the **policy** — `[sandbox] network` in the shipped/global config. A
      project layer cannot set it (ADR 015 non-elevation).
    * the **request** — the repository's own `.coding-agent/config.toml`
      saying it wants the network. A request grants nothing on its own; it
      is the question the human answers once.
    * the **grant** — the machine-local answer, recorded for the
      repository's identity, so every topic and worktree of that repo has it
      (`Network.Trust`).

  Built once per open. `revoke/1` lives here too: the same view that shows
  a permission is the one that takes it back.
  """

  alias CodingAgent.Core.{Config, Workspace}
  alias CodingAgent.Core.Sandbox.Network
  alias CodingAgent.Core.Sandbox.Network.Trust
  alias CodingAgent.UI.Breeze.Dialog

  @label_width 11

  @doc """
  Builds the `/sandbox` lines.

  Options: `:workspace`, `:sandboxes` (member sandbox structs) and
  `:snapshot` (the config-snapshot fun, for tests).
  """
  @spec lines(keyword()) :: [Dialog.line()]
  def lines(opts \\ []) do
    workspace = Keyword.get(opts, :workspace)
    sandboxes = Keyword.get(opts, :sandboxes, []) || []
    snapshot = Keyword.get(opts, :snapshot, &Config.snapshot/2)

    case Enum.filter(sandboxes, &is_struct(&1, Workspace.Sandbox)) do
      [] ->
        [Dialog.plain("no sandbox in this session")]

      sandboxes ->
        sandboxes
        |> Enum.map(&sandbox_lines(&1, workspace, snapshot))
        |> Enum.intersperse([Dialog.blank()])
        |> List.flatten()
        |> Kernel.++(footer())
    end
  end

  @doc """
  Removes the recorded network grant for `repo` (every sandbox of the
  session when `nil`), and reports what happened.
  """
  @spec revoke([Workspace.Sandbox.t()], String.t() | nil) :: String.t()
  def revoke(sandboxes, repo \\ nil) do
    # A human types what the sidebar shows or what the grant file names, so
    # the repository IDENTITY counts as a name too — not just the sandbox
    # label the tool's `repo` argument resolves.
    targets =
      case repo do
        nil ->
          sandboxes

        repo ->
          Enum.filter(sandboxes, &names?(&1, repo))
      end

    cond do
      targets == [] and is_binary(repo) ->
        "no sandbox named #{repo}"

      targets == [] ->
        "no sandbox in this session"

      true ->
        granted = Enum.filter(targets, &Trust.granted?/1)

        case granted do
          [] ->
            "no network grant to revoke"

          granted ->
            Enum.each(granted, &Trust.revoke/1)

            "revoked the network grant for " <>
              Enum.map_join(granted, ", ", &identity_label/1)
        end
    end
  end

  # A human types the identity, the repo name, or the label the sidebar
  # shows — accept all three rather than making them copy a path.
  defp names?(sandbox, name) do
    identity = Workspace.Sandbox.remote_key(sandbox)

    Workspace.Sandbox.matches_repo?(sandbox, name) or
      identity == name or
      (is_binary(identity) and Path.basename(identity) == name)
  end

  defp sandbox_lines(sandbox, workspace, snapshot) do
    layers = layers(workspace, sandbox, snapshot)
    status = Network.status(sandbox, layers)

    [
      Dialog.line([
        Dialog.span(label(sandbox), "bold text-primary"),
        Dialog.span(branch(sandbox), "text-muted")
      ])
    ] ++
      identity_lines(sandbox) ++
      [
        row("network", verdict(status), verdict_class(status)),
        row("policy", policy_text(status)),
        row("request", request_text(status)),
        row("grant", grant_text(status))
      ]
  end

  defp identity_lines(sandbox) do
    case Workspace.Sandbox.remote_key(sandbox) do
      nil -> [row("identity", "(none — keyed by path)")]
      key -> [row("identity", key)]
    end
  end

  defp layers(workspace, sandbox, snapshot) do
    snapshot.(workspace, sandbox).layers |> Map.get("config", [])
  rescue
    # a broken TOML in one repository must not take the whole view down
    _ -> []
  end

  defp verdict(%{allowed: true, policy: :full}), do: "full · host namespace"
  defp verdict(%{allowed: true}), do: "full · host namespace (granted)"
  defp verdict(_status), do: "off · own namespace, no DNS"

  defp verdict_class(%{allowed: true}), do: "text-warning"
  defp verdict_class(_status), do: "text-success"

  defp policy_text(%{policy: :full}), do: "full (shipped/global config)"
  defp policy_text(_status), do: "off (default)"

  defp request_text(%{request: true, allowed: true}),
    do: "full (answered by the grant below)"

  defp request_text(%{request: true}),
    do: "full (UNANSWERED — answer its next network call; `a` grants it once for good)"

  defp request_text(_status), do: "none"

  defp grant_text(%{grant: %{"allowed_at" => at}}), do: "granted #{at}"
  defp grant_text(_status), do: "none"

  defp footer do
    [
      Dialog.blank(),
      Dialog.heading("grants"),
      row("file", Trust.path()),
      Dialog.plain(
        "  /sandbox revoke [repo] takes a grant back · a grant travels with the " <>
          "repository's identity, not with a topic"
      )
    ]
  end

  defp branch(%{branch: branch}) when is_binary(branch), do: " @#{branch}"
  defp branch(_sandbox), do: ""

  defp row(label, value, class \\ "text") do
    Dialog.line([
      Dialog.span(String.pad_trailing(label, @label_width), "text-primary"),
      Dialog.span(" ", nil),
      Dialog.span(to_string(value || "-"), class)
    ])
  end

  defp label(sandbox) do
    Workspace.Sandbox.label(sandbox) || "-"
  end

  # The grant is keyed by this, so this is what the human recognises in the
  # confirmation; a path-keyed grant falls back to its path.
  defp identity_label(sandbox) do
    case Workspace.Sandbox.remote_key(sandbox) do
      nil -> Workspace.Sandbox.root(sandbox) || label(sandbox)
      identity -> identity
    end
  end
end
