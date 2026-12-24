# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Control.Remote do
  @moduledoc """
  Client-side convenience wrappers for calling the Control API on a remote
  Coding Agent node (phase 02 step 2, ADR 058).

  All calls go through the registered Control facade module on the service
  node; client event subscriptions pass the caller PID so the service-side
  `CodingAgent.Control.Server` can monitor it and deliver
  `{:coding_agent_event, session_id, event}` messages across the node
  connection.
  """

  alias CodingAgent.Core.Control

  @doc "Generic remote Control facade call (returns `:rpc.call/4` shape)."
  @spec call(node(), atom(), list()) :: term()
  def call(node, function, args \\ [])
      when is_atom(node) and is_atom(function) and is_list(args) do
    :rpc.call(node, Control, function, args)
  end

  def list_projects(node), do: call(node, :list_projects)
  def list_workspaces(node), do: call(node, :list_workspaces)

  def list_workspace_inventory(node, opts \\ []),
    do: call(node, :list_workspace_inventory, [opts])

  def list_workspace_inventory_snapshot(node, opts \\ []),
    do: call(node, :list_workspace_inventory_snapshot, [opts])

  def list_sessions(node, filters \\ []), do: call(node, :list_sessions, [filters])
  def session_detail(node, id), do: call(node, :session_detail, [id])

  def create_session(node, workspace, opts \\ []),
    do: call(node, :create_session, [workspace, opts])

  def purge_workspace(node, workspace),
    do: call(node, :purge_workspace, [workspace])

  def rehydrate_sessions(node, opts \\ []),
    do: call(node, :rehydrate_sessions, [opts])

  def attach(node, id, opts \\ []), do: call(node, :attach, [id, opts])
  def detach(node, id, client_pid \\ self()), do: call(node, :detach, [id, client_pid])

  def subscribe(node, session_id, client_pid \\ self()),
    do: call(node, :subscribe, [session_id, client_pid])

  def unsubscribe(node, session_id, client_pid \\ self()),
    do: call(node, :unsubscribe, [session_id, client_pid])

  def unsubscribe_all(node, client_pid \\ self()), do: call(node, :unsubscribe_all, [client_pid])
  def run(node, id, prompt), do: call(node, :run, [id, prompt])
  def interrupt(node, id), do: call(node, :interrupt, [id])
  def decide(node, id, decisions), do: call(node, :decide, [id, decisions])
  def budget_decision(node, id, decision), do: call(node, :budget_decision, [id, decision])
  def doom_decision(node, id, decision), do: call(node, :doom_decision, [id, decision])
  def answer_question(node, id, answers), do: call(node, :answer_question, [id, answers])
  def set_agent(node, id, name), do: call(node, :set_agent, [id, name])
  def set_model(node, id, model), do: call(node, :set_model, [id, model])
  def undo(node, id, opts \\ []), do: call(node, :undo, [id, opts])
  def compact(node, id), do: call(node, :compact, [id])
  def stop_session(node, id), do: call(node, :stop_session, [id])
  def move_session(node, id, opts \\ []), do: call(node, :move_session, [id, opts])
  def fork_session(node, id, opts \\ []), do: call(node, :fork_session, [id, opts])

  def handoff_create(node, session_id, opts \\ []),
    do: call(node, :handoff_create, [session_id, opts])

  def handoff_list(node, opts \\ []), do: call(node, :handoff_list, [opts])
  def handoff_get(node, id), do: call(node, :handoff_get, [id])
  def handoff_update(node, id, opts), do: call(node, :handoff_update, [id, opts])
  def handoff_review(node, id, opts \\ []), do: call(node, :handoff_review, [id, opts])
  def handoff_deliver(node, id, opts \\ []), do: call(node, :handoff_deliver, [id, opts])
  def handoff_delete(node, id), do: call(node, :handoff_delete, [id])
end
