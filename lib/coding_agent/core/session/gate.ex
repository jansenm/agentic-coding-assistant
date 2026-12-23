# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.Gate do
  @moduledoc """
  The permission checkpoint's decision logic (ADR 010 + 015), extracted
  from `Session`.

  Given a policy, a workspace context and a round's tool calls,
  `classify/4` sorts every call into one of five buckets:

    * `:redirected` — a shell call whose leading program is a PLAIN grep
      search (the one shape `Shell.redirect/1` covers since 2026-10-28);
      answered with a one-line hint, no keystroke spent;
    * `:no_reason` — an escalation (`network`/`change_vcs`) without the
      stated reason the human needs to answer the prompt (ADR 015);
    * `:denied` — an explicit policy `deny`; answered in the same round,
      never parked (approving a denied call would run a forbidden
      action);
    * `:auto` — `allow`: executed without a prompt;
    * `:pending` — `ask`: the session parks until `decide/2`.

  `decision/4` is the one production policy path. Since ADR 030 a
  session only exists under a confining sandbox, so `shell`/`git` are
  allow-by-default: the confinement fallback no longer depends on a
  runtime probe. An explicit `allow`/`ask`/`deny` entry is the user's
  own choice and always wins; an escalation (`network`/`change_vcs`)
  still asks, because it widens the profile the agent stated it needs.
  Which escalations a tool may state is read from that tool's own
  parameter schema (`Tools.Escalation`), not assumed here. The same rule
  holds for paths: a tool declares which of its arguments name one
  (`Tools.path_arguments/1`), and a call that omits a declared path is
  refused rather than looked up as if it had no path (review of N134).
  `Permissions` answers the pure-policy question (explicit entry, else a
  supplied fallback), and this module supplies the confinement fallback
  — so there is no second policy lookup implementation.
  """

  alias CodingAgent.Core.Permissions
  alias CodingAgent.Core.ToolCall
  alias CodingAgent.Core.Tools
  alias CodingAgent.Core.Tools.Escalation
  alias CodingAgent.Core.Tools.Git
  alias CodingAgent.Core.Tools.Shell

  require Logger

  @typedoc "One call's classification buckets, in round order."
  @type plan :: %{
          redirected: [term()],
          no_reason: [term()],
          denied: [term()],
          auto: [term()],
          pending: [term()]
        }

  @doc """
  Classifies a round's calls into `t:plan/0` under `policy` and the
  workspace context. `session_id` is used only for the debug decision log.
  """
  @spec classify(String.t(), Permissions.t(), CodingAgent.Core.Workspace.context(), [term()]) ::
          plan()
  def classify(session_id, policy, workspace, calls) do
    {redirected, rest} =
      Enum.split_with(calls, fn call ->
        {_id, name, args} = ToolCall.normalize(call)
        name == "shell" and match?({:hint, _}, Shell.redirect(args))
      end)

    {auto, pending, denied, no_reason} =
      Enum.reduce(rest, {[], [], [], []}, fn call, {auto, pending, denied, no_reason} ->
        {id, name, args} = ToolCall.normalize(call)

        decision = decision(policy, workspace, name, args)
        log(session_id, id, decision)

        case {decision, unanswerable_escalation?(name, args)} do
          {:allow, _} -> {[call | auto], pending, denied, no_reason}
          {:ask, true} -> {auto, pending, denied, [call | no_reason]}
          {:ask, false} -> {auto, [call | pending], denied, no_reason}
          {:deny, _} -> {auto, pending, [call | denied], no_reason}
        end
      end)

    %{
      redirected: redirected,
      no_reason: Enum.reverse(no_reason),
      denied: Enum.reverse(denied),
      auto: Enum.reverse(auto),
      pending: Enum.reverse(pending)
    }
  end

  @doc """
  The gate decision for one call. Delegates the policy lookup to
  `Permissions.effective/4`, supplying the confinement fallback for the
  no-explicit-entry case (ADR 015/030).
  """
  @spec decision(Permissions.t(), CodingAgent.Core.Workspace.context(), String.t(), term()) ::
          Permissions.decision()
  def decision(policy, workspace, name, args) do
    tool = tool_name(name)

    case call_rel_paths(workspace, tool, args) do
      {:ok, rel_paths} ->
        fallback = fallback_for(tool, args)

        # A call may name more than one path (move_file: `from` and `to`).
        # Every one is evaluated and the MOST RESTRICTIVE wins — otherwise
        # a `[permissions.move_file] "lib/**" = "deny"` would not match and
        # the fallback would allow the call.
        rel_paths
        |> Enum.map(&Permissions.effective(policy, tool, &1, fallback: fallback))
        |> Enum.reduce(&Permissions.most_restrictive/2)

      {:error, reason} ->
        # No path, no decision. A missing/unknown declaration is a broken
        # CALL, not a call without a path: falling back here is how N134
        # let a `move_region` deny reach `:allow`.
        Logger.warning("gate: refusing #{inspect(tool)} call: #{inspect(reason)}")
        :deny
    end
  end

  @doc """
  The policy decision for a tool WITHOUT a call — the capability block.

  The lookup uses the empty relative path, exactly what a pathless call
  gets; it does not invent a call just to ask the gate. `Session` excludes
  the intercepted tools before asking, and the per-path entries are by
  nature not part of this per-session answer.
  """
  @spec capability_decision(Permissions.t(), String.t()) :: Permissions.decision()
  def capability_decision(policy, tool) do
    Permissions.effective(policy, tool, "", fallback: Permissions.default_for(tool))
  end

  @doc "The result for an explicit-policy-denied call."
  @spec denied_result(term()) :: map()
  def denied_result(call) do
    {id, name, _} = ToolCall.normalize(call)

    %{
      id: id,
      name: name,
      content: "error: permission denied by policy; the user did not approve this action"
    }
  end

  @doc "The result for a redirected (native-tool-duplicating) shell call."
  @spec redirect_result(term()) :: map()
  def redirect_result(call) do
    {id, _name, args} = ToolCall.normalize(call)
    {:hint, hint} = Shell.redirect(args)
    %{id: id, name: "shell", content: "error: #{hint}"}
  end

  @doc "The result for an escalation whose required reason is missing."
  @spec no_reason_result(term()) :: map()
  def no_reason_result(call) do
    {id, name, args} = ToolCall.normalize(call)
    {:error, guidance} = Escalation.verdict(args, escalation_names(name))
    %{id: id, name: name, content: "error: #{guidance}"}
  end

  @doc "Whether a call stated an escalation it cannot be asked about, having no reason."
  @spec unanswerable_escalation?(String.t(), term()) :: boolean()
  def unanswerable_escalation?(name, args) do
    match?({:error, _}, Escalation.verdict(args, escalation_names(name)))
  end

  # The escalation keywords a tool actually declares, read from the tool
  # that will run — a keyword a tool does not offer is not an escalation,
  # and asking for one must not be able to widen a profile that has no such
  # grant. Tools with no escalations (every file tool) get the empty list,
  # so `verdict/2` can never demand a reason for them.
  defp escalation_names("shell"), do: Escalation.of(Shell.parameter_schema())
  defp escalation_names("git"), do: Escalation.of(Git.parameter_schema())
  defp escalation_names(_name), do: []

  # The path argument(s) a call exposes to the policy, relative to the
  # active sandbox/workspace root. Each tool DECLARES them (`path_arguments/0` through
  # `Tools.path_arguments/1`): `read_file` names `path`, `move_file` names
  # `from`/`to`, `move_region` names `from_path`/`to_path`, and
  # `shell`/`git`/`webfetch` have none. A call with a tool that declares
  # none yields `[""]`, the no-path entry; a declared key that is absent,
  # empty or not a string is an ERROR — a malformed call must never be
  # read as "no path" and reach the class default (review of N134).
  #
  # The matching is TEXTUAL (Path.expand, no filesystem); the tools
  # resolve PHYSICALLY (symlinks followed) via Containment. Net effect is
  # safe: an allow pattern can never be BYPASSED by a symlink, because
  # execution still rejects a physically-escaping path — but it means an
  # allow-pattern is not a capability. A "tmp/** = allow" pattern next
  # to a symlink tmp -> /etc matches the CALL and then fails at
  # execution with "path escapes the session scope".
  @doc false
  @spec call_rel_paths(CodingAgent.Core.Workspace.context(), String.t(), term()) ::
          {:ok, [String.t()]} | {:error, term()}
  def call_rel_paths(workspace, tool, args) when is_map(args) do
    with {:ok, declarations} <- Tools.path_arguments(tool),
         {:ok, paths} <- path_values(args, declarations) do
      paths = paths |> Enum.map(&rel_path(workspace, &1)) |> Enum.uniq()
      {:ok, if(paths == [], do: [""], else: paths)}
    end
  end

  def call_rel_paths(_workspace, _tool, _args), do: {:error, :arguments_not_a_map}

  defp path_values(args, declarations) do
    Enum.reduce_while(declarations, {:ok, []}, fn {key, default}, {:ok, acc} ->
      case arg_path(args, key) do
        nil when default == :required ->
          {:halt, {:error, {:missing_path_argument, key}}}

        nil ->
          {:cont, {:ok, [default | acc]}}

        value when is_binary(value) and value != "" ->
          {:cont, {:ok, [value | acc]}}

        _other ->
          {:halt, {:error, {:invalid_path_argument, key}}}
      end
    end)
  end

  # Declarations use atoms (the tool schemas' keys); a model's call carries
  # string keys. Read either, without inventing atoms.
  defp arg_path(args, key) when is_atom(key),
    do: Map.get(args, key) || Map.get(args, Atom.to_string(key))

  defp arg_path(args, key), do: Map.get(args, key)

  defp rel_path(workspace, path) do
    root = CodingAgent.Core.Workspace.root!(workspace)
    expanded = Path.expand(path, root)

    if String.starts_with?(expanded <> "/", root <> "/") do
      # The root itself is the empty relative path, the same key a
      # pathless call uses; `Path.relative_to/2` spells it ".".
      case Path.relative_to(expanded, root) do
        "." -> ""
        rel -> rel
      end
    else
      # absolute path outside scope: policy matches the raw path; the
      # tool itself will reject execution anyway
      path
    end
  end

  # The confinement fallback (ADR 030). A session only exists when a
  # confining sandbox is active (`Session.init/1`), so every tool is
  # allow-by-default here — with one exception: a stated escalation
  # (network / change_vcs) widens the profile and therefore re-enables the
  # prompt. An explicit policy entry always wins over this fallback
  # (`Permissions.effective/4`).
  defp fallback_for("shell", args) do
    if Shell.escalated?(args), do: :ask, else: :allow
  end

  # git grants `change_vcs` unconditionally (ADR 015 decision 4), so the
  # only escalation left to ask about is the network one (`fetch`/`clone`).
  defp fallback_for("git", args) do
    if Escalation.requested?(args, Git.parameter_schema()), do: :ask, else: :allow
  end

  defp fallback_for(tool, _args), do: Permissions.default_for(tool)

  defp tool_name(name) when is_binary(name), do: name
  defp tool_name(other), do: to_string(other)

  defp log(_session_id, _id, :allow), do: :ok

  defp log(session_id, id, decision) do
    Logger.debug("gate: tool call #{inspect(id)} in session #{session_id} -> #{decision}")
  end
end
