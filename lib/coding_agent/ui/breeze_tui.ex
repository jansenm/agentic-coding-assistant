# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.BreezeTui do
  @moduledoc """
  Breeze-native coding-agent TUI (ADR 056, phase 01 migration).

  This is the opt-in Breeze view (`mix tui --breeze`): inline-first with
  completed entries written to terminal scrollback, a compact command deck,
  status/stream preview and composer, and in-flow approval/overlay cards.
  Plain Enter ALWAYS inserts a newline; Ctrl+Enter / Shift+Enter send
  (configurable through `ui.toml` `[keys]`). Streaming deltas update the
  live deck; tool results, info and errors land in scrollback.

  The ExRatatui TUI remains the default until feature parity (picker,
  slash-command palette, dialogs, subagent tabs, stats, file picker) is
  migrated. Session/store/binding logic is shared with the default TUI.
  """

  use Breeze.View
  import Breeze.Blocks

  alias CodingAgent.Core.{Config, ToolCall}
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.Store
  alias CodingAgent.Core.Workspace
  alias CodingAgent.UI.Breeze.Transcript
  alias CodingAgent.UI.{Display, Keymap}

  @impl true
  def mount(opts, term) do
    mode = Keyword.get(opts, :mode, :inline)
    test_mode? = Keyword.get(opts, :test_mode, false) in [true, "true"]
    keymap = Keymap.load()
    {session_id, state} = start_or_attach_session(opts, test_mode?)

    Session.subscribe(session_id)

    workspace = workspace_name(state)

    assigns = %{
      mode: mode,
      session_id: session_id,
      title: Map.get(state, :title) || workspace,
      workspace: workspace,
      workspace_root: workspace_root(state),
      sandbox_label: active_sandbox_label(state),
      model: Map.get(state, :model),
      agent: state |> Map.get(:agent) |> agent_name(),
      active_agent: state |> Map.get(:agent) |> agent_name(),
      status: Map.get(state, :status, :idle),
      stream: "",
      reasoning: "",
      entries: [],
      composer: "",
      keymap: keymap,
      send_spec: Keymap.spec(keymap, :send_input),
      active_tool: nil,
      todos: Map.get(state, :todos, []),
      pending: Map.get(state, :pending_tool_calls, []),
      budget_prompt: budget_prompt(state),
      doom_prompt: doom_prompt(state),
      question_prompt: question_prompt(state),
      question_state: nil,
      note: nil,
      test_mode?: test_mode?
    }

    term =
      term
      |> assign(assigns)
      |> maybe_seed_history(session_id, mode)
      |> Breeze.View.focus(initial_focus(assigns))

    if prompt = Keyword.get(opts, :initial_prompt) do
      send(self(), {:__run__, prompt})
    end

    {:ok, term}
  end

  @impl true
  def render(assigns) do
    screen_height = get_in(assigns, [:breeze, :terminal, :height]) || 24
    screen_width = get_in(assigns, [:breeze, :terminal, :width]) || 80
    deck_height = 8
    transcript_height = max(screen_height - 1 - deck_height, 1)

    assigns = Map.put(assigns, :overlay, overlay(assigns))

    assigns =
      assign(assigns, %{
        root_class:
          if(assigns.mode == :panel, do: "width-full height-full bg", else: "width-full"),
        deck_class:
          if(assigns.mode == :panel,
            do: "width-full bg-panel padding-left-1 padding-right-1 height-#{deck_height}",
            else: "width-full bg-panel padding-left-1 padding-right-1"
          ),
        transcript_height: transcript_height,
        header_text:
          BackBreeze.String.truncate(
            "#{assigns.title}  ·  #{assigns.workspace}  ·  #{assigns.agent} / #{assigns.model}",
            max(screen_width - 2, 1)
          ),
        entry_views:
          if(assigns.mode == :panel,
            do: Enum.map(assigns.entries, &Transcript.panel_view/1),
            else: []
          ),
        status_text: status_text(assigns),
        stream_preview: stream_preview(assigns),
        overlay_title: overlay_title(assigns),
        overlay_lines: overlay_lines(assigns),
        overlay_hint: overlay_hint(assigns)
      })

    ~H"""
    <box class={@root_class}>
      <box
        :if={@mode == :panel}
        class="inline width-full height-1 bg-panel padding-left-1 padding-right-1"
      >
        <box class="inline bold">{@header_text}</box>
      </box>
      <box :if={@mode == :panel} class="width-full bg" style={%{height: @transcript_height}}>
        <.scroll
          id="transcript"
          scroll-autoscroll="bottom"
          class="width-full height-full padding-left-1 padding-right-1"
        >
          <box :for={entry <- @entry_views} class="width-full height-auto padding-bottom-1">
            <box class={entry.label_class <> " width-full height-auto"}>{entry.label}</box>
            <box class={entry.body_class <> " width-full height-auto"}>{entry.text}</box>
          </box>
        </.scroll>
      </box>
      <box class={@deck_class}>
        <box
          :if={@overlay != nil}
          id="overlay"
          focusable
          class="width-full border-rounded border-warning padding-left-1 padding-right-1 padding-top-1 padding-bottom-1"
        >
          <box class="bold text-warning">{@overlay_title}</box>
          <box :for={line <- @overlay_lines} class="text-muted">{line}</box>
          <box class="text-muted">{@overlay_hint}</box>
        </box>
        <box class="inline width-full height-1 overflow-hidden">
          <box class={if @status == :interrupted or @status == :error do
      "bold text-warning"
    else
      "text"
    end}>
            {@status_text}
          </box>
        </box>
        <box class="width-full height-1 overflow-hidden text-muted">
          <box :if={@stream_preview != ""} class="text">{@stream_preview}</box>
          <box :if={@stream_preview == ""} class="text-muted"></box>
        </box>
        <.composer value={@composer} send_spec={@send_spec} />
        <box class="inline width-full height-1 overflow-hidden">
          <.keybinding_bar keybindings={@breeze.keybindings} />
        </box>
      </box>
    </box>
    """
  end

  attr(:value, :string, default: "")
  attr(:send_spec, :string, default: "ctrl-enter,shift-enter,alt-enter")

  defp composer(assigns) do
    ~H"""
    <box class="width-full height-4 border-rounded border-stroke bg-panel padding-left-1 padding-right-1">
      <box
        id="composer"
        focusable
        implicit={CodingAgent.UI.Breeze.ComposerImplicit}
        cursor-blink={false}
        br-change="composer_changed"
        br-submit="send"
        composer-send={@send_spec}
        textarea-value={@value}
        textarea-placeholder="Message the agent… (Ctrl+Enter / Shift+Enter send · Enter adds a newline)"
        class="width-full height-full border-none"
      >
        {@value}
      </box>
    </box>
    """
  end

  # -- Events -----------------------------------------------------------------

  @impl true
  def handle_event("composer_changed", %{value: value}, term) do
    {:noreply, assign(term, composer: value)}
  end

  def handle_event("send", %{value: value}, term) do
    {:noreply, send_prompt(term, value)}
  end

  def handle_event(:input, event, term) do
    next =
      case Map.get(event, "key") do
        "y" -> overlay_decision(term, :yes)
        "n" -> overlay_decision(term, :no)
        "e" -> overlay_decision(term, :edit)
        "Escape" -> overlay_decision(term, :escape)
        key when is_binary(key) -> question_key(term, key)
        _ -> term
      end

    {:noreply, next}
  end

  def handle_event(_, _, term), do: {:noreply, term}

  # -- Session events ----------------------------------------------------------

  @impl true
  def handle_info({:agent, id, event}, %{assigns: %{session_id: id}} = term) do
    handle_info({:agent, event}, term)
  end

  def handle_info({:agent, _other_id, _event}, term), do: {:noreply, term}

  def handle_info({:agent, {:llm_deltas, delta}}, term) do
    {:noreply,
     term
     |> touch()
     |> update_in_assigns(&Map.put(&1, :stream, Map.get(&1, :stream, "") <> delta))}
  end

  def handle_info({:agent, {:reasoning_deltas, delta}}, term) do
    {:noreply,
     term
     |> touch()
     |> update_in_assigns(&Map.put(&1, :reasoning, Map.get(&1, :reasoning, "") <> delta))}
  end

  def handle_info({:agent, {:tool_started, name}}, term) do
    {:noreply, term |> touch() |> assign(active_tool: name)}
  end

  def handle_info({:agent, {:tool_executed, name, content, _args}}, term) do
    handle_info({:agent, {:tool_executed, name, content}}, term)
  end

  def handle_info({:agent, {:tool_executed, name, content}}, term) do
    term = flush_stream(term)
    entry = %{role: :tool, label: "tool · #{name}", text: Display.cap_lines(to_string(content))}
    {:noreply, term |> touch() |> append_entry(entry) |> assign(active_tool: nil)}
  end

  def handle_info({:agent, {:llm_message, text}}, term) do
    {:noreply, term |> touch() |> flush_stream(text) |> assign(stream: "", reasoning: "")}
  end

  def handle_info({:agent, {:info, text}}, term) do
    {:noreply, term |> touch() |> append_entry(%{role: :info, text: to_string(text)})}
  end

  def handle_info({:agent, {:status_changed, :running}}, term) do
    {:noreply, term |> touch() |> assign(status: :running, pending: []) |> focus_composer()}
  end

  def handle_info({:agent, {:status_changed, :idle}}, term) do
    {:noreply,
     term
     |> touch()
     |> assign(status: :idle, pending: [], budget_prompt: nil, doom_prompt: nil, active_tool: nil)
     |> focus_composer()}
  end

  def handle_info({:agent, {:status_changed, :interrupted, pending}}, term) do
    {:noreply,
     term
     |> touch()
     |> assign(status: :interrupted, pending: pending, active_tool: nil)
     |> focus_overlay()}
  end

  def handle_info({:agent, {:status_changed, :budget_reached, %{budget: budget}}}, term) do
    {:noreply,
     term
     |> touch()
     |> assign(status: :interrupted, budget_prompt: budget, pending: [])
     |> focus_overlay()}
  end

  def handle_info({:agent, {:status_changed, :doom_reached, %{tool: tool}}}, term) do
    {:noreply,
     term
     |> touch()
     |> assign(status: :interrupted, doom_prompt: tool, pending: [])
     |> focus_overlay()}
  end

  def handle_info({:agent, {:status_changed, :question_asked, %{questions: questions}}}, term) do
    {:noreply,
     term
     |> touch()
     |> assign(
       status: :interrupted,
       question_prompt: questions,
       question_state: %{index: 0, answers: [], selected: []},
       pending: []
     )
     |> focus_overlay()}
  end

  def handle_info({:agent, {:status_changed, :error, reason}}, term) do
    term = flush_stream(term)
    msg = "✖ turn failed: #{error_text(reason)}"

    {:noreply,
     term
     |> touch()
     |> append_entry(%{role: :info, text: msg})
     |> assign(status: :error, active_tool: nil)}
  end

  def handle_info({:agent, {:status_changed, status}}, term) do
    {:noreply, assign(term, status: status)}
  end

  def handle_info({:agent, {:status_changed, status, _detail}}, term) do
    {:noreply, assign(term, status: status)}
  end

  def handle_info({:agent, {:turn_started, agent}}, term) do
    {:noreply,
     term
     |> touch()
     |> assign(active_agent: agent, status: :running)}
  end

  def handle_info({:agent, {:context_compacted, _keep, _trigger, summary}}, term) do
    {:noreply,
     term
     |> touch()
     |> append_entry(%{role: :info, text: "· context compacted"})
     |> append_entry(%{role: :summary, text: summary})}
  end

  def handle_info({:agent, {:todos_updated, todos}}, term) do
    {:noreply, assign(term, todos: todos)}
  end

  def handle_info({:agent, {:binding_changed, meta}}, term) when is_map(meta) do
    root = Map.get(meta, :workspace_root) || term.assigns.workspace_root
    label = Map.get(meta, :active_sandbox) || term.assigns.sandbox_label
    note = "· moved to #{Map.get(meta, :workspace) || root}"

    {:noreply,
     term
     |> touch()
     |> assign(
       workspace: Map.get(meta, :workspace) || term.assigns.workspace,
       workspace_root: root,
       sandbox_label: label
     )
     |> append_entry(%{role: :info, text: note})}
  end

  def handle_info({:agent, {:subagent_started, _child_id, agent, model}}, term) do
    {:noreply,
     term
     |> touch()
     |> append_entry(%{role: :info, text: "· subagent started: #{agent} / #{model}"})}
  end

  def handle_info({:agent, {:subagent_finished, _child_id, outcome}}, term) do
    {:noreply,
     term
     |> touch()
     |> append_entry(%{role: :info, text: "· subagent finished: #{inspect(outcome)}"})}
  end

  def handle_info({:agent, {:provider_status, :down, reason}}, term) do
    {:noreply,
     term
     |> touch()
     |> append_entry(%{role: :info, text: "✖ provider unavailable: #{reason}"})}
  end

  def handle_info({:agent, {:provider_status, :up}}, term), do: {:noreply, term}

  def handle_info({:__run__, prompt}, term), do: {:noreply, send_prompt(term, prompt)}

  def handle_info({:__decided__, {:error, reason}}, term) do
    {:noreply,
     term
     |> touch()
     |> append_entry(%{role: :info, text: "· decision failed: #{inspect(reason)}"})}
  end

  def handle_info({:__decided__, _result}, term), do: {:noreply, term}

  def handle_info(_msg, term), do: {:noreply, term}

  # -- Actions -----------------------------------------------------------------

  defp send_prompt(term, raw) do
    text = String.trim(to_string(raw))

    if text == "" do
      term
    else
      session_id = term.assigns.session_id

      term =
        term
        |> append_entry(%{role: :user, text: text})
        |> touch()
        |> assign(composer: "", status: :running, stream: "", reasoning: "", active_tool: nil)
        |> focus_composer()

      if term.assigns.test_mode? do
        term
      else
        parent = self()

        Task.start(fn ->
          result = Session.run(session_id, text)
          send(parent, {:__ran__, result})
        end)

        term
      end
    end
  end

  defp overlay_decision(term, decision) do
    cond do
      term.assigns.pending != [] ->
        decide_pending(term, decision)

      term.assigns.budget_prompt != nil ->
        budget_decision(term, decision)

      term.assigns.doom_prompt != nil ->
        doom_decision(term, decision)

      term.assigns.question_prompt != nil ->
        question_enter_or_escape(term, decision)

      true ->
        term
    end
  end

  defp decide_pending(term, decision) when decision in [:yes, :no] do
    pending = term.assigns.pending
    choice = if decision == :yes, do: :approve, else: :reject

    decisions =
      Enum.map(pending, fn call ->
        {id, _name, _args} = ToolCall.normalize(call)
        %{id: id, decision: choice}
      end)

    if term.assigns.test_mode? do
      term |> assign(pending: [], status: :running) |> focus_composer()
    else
      parent = self()
      session_id = term.assigns.session_id

      Task.start(fn ->
        result = Session.decide(session_id, decisions)
        send(parent, {:__decided__, result})
      end)

      term |> assign(pending: [], status: :running) |> focus_composer()
    end
  end

  defp decide_pending(term, :edit) do
    term
    |> append_entry(%{
      role: :info,
      text: "· arg editing is not migrated to Breeze yet — use n to reject"
    })
  end

  defp decide_pending(term, :escape), do: decide_pending(term, :no)

  defp budget_decision(term, decision) when decision in [:yes, :no] do
    choice = if decision == :yes, do: :continue, else: :stop
    session_id = term.assigns.session_id

    unless term.assigns.test_mode? do
      Task.start(fn -> Session.budget_decision(session_id, choice) end)
    end

    term |> assign(budget_prompt: nil, status: :running) |> focus_composer()
  end

  defp budget_decision(term, _decision), do: term

  defp doom_decision(term, decision) when decision in [:yes, :no] do
    choice = if decision == :yes, do: :continue, else: :reject
    session_id = term.assigns.session_id

    unless term.assigns.test_mode? do
      Task.start(fn -> Session.doom_decision(session_id, choice) end)
    end

    term |> assign(doom_prompt: nil, status: :running) |> focus_composer()
  end

  defp doom_decision(term, _decision), do: term

  # Question wizard (simple single-select/multi-select by option number).
  defp question_key(term, key) do
    with true <- term.assigns.question_prompt != nil,
         {digit, ""} <- Integer.parse(key),
         true <- digit > 0 do
      question_select(term, digit)
    else
      _ -> term
    end
  end

  defp question_select(term, digit) do
    questions = term.assigns.question_prompt
    qstate = term.assigns.question_state || %{index: 0, answers: [], selected: []}
    index = qstate.index
    question = Enum.at(questions, index)
    options = Map.get(question || %{}, "options", [])
    option = Enum.at(options, digit - 1)

    if option do
      label = Map.get(option, "label")
      selected = if label, do: Enum.uniq(qstate.selected ++ [label]), else: qstate.selected
      assign(term, question_state: Map.put(qstate, :selected, selected))
    else
      term
    end
  end

  defp question_enter_or_escape(term, decision) do
    questions = term.assigns.question_prompt || []
    qstate = term.assigns.question_state || %{index: 0, answers: [], selected: []}

    case decision do
      :escape ->
        answer_current(term, questions, qstate, [])

      _ ->
        answer_current(term, questions, qstate, qstate.selected)
    end
  end

  defp answer_current(term, questions, qstate, selected) do
    answers = qstate.answers ++ [selected]
    next = qstate.index + 1

    if next >= length(questions) do
      session_id = term.assigns.session_id

      unless term.assigns.test_mode? do
        Task.start(fn -> Session.answer_question(session_id, answers) end)
      end

      term
      |> assign(question_prompt: nil, question_state: nil, status: :running)
      |> focus_composer()
    else
      assign(term, question_state: %{index: next, answers: answers, selected: []})
    end
  end

  # -- Display / helpers -------------------------------------------------------

  defp flush_stream(term, final_text \\ nil) do
    reasoning = String.trim(term.assigns.reasoning)
    stream = String.trim(term.assigns.stream)

    term =
      if reasoning != "" do
        append_entry(term, %{role: :reasoning, text: reasoning})
      else
        term
      end

    text =
      cond do
        is_binary(final_text) and String.trim(final_text) != "" -> final_text
        stream != "" -> stream
        true -> ""
      end

    term =
      if String.trim(text) != "" do
        append_entry(term, %{role: :assistant, text: text})
      else
        term
      end

    assign(term, stream: "", reasoning: "")
  end

  defp append_entry(%{assigns: %{mode: :inline}} = term, entry) do
    if is_pid(Map.get(term, :server)) do
      Breeze.View.append_scrollback(term, Transcript.format_for_scrollback(entry))
    else
      term
    end
  end

  defp append_entry(%{assigns: %{mode: :panel}} = term, entry) do
    update_in_assigns(
      term,
      &Map.update(&1, :entries, [entry], fn entries -> entries ++ [entry] end)
    )
  end

  defp maybe_seed_history(term, session_id, :panel) do
    entries = session_id |> Store.display() |> Enum.map(&Transcript.from_display/1)
    assign(term, entries: entries)
  end

  defp maybe_seed_history(term, session_id, :inline) do
    if is_pid(Map.get(term, :server)) do
      Enum.reduce(Store.display(session_id), term, fn row, acc ->
        entry = Transcript.from_display(row)
        Breeze.View.append_scrollback(acc, Transcript.format_for_scrollback(entry))
      end)
    else
      term
    end
  end

  defp focus_composer(term), do: Breeze.View.focus(term, "composer")
  defp focus_overlay(term), do: Breeze.View.focus(term, "overlay")
  defp touch(term), do: term

  defp update_in_assigns(%{assigns: assigns} = term, fun) do
    %{term | assigns: fun.(assigns)}
  end

  defp initial_focus(assigns) do
    if assigns.pending != [] or assigns.budget_prompt != nil or assigns.doom_prompt != nil or
         assigns.question_prompt != nil do
      "overlay"
    else
      "composer"
    end
  end

  defp status_text(assigns) do
    status =
      case assigns.status do
        :idle -> "○ idle"
        :running -> "⠋ running"
        :streaming -> "⠋ streaming"
        :interrupted -> "◆ waiting"
        :error -> "✖ error"
        other -> "○ #{other}"
      end

    activity = if assigns.active_tool, do: " · running #{assigns.active_tool}", else: ""
    todo = if assigns.todos not in [nil, []], do: " · #{length(assigns.todos)} todos", else: ""

    "#{status} · #{assigns.active_agent || assigns.agent} · #{assigns.model}#{activity}#{todo}"
  end

  defp stream_preview(assigns) do
    text = if assigns.stream != "", do: assigns.stream, else: assigns.reasoning

    text
    |> to_string()
    |> String.replace("\n", " ")
    |> String.slice(-120, 120)
    |> String.trim()
  end

  defp overlay(assigns) do
    cond do
      assigns.pending != [] -> :approval
      assigns.budget_prompt != nil -> :budget
      assigns.doom_prompt != nil -> :doom
      assigns.question_prompt != nil -> :question
      true -> nil
    end
  end

  defp overlay_title(%{overlay: :approval}), do: "Approval required"

  defp overlay_title(%{overlay: :budget, budget_prompt: budget}),
    do: "Turn budget reached (#{budget} rounds)"

  defp overlay_title(%{overlay: :doom, doom_prompt: tool}), do: "Repeated call detected: #{tool}"
  defp overlay_title(%{overlay: :question}), do: "Question from the agent"
  defp overlay_title(_), do: nil

  defp overlay_lines(%{overlay: :approval, pending: pending}) do
    pending
    |> Enum.take(6)
    |> Enum.map(fn call ->
      {id, name, args} = ToolCall.normalize(call)
      summary = args |> inspect() |> String.slice(0, 100)
      "• #{name} (#{id}) #{summary}"
    end)
  end

  defp overlay_lines(%{overlay: :budget}),
    do: ["Continue with a fresh tool-round budget or wrap up?"]

  defp overlay_lines(%{overlay: :doom, doom_prompt: tool}),
    do: ["The model repeated #{tool} three rounds in a row."]

  defp overlay_lines(%{overlay: :question, question_prompt: questions, question_state: qstate}) do
    qstate = qstate || %{index: 0, selected: []}
    question = Enum.at(questions, qstate.index) || %{}
    options = Map.get(question, "options", [])

    ([to_string(Map.get(question, "question", "")), ""] ++
       options)
    |> Enum.with_index(1)
    |> Enum.map(fn {opt, i} ->
      mark = if Map.get(opt, "label") in qstate.selected, do: "●", else: "○"
      "#{i}. #{mark} #{Map.get(opt, "label")} — #{Map.get(opt, "description") || ""}"
    end)
  end

  defp overlay_lines(_), do: []

  defp overlay_hint(%{overlay: :approval}), do: "y approve · n reject · e edit · Esc reject"
  defp overlay_hint(%{overlay: :budget}), do: "y continue · n stop"
  defp overlay_hint(%{overlay: :doom}), do: "y continue · n reject"
  defp overlay_hint(%{overlay: :question}), do: "1-9 pick option · Enter confirm · Esc skip"
  defp overlay_hint(_), do: ""

  defp agent_name(%{name: name}) when is_binary(name), do: name
  defp agent_name(_), do: nil

  defp budget_prompt(%{budget_pause: %{budget: budget}}), do: budget
  defp budget_prompt(_), do: nil

  defp doom_prompt(%{doom_pause: %{tool: tool}}), do: tool
  defp doom_prompt(_), do: nil

  defp question_prompt(%{question_pause: %{questions: questions}}), do: questions
  defp question_prompt(_), do: nil

  defp workspace_name(state) do
    case CodingAgent.Core.Session.State.workspace(state) do
      nil -> nil
      workspace -> workspace.name || workspace.root
    end
  end

  defp workspace_root(state) do
    CodingAgent.Core.Session.State.workspace_root(state)
  end

  defp active_sandbox_label(state) do
    case CodingAgent.Core.Session.State.sandbox(state) do
      nil -> nil
      sandbox -> CodingAgent.Core.Workspace.Sandbox.label(sandbox)
    end
  end

  defp error_text(reason) when is_binary(reason), do: reason
  defp error_text(reason), do: inspect(reason)

  # -- Session start/attach ----------------------------------------------------

  defp start_or_attach_session(opts, test_mode?) do
    cond do
      is_binary(opts[:session_id]) ->
        case Session.state(opts[:session_id]) do
          {:ok, state} -> {opts[:session_id], state}
          _ -> start_fresh(opts, test_mode?)
        end

      is_binary(opts[:resume_id]) ->
        resume_session(opts[:resume_id], test_mode?)

      true ->
        start_fresh(opts, test_mode?)
    end
  end

  defp resume_session(resume_id, test_mode?) do
    with {:ok, full_id} <- Store.resolve_id(resume_id),
         {:ok, state} <- Store.load(full_id),
         {:ok, _pid} <- Session.resume(state, interactive: true, test_mode: test_mode?),
         {:ok, live} <- Session.state(full_id) do
      {full_id, live}
    else
      _ -> fail_session_start("could not resume #{resume_id}")
    end
  end

  defp start_fresh(opts, test_mode?) do
    id = opts[:session_id] || Session.new_id()
    workspace = opts[:workspace] || Workspace.from_root(File.cwd!())
    sandboxes = opts[:sandboxes] || []
    snapshot = Config.snapshot(workspace, List.first(sandboxes))
    model = opts[:model] || Config.model(snapshot) || raise(Config.no_model_message())

    session_opts =
      [
        id: id,
        workspace: workspace,
        sandboxes: sandboxes,
        model: model,
        agent: opts[:agent],
        interactive: Keyword.get(opts, :interactive, true),
        test_mode: test_mode?,
        turn_runner: opts[:turn_runner],
        subagent_runner: opts[:subagent_runner],
        idle_compaction_runner: opts[:idle_compaction_runner],
        cost_module: opts[:cost_module]
      ]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    case Session.Supervisor.start_session(session_opts) do
      {:ok, _pid} ->
        {:ok, state} = Session.state(id)
        {id, state}

      {:error, reason} ->
        fail_session_start("could not start session: #{inspect(reason)}")
    end
  end

  defp fail_session_start(message), do: raise(ArgumentError, message)
end
