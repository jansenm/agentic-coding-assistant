# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.BreezeTui do
  @moduledoc """
  Breeze-native coding-agent TUI (ADR 056, phase 01 migration).

  This is the product TUI (`mix tui` and the OTP release). The default
  fixed-panel layout keeps the live sidebar on the left and renders the
  transcript in a bounded right column above the command deck; `--inline`
  selects the inline-scrollback layout for terminal-owned history. Plain
  Enter ALWAYS inserts a newline; Ctrl+Enter / Shift+Enter send
  (configurable through `ui.toml` `[keys]`). Streaming deltas update the
  live deck; completed entries land in the transcript column (panel) or
  terminal scrollback (inline). Session/store/binding logic stays
  renderer-independent.
  """

  use Breeze.View
  import Breeze.Blocks

  alias CodingAgent.Core.{Agent, Config, Control, ToolCall}
  alias CodingAgent.Core.Providers.{Catalog, Discovery}
  alias CodingAgent.Core.Session
  alias CodingAgent.Core.Session.{Export, Prompt, State, Store, Timing, ToolRunner, Usage}
  alias CodingAgent.Core.Tools.{Escalation, ListFiles}
  alias CodingAgent.Core.Workspace
  alias CodingAgent.Core.Workspace.Review
  alias CodingAgent.UI.Breeze.{ComposerImplicit, Dialog, KeyEvent, Sidebar, Transcript}

  alias CodingAgent.UI.{
    About,
    CommandText,
    Commands,
    Display,
    Format,
    Keymap,
    Menu,
    ProviderHealth,
    SandboxStatus,
    Scroll,
    Stats,
    Tabs
  }

  # Esc confirmation windows: a lone Esc never stops or quits, a second
  # Esc within the window does.
  @stop_confirm_window 1_500
  @quit_confirm_window 3_000
  @menu_timeout 1_000
  @composer_base_height 8
  @composer_max_height 14
  @composer_chrome 2
  @spin_ms 120
  # Streaming deltas arrive far faster than a readable frame cadence; one
  # full Breeze render parses markdown for the transcript, so invalidating
  # per delta buried input behind a render train (the old TUI's message
  # storm, back on Breeze). Deltas only fold text and mark themselves
  # invalid; one timer tick per window does the single render. 60ms reads
  # as live (~16fps) while keeping input between frames.
  @stream_render_ms 60
  @spinner_frames ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

  # The question dialog wraps at the dialog's width, but not at a wider one:
  # on a 200-column terminal a sentence running the full width is harder to
  # read than the same sentence in a narrow column, and the human is reading
  # it in order to answer. 100 is the owner's number (2026-12-27).
  @question_text_width 100

  @impl true
  def mount(opts, term) do
    mode = Keyword.get(opts, :mode, :panel)
    test_mode? = Keyword.get(opts, :test_mode, false) in [true, "true"]
    keymap = Keyword.get(opts, :keymap) || Keymap.load()

    {command_keys, command_warnings} =
      case Keyword.get(opts, :command_keys) do
        %{} = overrides -> {overrides, []}
        _ -> Commands.load_overrides()
      end

    command_note =
      case command_warnings do
        [] -> nil
        warnings -> "· ui.toml [commands]: " <> Enum.join(warnings, "; ")
      end

    {session_id, state, startup_picker_root} =
      case picker_start_root(opts, test_mode?) do
        {:ok, workspace_context, root} ->
          context = Keyword.get(opts, :sandboxes, []) || []

          state =
            State.new(
              id: "picker",
              context: nil,
              workspace: workspace_context,
              sandboxes: context,
              model: Keyword.get(opts, :model),
              status: :idle
            )

          {nil, state, root}

        :none ->
          {id, attached} = start_or_attach_session(opts, test_mode?)
          Session.subscribe(id)
          {id, attached, nil}
      end

    workspace = workspace_name(state)
    questions = question_prompt(state)

    health_runner = Keyword.get(opts, :provider_health_runner)

    health_check? =
      is_function(health_runner, 2) or
        (not test_mode? and not Keyword.has_key?(opts, :turn_runner) and
           Keyword.get(opts, :provider_health, true) not in [false, "false"])

    assigns = %{
      mode: mode,
      session_id: session_id,
      title: Map.get(state, :title) || workspace,
      workspace: workspace,
      workspace_root: workspace_root(state),
      workspace_kind: workspace_kind(state),
      workspace_project: workspace_project(state),
      workspace_topic: workspace_topic(state),
      sandbox_label: active_sandbox_label(state),
      sandboxes: sandbox_summaries(state),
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
      # how far one page key moves the panel transcript (ui.toml [scroll]);
      # read once at mount like the keymap.
      scroll_step: Keyword.get(opts, :scroll_step) || Scroll.load(),
      command_keys: command_keys,
      active_tool: nil,
      todos: Map.get(state, :todos, []),
      sidebar_visible?: Keyword.get(opts, :sidebar, true),
      usage: Usage.from_map(Map.get(state, :usage)),
      timing: Timing.restore(Map.get(state, :timing)),
      session_effort: Map.get(state, :reasoning_effort),
      compaction_window: Map.get(state, :context_window, 0) || 0,
      compaction_soft: Map.get(state, :compaction_soft_limit, 0) || 0,
      compaction_hard: Map.get(state, :compaction_hard_limit, 0) || 0,
      context_window_source: Map.get(state, :context_window_source),
      trailer_bytes: 0,
      provider_down?: false,
      pending: Map.get(state, :pending_tool_calls, []),
      budget_prompt: budget_prompt(state),
      doom_prompt: doom_prompt(state),
      question_prompt: questions,
      question_state: initial_question_state(questions),
      palette: nil,
      file_popup: nil,
      command_popup: nil,
      tabs: Tabs.new(),
      child_emitted: %{},
      overlay_lines: nil,
      overlay_scroll: 0,
      overlay_title_override: nil,
      overlay_copy: nil,
      menu_pending?: false,
      menu_timer: nil,
      menu_popup: nil,
      note: command_note,
      tool_output_expanded?: false,
      debug_visible?: false,
      history: recall_from_state(state),
      history_index: nil,
      history_draft: nil,
      stop_confirm?: false,
      stop_armed_at: 0,
      quit_confirm?: false,
      quit_armed_at: 0,
      test_mode?: test_mode?,
      health_check?: health_check?,
      health_runner: health_runner,
      health_checked: MapSet.new(),
      last_activity_at: nil,
      tool_started_at: nil,
      spin_frame: 0,
      spin_timer: nil,
      stream_render_timer: nil,
      entry_cache_refresh_timer: nil,
      startup_picker?: startup_picker_root != nil,
      picker_opts: if(startup_picker_root, do: opts, else: nil),
      # Per-view task supervision (OTP review finding 5): every async
      # Session/Store/Export action runs as a monitored task under this
      # supervisor; it is stopped when the view process ends, taking the
      # view's background work with it.
      task_supervisor: start_view_task_supervisor(),
      ui_tasks: %{},
      inventory_runner: Keyword.get(opts, :inventory_runner),
      workspace_creation_runner: Keyword.get(opts, :workspace_creation_runner),
      workspace_context_resolver: Keyword.get(opts, :workspace_context_resolver),
      review: nil,
      review_runner: Keyword.get(opts, :review_runner),
      undo_runner: Keyword.get(opts, :undo_runner),
      model_discovery_runner: Keyword.get(opts, :model_discovery_runner),
      confirm: nil,
      inventory_entries: nil,
      inventory_warning: nil,
      transition_prompt: nil,
      handoff_artifact: nil,
      handoff_editing: nil
    }

    term = assign(term, assigns)

    term =
      if startup_picker_root do
        palette = new_session_palette(startup_picker_root, mode == :inline)
        term = assign(term, palette: palette)
        term = reload_session_palette(term, palette)
        focus_overlay(term)
      else
        term =
          if is_binary(session_id) and session_id != "",
            do: seed_history_after_switch(term, session_id),
            else: term

        Breeze.View.focus(term, initial_focus(assigns))
      end

    if prompt = Keyword.get(opts, :initial_prompt) do
      if is_nil(startup_picker_root) do
        send(self(), {:__run__, prompt})
      end
    end

    # A view can mount onto a session whose turn is already in flight (attach,
    # resume, a tab switch): the status line then shows a spinner from the
    # first frame, so the timer has to be armed here too — otherwise that
    # glyph never moves.
    {:ok, term |> ensure_spin_timer() |> maybe_check_provider_health()}
  end

  # Start a per-view Task.Supervisor linked to this view process. A link to
  # a normal GenServer.stop is ignored by the supervisor, so a tiny watcher
  # stops it when the view ends normally; an abnormal view exit kills it
  # through the link (OTP review finding 5).
  defp start_view_task_supervisor do
    {:ok, supervisor} = Task.Supervisor.start_link()
    view = self()

    spawn(fn ->
      view_ref = Process.monitor(view)
      supervisor_ref = Process.monitor(supervisor)

      receive do
        {:DOWN, ^view_ref, :process, ^view, _reason} ->
          stop_view_task_supervisor(supervisor)

        {:DOWN, ^supervisor_ref, :process, ^supervisor, _reason} ->
          :ok
      end
    end)

    supervisor
  end

  defp stop_view_task_supervisor(supervisor) do
    if Process.alive?(supervisor), do: Supervisor.stop(supervisor, :shutdown)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp run_ui_task(term, kind, fun) when is_function(fun, 0) do
    task = Task.Supervisor.async_nolink(term.assigns.task_supervisor, fun)
    track_ui_task(term, task, kind)
  end

  defp track_ui_task(term, task, kind) do
    update_in_assigns(term, fn assigns ->
      tasks = Map.get(assigns, :ui_tasks, %{})
      Map.put(assigns, :ui_tasks, Map.put(tasks, task.ref, {kind, task.pid}))
    end)
  end

  defp untrack_ui_task(term, ref) do
    update_in_assigns(term, fn assigns ->
      tasks =
        assigns
        |> Map.get(:ui_tasks, %{})
        |> Map.delete(ref)

      Map.put(assigns, :ui_tasks, tasks)
    end)
  end

  @impl true
  def render(assigns) do
    screen_height = get_in(assigns, [:breeze, :terminal, :height]) || 24
    screen_width = get_in(assigns, [:breeze, :terminal, :width]) || 80

    %{sidebar?: sidebar_visible?, sidebar: sidebar_width, content: content_width} =
      Sidebar.layout_widths(screen_width, Map.get(assigns, :sidebar_visible?, true))

    tab_line = Tabs.tab_line(assigns.tabs) || ""
    tab_rows = if tab_line == "", do: 0, else: 1
    composer_height = composer_height(assigns, content_width, tab_rows)
    deck_height = deck_height_for(assigns, content_width, tab_rows)
    header_visible? = assigns.mode == :panel and not sidebar_visible?
    header_height = if header_visible?, do: 1, else: 0
    transcript_height = max(screen_height - header_height - deck_height, 1)

    overlay = overlay(assigns)
    assigns = Map.put(assigns, :overlay, overlay)
    confirm_modal = confirm_modal_view(assigns, screen_width, screen_height)
    overlay_hint_text = fit_overlay_text(overlay_hint(assigns), assigns)
    overlay_width = overlay_text_width(assigns)

    overlay_footer_lines =
      assigns
      |> overlay_footer()
      |> Dialog.footer_lines(overlay_width)
      |> Enum.map(&Dialog.fit_line(&1, overlay_width))

    overlay_body_height =
      max(
        transcript_height - 5 - if(overlay_hint_text == "", do: 0, else: 1) -
          length(overlay_footer_lines),
        1
      )

    overlay_content_lines =
      (Map.get(assigns, :overlay_lines) || overlay_lines(assigns))
      |> Dialog.normalize_lines()
      |> Enum.map(&Dialog.fit_line(&1, overlay_width))

    overlay_content_lines =
      if overlay == :text_overlay do
        start =
          Map.get(assigns, :overlay_scroll, 0)
          |> max(0)
          |> min(max(length(overlay_content_lines) - overlay_body_height, 0))

        Enum.slice(overlay_content_lines, start, overlay_body_height)
      else
        overlay_content_lines
      end

    {transcript_scroll_offset, transcript_lines} =
      if assigns.mode == :panel do
        Transcript.viewport_lines(
          raw_panel_entries(assigns),
          transcript_height,
          Tabs.scroll_offset(assigns.tabs),
          max(content_width - 2, 10)
        )
      else
        {0, []}
      end

    assigns =
      assigns
      |> Map.put(:transcript_scroll_offset, transcript_scroll_offset)
      |> Map.put(:transcript_lines, transcript_lines)

    assigns =
      assign(assigns, %{
        row_class:
          if(assigns.mode == :panel,
            do: "inline width-full height-full bg",
            else: "inline width-full height-#{deck_height}"
          ),
        main_class:
          if(assigns.mode == :panel,
            do: "width-full height-full",
            else: "width-full height-#{deck_height}"
          ),
        sidebar_class:
          if(assigns.mode == :panel,
            do:
              "width-#{sidebar_width} height-full bg-panel padding-left-1 padding-right-1 overflow-hidden",
            else:
              "width-#{sidebar_width} height-#{deck_height} bg-panel padding-left-1 padding-right-1 overflow-hidden"
          ),
        root_class:
          if(assigns.mode == :panel,
            do: "width-full height-full bg",
            else: "width-full height-#{deck_height}"
          ),
        deck_class:
          if(assigns.mode == :panel,
            do: "width-full bg-panel padding-left-1 padding-right-1 height-#{deck_height}",
            else: "width-full bg-panel padding-left-1 padding-right-1 height-#{deck_height}"
          ),
        transcript_height: transcript_height,
        composer_height: composer_height,
        composer_text_height: max(composer_height - @composer_chrome - tab_rows, 1),
        tab_line: tab_line,
        setup_text: composer_setup_text(assigns),
        transcript_id:
          case Tabs.active_id(assigns.tabs) do
            nil -> "transcript"
            id -> "transcript-#{id}"
          end,
        sidebar_visible: sidebar_visible?,
        sidebar_lines:
          if(sidebar_visible?,
            do: sidebar_lines(assigns, sidebar_width, screen_height, deck_height),
            else: []
          ),
        header_visible: header_visible?,
        header_text: BackBreeze.String.truncate(header_text(assigns), max(content_width - 2, 1)),
        footer_keybindings: footer_keybindings(assigns),
        status_text: status_text(assigns),
        note_text: note_text(assigns),
        stream_preview: stream_preview(assigns),
        debug_text: debug_text(assigns),
        overlay_title: fit_overlay_text(overlay_title(assigns), assigns),
        overlay_lines: overlay_content_lines,
        overlay_footer_lines: overlay_footer_lines,
        question_custom: question_custom_value(assigns),
        question_custom_lines: question_custom_lines(assigns, overlay_width),
        confirm_modal: confirm_modal,
        overlay_hint: overlay_hint_text,
        overlay_body_height: overlay_body_height,
        overlay_in_transcript?: assigns.mode == :panel and assigns.overlay != nil,
        deck_overlay?: assigns.overlay != nil and assigns.mode != :panel
      })

    ~H"""
    <box class={@root_class}>
      <box class={@row_class}>
        <box :if={@sidebar_visible} class={@sidebar_class}>
          <box :for={line <- @sidebar_lines} class="inline width-full height-1 overflow-hidden">
            <box :for={part <- line.parts} class={part.class}>{part.text}</box>
          </box>
        </box>
        <box class={@main_class}>
          <box
            :if={@header_visible}
            class="inline width-full height-1 bg-panel padding-left-1 padding-right-1"
          >
            <box class="inline bold">{@header_text}</box>
          </box>
          <box :if={@mode == :panel} class="width-full bg" style={%{height: @transcript_height}}>
            <box
              :if={@overlay_in_transcript?}
              id="overlay_frame"
              class="width-full height-full overflow-hidden bg-panel border-rounded border-warning padding-left-1 padding-right-1 padding-top-1 padding-bottom-1"
            >
              <box class="bold text-warning">{@overlay_title}</box>
              <box :if={@overlay_hint != ""} class="text-muted">{@overlay_hint}</box>
              <.scroll
                id="overlay"
                class={"width-full height-#{@overlay_body_height}"}
              >
                <box
                  :for={line <- @overlay_lines}
                  class={"inline width-full height-1 overflow-hidden #{Map.get(line, :class) || ""}"}
                >
                  <box :for={span <- line.spans} class={span.class || ""}>{span.text}</box>
                </box>
              </.scroll>
              <.question_custom
                :if={@overlay == :question}
                value={@question_custom}
                keymap={@keymap}
                send_spec={@send_spec}
                lines={@question_custom_lines}
              />
              <box :if={@overlay_footer_lines != []} class="width-full">
                <box
                  :for={line <- @overlay_footer_lines}
                  class={"inline width-full height-1 overflow-hidden #{Map.get(line, :class) || ""}"}
                >
                  <box :for={span <- line.spans} class={span.class || ""}>{span.text}</box>
                </box>
              </box>
            </box>
            <box
              :if={not @overlay_in_transcript?}
              id={@transcript_id}
              class="width-full height-full overflow-hidden padding-left-1 padding-right-1"
            >
              <box
                :for={line <- @transcript_lines}
                class={"width-full height-1 overflow-hidden " <> line.class}
              >
                {line.spans}
              </box>
            </box>
          </box>
          <box class={@deck_class}>
            <box
              :if={@deck_overlay?}
              id="overlay"
              focusable
              implicit={Breeze.Implicit.Scroll}
              class={overlay_class(@overlay) <> " overflow-scroll scrollbar-arrows"}
            >
              <box class="bold text-warning">{@overlay_title}</box>
              <box :if={@overlay_hint != ""} class="text-muted">{@overlay_hint}</box>
              <box
                :for={line <- @overlay_lines}
                class={"inline width-full height-1 overflow-hidden #{Map.get(line, :class) || ""}"}
              >
                <box :for={span <- line.spans} class={span.class || ""}>{span.text}</box>
              </box>
              <.question_custom
                :if={@overlay == :question}
                value={@question_custom}
                keymap={@keymap}
                send_spec={@send_spec}
                lines={@question_custom_lines}
              />
              <box :if={@overlay_footer_lines != []} class="width-full">
                <box
                  :for={line <- @overlay_footer_lines}
                  class={"inline width-full height-1 overflow-hidden #{Map.get(line, :class) || ""}"}
                >
                  <box :for={span <- line.spans} class={span.class || ""}>{span.text}</box>
                </box>
              </box>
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
            <box
              :if={@menu_pending?}
              id="menu_capture"
              focusable
              class="width-full height-1 overflow-hidden text-accent"
            >
              <box class="text-accent">{@note_text}</box>
            </box>
            <box :if={not @menu_pending?} class="width-full height-1 overflow-hidden text-muted">
              <box :if={@note_text != ""} class="text-accent">{@note_text}</box>
              <box :if={@note_text == "" and @stream_preview != ""} class="text">
                {@stream_preview}
              </box>
              <box :if={@note_text == "" and @stream_preview == ""} class="text-muted"></box>
            </box>
            <box
              :if={@debug_visible?}
              class="width-full height-1 overflow-hidden text-muted"
            >
              {@debug_text}
            </box>
            <box
              id="composer_setup"
              class="width-full height-1 overflow-hidden text-muted"
            >
              {@setup_text}
            </box>
            <.composer
              value={@composer}
              send_spec={@send_spec}
              keymap={@keymap}
              composer_height={@composer_height}
              composer_text_height={@composer_text_height}
              tab_line={@tab_line}
            />
            <box class="inline width-full height-1 overflow-hidden">
              <.keybinding_bar keybindings={@footer_keybindings} />
            </box>
          </box>
        </box>
      </box>
      <.modal
        :if={@confirm_modal != nil}
        id="confirm_modal"
        width={@confirm_modal.width}
        height={@confirm_modal.height}
        dim
        br-change="confirm_modal_close"
      >
        <:title>{@confirm_modal.title}</:title>
        <box class="width-full height-full padding-left-2 padding-right-2 padding-top-2">
          <box
            :for={line <- @confirm_modal.lines}
            class={"inline width-full height-1 overflow-hidden #{Map.get(line, :class) || ""}"}
          >
            <box :for={span <- line.spans} class={span.class || ""}>{span.text}</box>
          </box>
        </box>
      </.modal>
    </box>
    """
  end

  # The free-text answer of the question wizard. It is the COMPOSER's control
  # (`ComposerImplicit` over `Breeze.Implicit.Textarea`) with the same keymap
  # and the same send specification, so the two fields cannot drift: Enter
  # inserts a newline in both, and what sends is `[keys] send_input` in both
  # (Ctrl+Enter / Shift+Enter / Alt+Enter by default). Cursor movement,
  # Backspace, Delete, word deletes and paste come from the one editing
  # implementation the prompt uses; the view only receives the resulting value
  # (`question_custom_changed`) or the submit (`question_custom_submit`) and
  # edits no text itself.
  attr(:value, :string, default: "")
  attr(:keymap, :any, default: nil)
  attr(:send_spec, :string, default: nil)
  attr(:lines, :integer, default: 1)

  defp question_custom(assigns) do
    ~H"""
    <box class="width-full height-1 padding-left-1">
      <box
        id="question_custom"
        focusable
        implicit={ComposerImplicit}
        cursor-blink={false}
        br-change="question_custom_changed"
        br-submit="question_custom_submit"
        composer-keymap={@keymap}
        composer-send={@send_spec}
        textarea-value={@value}
        textarea-submit-on-enter={false}
        textarea-placeholder="your answer — Enter for a new line, Ctrl+Enter sends"
        class={"width-full height-#{@lines} border-none"}
      >
        {@value}
      </box>
    </box>
    """
  end

  attr(:value, :string, default: "")
  attr(:send_spec, :string, default: "ctrl-enter,shift-enter,alt-enter")
  attr(:keymap, :any, default: nil)
  attr(:composer_height, :integer, default: 8)
  attr(:composer_text_height, :integer, default: 6)
  attr(:tab_line, :string, default: "")

  defp composer(assigns) do
    ~H"""
    <box class={"width-full height-#{@composer_height} border-rounded border-stroke bg-panel padding-left-1 padding-right-1"}>
      <box
        :if={@tab_line != ""}
        id="tab_strip"
        class="width-full height-1 overflow-hidden text-muted"
      >
        {@tab_line}
      </box>
      <box
        id="composer"
        focusable
        implicit={CodingAgent.UI.Breeze.ComposerImplicit}
        cursor-blink={false}
        br-change="composer_changed"
        br-submit="send"
        composer-send={@send_spec}
        composer-keymap={@keymap}
        textarea-value={@value}
        textarea-placeholder="Message the agent… (Ctrl+Enter / Shift+Enter send · Enter adds a newline)"
        class={"width-full height-#{@composer_text_height} border-none"}
      >
        {@value}
      </box>
    </box>
    """
  end

  # -- Events -----------------------------------------------------------------

  @impl true
  def handle_event("composer_changed", {:key_action, action}, term) do
    run_key_action(clear_note(term), action)
  end

  def handle_event("composer_changed", %{value: value}, term) do
    term =
      assign(term,
        composer: value,
        stop_confirm?: false,
        quit_confirm?: false,
        note: nil
      )

    cond do
      value == "/" and term.assigns.command_popup == nil ->
        {:noreply, open_command_popup(term)}

      true ->
        case file_trigger(value) do
          {:ok, base, query} ->
            if term.assigns.file_popup == nil do
              {:noreply, open_file_popup(term, base, query, value)}
            else
              {:noreply, term}
            end

          :none ->
            {:noreply, term}
        end
    end
  end

  # The free-text answer's own events. `question_custom_changed` is what the
  # field emits after it has edited the value — typing, Backspace, Delete, a
  # paste, a newline — so this handler assigns and does no editing of its own.
  #
  # The field shares the composer's implicit, so it also shares the composer's
  # keymap: Esc arrives as `:interrupt` and means "skip this question" here,
  # and the other view actions (abort the turn, scroll, switch agent, open the
  # menu) have no meaning inside a dialog — they are swallowed rather than
  # leaking into the session.
  def handle_event("question_custom_changed", {:key_action, :interrupt}, term) do
    {:noreply, question_cancel(term)}
  end

  def handle_event("question_custom_changed", {:key_action, _action}, term) do
    {:noreply, term}
  end

  def handle_event("question_custom_changed", %{value: value}, term) do
    case question_state(term) do
      %{custom: custom} = qstate when is_binary(custom) ->
        {:noreply, assign(term, question_state: %{qstate | custom: value, selected: []})}

      _ ->
        {:noreply, term}
    end
  end

  def handle_event("question_custom_submit", %{value: value}, term) do
    case question_state(term) do
      %{custom: custom} = qstate when is_binary(custom) ->
        {:noreply, question_confirm(assign(term, question_state: %{qstate | custom: value}))}

      _ ->
        {:noreply, term}
    end
  end

  def handle_event("send", %{value: value}, term) do
    if is_binary(term.assigns.handoff_editing) do
      {:noreply, save_handoff_edit(clear_note(term), term.assigns.handoff_editing, value)}
    else
      case send_prompt(clear_note(term), value) do
        {:stop, term} -> {:stop, term}
        term -> {:noreply, term}
      end
    end
  end

  def handle_event(:input, event, term) do
    term = clear_note(term)
    key = Map.get(event, "key")

    cond do
      term.assigns.confirm != nil ->
        {:noreply, confirm_input(term, event)}

      term.assigns.file_popup != nil ->
        {:noreply, file_popup_key(term, event)}

      term.assigns.command_popup != nil ->
        command_popup_input(term, event)

      term.assigns.review != nil ->
        {:noreply, review_input(term, event)}

      term.assigns.palette != nil ->
        case palette_input(term, event) do
          {:stop, term} -> {:stop, term}
          term -> {:noreply, term}
        end

      term.assigns.menu_pending? ->
        menu_pending_input(term, event)

      term.assigns.menu_popup != nil ->
        menu_popup_input(term, event)

      # The question wizard owns its own keys: y/n/e are ordinary answer
      # text there, and Enter confirms instead of being parsed as a digit.
      term.assigns.question_prompt != nil ->
        {:noreply, question_input(term, event)}

      pause_dialog?(term) ->
        decision_input(term, event)

      term.assigns.transition_prompt != nil ->
        {:noreply, transition_prompt_input(term, event)}

      term.assigns.handoff_artifact != nil and key in ["e", "E", "r", "R", "d", "D"] ->
        {:noreply, handoff_preview_key(term, key)}

      key in ["y", "Y"] and stats_overlay?(term.assigns) and
          is_binary(Map.get(term.assigns, :overlay_copy)) ->
        {:noreply, copy_stats(term)}

      term.assigns.overlay_lines != nil and
          key in ["ArrowUp", "ArrowDown", "PageUp", "PageDown", "Home", "End"] ->
        {:noreply, scroll_text_overlay(term, key)}

      key == "Escape" and term.assigns.overlay_lines != nil ->
        {:noreply, close_overlay(term)}

      delta = wheel_scroll_delta(event) ->
        {:noreply, scroll_transcript(term, delta)}

      true ->
        keymap_input(term, event)
    end
  end

  def handle_event("confirm_modal_close", _event, term) do
    {:noreply, close_confirm(term)}
  end

  def handle_event(_, _, term), do: {:noreply, term}

  defp wheel_scroll_delta(%{"mouse" => %{"button" => button} = mouse})
       when button in ["wheel_up", "wheel_down"] do
    repeat =
      case Map.get(mouse, "repeat") do
        n when is_integer(n) and n > 0 -> n
        _ -> 1
      end

    if button == "wheel_up", do: 2 * repeat, else: -2 * repeat
  end

  defp wheel_scroll_delta(_event), do: nil

  defp pause_dialog?(term) do
    term.assigns.pending != [] or term.assigns.budget_prompt != nil or
      term.assigns.doom_prompt != nil
  end

  # Whether the held round asks for the network. Only then does "always for
  # this repository" mean anything, so only then is the key offered and
  # explained.
  defp network_request?(pending) when is_list(pending) do
    Enum.any?(pending, fn call ->
      {_id, _name, args} = ToolCall.normalize(call)
      Escalation.granted?(args, :network)
    end)
  end

  defp network_request?(_pending), do: false

  defp decision_input(term, %{"key" => key}) do
    decision =
      case key do
        "y" -> :yes
        "a" -> :always
        "n" -> :no
        "e" -> :edit
        "Escape" -> :escape
        _ -> nil
      end

    if decision, do: {:noreply, overlay_decision(term, decision)}, else: {:noreply, term}
  end

  defp decision_input(term, _event), do: {:noreply, term}

  # -- Session events ----------------------------------------------------------

  @impl true
  def handle_info({:agent, id, event}, %{assigns: %{session_id: id}} = term) do
    handle_info({:agent, event}, term)
  end

  def handle_info(
        {:agent, child_id, event},
        %{assigns: %{tabs: %Tabs{subagents: subs}}} = term
      )
      when is_map_key(subs, child_id) do
    delta? = stream_delta?(event)

    preserve? =
      delta? and Tabs.active_id(term.assigns.tabs) == child_id and scrolled?(term.assigns)

    old_height = if preserve?, do: child_stream_height(term, term.assigns.tabs)

    tabs = Tabs.fold(term.assigns.tabs, child_id, event)
    term = assign(term, tabs: tabs)

    term =
      if preserve? do
        adjust_active_scroll(term, child_stream_height(term, tabs) - old_height)
      else
        term
      end

    term = append_child_growth_if_active(term, child_id)

    if delta? do
      {:noreply, schedule_stream_render(term), invalidate: false}
    else
      {:noreply, term}
    end
  end

  def handle_info({:agent, _other_id, _event}, term), do: {:noreply, term}

  def handle_info({:agent, {:llm_deltas, delta}}, term) do
    old_height =
      if preserve_primary_tail_scroll?(term), do: primary_stream_height(term)

    term =
      term
      |> touch()
      |> update_in_assigns(&Map.put(&1, :stream, Map.get(&1, :stream, "") <> delta))
      |> adjust_primary_stream_scroll(old_height)
      |> schedule_stream_render()

    {:noreply, term, invalidate: false}
  end

  def handle_info({:agent, {:reasoning_deltas, delta}}, term) do
    old_height =
      if preserve_primary_tail_scroll?(term), do: primary_stream_height(term)

    term =
      term
      |> touch()
      |> update_in_assigns(&Map.put(&1, :reasoning, Map.get(&1, :reasoning, "") <> delta))
      |> adjust_primary_stream_scroll(old_height)
      |> schedule_stream_render()

    {:noreply, term, invalidate: false}
  end

  def handle_info(
        {:__stream_render__, ref},
        %{assigns: %{stream_render_timer: {ref, _timer}}} = term
      ) do
    {:noreply, assign(term, stream_render_timer: nil)}
  end

  def handle_info({:__stream_render__, _ref}, term), do: {:noreply, term}

  def handle_info(:__stream_render__, term),
    do: {:noreply, assign(term, stream_render_timer: nil)}

  def handle_info(:resize, term) do
    {:noreply, schedule_entry_cache_refresh(term), invalidate: false}
  end

  def handle_info(
        {:__refresh_entry_caches__, ref},
        %{assigns: %{entry_cache_refresh_timer: {ref, _timer}}} = term
      ) do
    term =
      term
      |> assign(entry_cache_refresh_timer: nil)
      |> refresh_entry_caches()

    {:noreply, term, invalidate: false}
  end

  def handle_info({:__refresh_entry_caches__, _ref}, term), do: {:noreply, term}

  def handle_info({:agent, {:tool_started, name}}, term) do
    {:noreply,
     term
     |> touch()
     |> assign(active_tool: name, tool_started_at: now_ms())
     |> ensure_spin_timer()}
  end

  def handle_info({:agent, {:tool_executed, name, content, _args}}, term) do
    handle_info({:agent, {:tool_executed, name, content}}, term)
  end

  def handle_info({:agent, {:tool_executed, name, content}}, term) do
    term = flush_stream(term)
    text = to_string(content)

    entry = %{
      role: :tool,
      id: "tool-#{System.unique_integer([:positive])}",
      label: Transcript.tool_label(name),
      text: tool_text(text, term.assigns.tool_output_expanded?),
      content: text
    }

    {:noreply,
     term
     |> touch()
     |> append_entry(entry)
     |> assign(active_tool: nil, tool_started_at: nil)}
  end

  def handle_info({:agent, {:llm_message, text}}, term) do
    {:noreply, term |> touch() |> flush_stream(text) |> assign(stream: "", reasoning: "")}
  end

  def handle_info({:agent, {:info, text}}, term) do
    {:noreply, term |> touch() |> append_entry(%{role: :info, text: to_string(text)})}
  end

  def handle_info({:agent, {:status_changed, :running}}, term) do
    {:noreply,
     term
     |> touch()
     |> assign(status: :running, pending: [], stop_confirm?: false)
     |> ensure_spin_timer()
     |> focus_composer()}
  end

  def handle_info({:agent, {:status_changed, :idle}}, term) do
    {:noreply,
     term
     |> touch()
     |> cancel_spin_timer()
     |> assign(
       status: :idle,
       pending: [],
       budget_prompt: nil,
       doom_prompt: nil,
       active_tool: nil,
       tool_started_at: nil,
       stop_confirm?: false
     )
     |> focus_composer()}
  end

  def handle_info({:agent, {:status_changed, :interrupted, pending}}, term) do
    {:noreply,
     term
     |> touch()
     |> cancel_spin_timer()
     |> clear_transient_overlays()
     |> assign(
       status: :interrupted,
       pending: pending,
       active_tool: nil,
       tool_started_at: nil
     )
     |> focus_for_dialogs()}
  end

  def handle_info({:agent, {:status_changed, :budget_reached, %{budget: budget}}}, term) do
    {:noreply,
     term
     |> touch()
     |> cancel_spin_timer()
     |> clear_transient_overlays()
     |> assign(
       status: :interrupted,
       budget_prompt: budget,
       pending: [],
       active_tool: nil,
       tool_started_at: nil
     )
     |> focus_for_dialogs()}
  end

  def handle_info({:agent, {:status_changed, :doom_reached, %{tool: tool}}}, term) do
    {:noreply,
     term
     |> touch()
     |> cancel_spin_timer()
     |> clear_transient_overlays()
     |> assign(
       status: :interrupted,
       doom_prompt: tool,
       pending: [],
       active_tool: nil,
       tool_started_at: nil
     )
     |> focus_for_dialogs()}
  end

  def handle_info({:agent, {:status_changed, :question_asked, %{questions: questions}}}, term) do
    {:noreply,
     term
     |> touch()
     |> cancel_spin_timer()
     |> clear_transient_overlays()
     |> assign(
       status: :interrupted,
       question_prompt: questions,
       question_state: initial_question_state(questions),
       pending: [],
       active_tool: nil,
       tool_started_at: nil
     )
     |> focus_for_dialogs()}
  end

  def handle_info({:agent, {:status_changed, :error, reason}}, term) do
    term = flush_stream(term)
    msg = "✖ turn failed: #{error_text(reason)}"

    {:noreply,
     term
     |> touch()
     |> cancel_spin_timer()
     |> append_entry(%{role: :info, text: msg})
     |> assign(
       status: :error,
       pending: [],
       budget_prompt: nil,
       doom_prompt: nil,
       question_prompt: nil,
       question_state: nil,
       active_tool: nil,
       tool_started_at: nil
     )
     |> focus_for_dialogs()}
  end

  def handle_info({:agent, {:status_changed, status}}, term) do
    term = assign(term, status: status)
    term = if spinning?(term.assigns), do: ensure_spin_timer(term), else: cancel_spin_timer(term)
    {:noreply, term}
  end

  def handle_info({:agent, {:status_changed, status, _detail}}, term) do
    term = assign(term, status: status)
    term = if spinning?(term.assigns), do: ensure_spin_timer(term), else: cancel_spin_timer(term)
    {:noreply, term}
  end

  def handle_info({:agent, {:turn_started, agent}}, term) do
    {:noreply,
     term
     |> touch()
     |> assign(active_agent: agent, status: :running)
     |> ensure_spin_timer()}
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

    {workspace, workspace_kind, workspace_project, workspace_topic, sandboxes} =
      case Session.state(term.assigns.session_id) do
        {:ok, state} ->
          {
            workspace_name(state),
            workspace_kind(state),
            workspace_project(state),
            workspace_topic(state),
            sandbox_summaries(state)
          }

        _ ->
          {
            Map.get(meta, :workspace) || term.assigns.workspace,
            term.assigns.workspace_kind,
            term.assigns.workspace_project,
            term.assigns.workspace_topic,
            term.assigns.sandboxes
          }
      end

    {:noreply,
     term
     |> touch()
     |> assign(
       workspace: workspace,
       workspace_root: root,
       workspace_kind: workspace_kind,
       workspace_project: workspace_project,
       workspace_topic: workspace_topic,
       sandbox_label: label,
       sandboxes: sandboxes
     )
     |> append_entry(%{role: :info, text: note})}
  end

  def handle_info({:agent, {:subagent_started, child_id, agent, model}}, term) do
    tabs = Tabs.start(term.assigns.tabs, child_id, agent, model)

    {:noreply,
     term
     |> touch()
     |> assign(tabs: tabs)
     |> append_entry(%{role: :info, text: "· subagent started: #{agent} / #{model}"})}
  end

  def handle_info({:agent, {:subagent_finished, child_id, outcome}}, term) do
    tabs = Tabs.finish(term.assigns.tabs, child_id, outcome)
    term = assign(term, tabs: tabs)
    term = append_child_growth_if_active(term, child_id)

    {:noreply,
     term
     |> touch()
     |> append_entry(%{role: :info, text: "· subagent finished: #{inspect(outcome)}"})}
  end

  def handle_info({:agent, {:usage_updated, usage}}, term) do
    {:noreply, assign(term, usage: Usage.from_map(usage))}
  end

  def handle_info({:agent, {:timing, timing}}, term) do
    {:noreply, assign(term, timing: Timing.restore(timing))}
  end

  def handle_info({:agent, {:trailer_bytes, bytes}}, term) do
    {:noreply, assign(term, trailer_bytes: bytes)}
  end

  def handle_info({:agent, {:context_window, window, soft, hard}}, term) do
    source =
      case Session.state(term.assigns.session_id) do
        {:ok, state} -> Map.get(state, :context_window_source)
        _ -> term.assigns.context_window_source
      end

    {:noreply,
     assign(term,
       compaction_window: window,
       compaction_soft: soft,
       compaction_hard: hard,
       context_window_source: source
     )}
  end

  def handle_info({:agent, {:provider_status, :down, reason}}, term) do
    # Provider health is orthogonal to pauses/busy turns: only an idle
    # (or already-error) view becomes :error, while an open approval/question
    # pause keeps its own status and dialog.
    status =
      case term.assigns.status do
        :idle -> :error
        _ -> term.assigns.status
      end

    msg = "✖ provider unavailable: #{reason} — turns will fail until it is reachable"

    {:noreply,
     term
     |> touch()
     |> assign(provider_down?: true, status: status)
     |> append_entry(%{role: :info, text: msg})}
  end

  def handle_info({:agent, {:provider_status, :up}}, term) do
    was_down? = Map.get(term.assigns, :provider_down?, false)

    term =
      if was_down? do
        status = if term.assigns.status == :error, do: :idle, else: term.assigns.status

        term
        |> assign(provider_down?: false, status: status)
        |> then(fn t ->
          if t.assigns.status == :idle,
            do: append_entry(t, %{role: :info, text: "✓ provider is reachable again"}),
            else: t
        end)
      else
        assign(term, provider_down?: false)
      end

    {:noreply, term}
  end

  def handle_info(
        {:__spin_tick__, ref},
        %{assigns: %{spin_timer: {ref, _timer}}} = term
      ) do
    term =
      assign(term,
        spin_timer: nil,
        spin_frame: rem(Map.get(term.assigns, :spin_frame, 0) + 1, length(@spinner_frames))
      )

    term = ensure_spin_timer(term)
    {:noreply, term}
  end

  def handle_info({:__spin_tick__, _ref}, term), do: {:noreply, term}

  # Manual tick for tests (test_mode does not arm wall-clock timers).
  def handle_info(:__spin_tick__, term) do
    {:noreply,
     assign(term,
       spin_frame: rem(Map.get(term.assigns, :spin_frame, 0) + 1, length(@spinner_frames))
     )}
  end

  def handle_info(
        {:__menu_timeout__, ref},
        %{assigns: %{menu_pending?: true, menu_timer: {ref, _timer}}} = term
      ) do
    term =
      term
      |> assign(
        menu_pending?: false,
        menu_timer: nil,
        note: nil,
        menu_popup: menu_popup(term.assigns.command_keys)
      )
      |> focus_overlay()

    {:noreply, term}
  end

  def handle_info({:__menu_timeout__, _ref}, term), do: {:noreply, term}

  def handle_info({:__run__, prompt}, term) do
    case send_prompt(term, prompt) do
      {:stop, term} -> {:stop, term}
      term -> {:noreply, term}
    end
  end

  def handle_info({:__ran__, {:ok, _status}}, term), do: {:noreply, term}

  def handle_info({:__ran__, {:error, reason}}, term) do
    {:noreply, fail_async(term, "could not start the turn", reason)}
  end

  def handle_info({:__decided__, {:ok, _status}}, term) do
    {:noreply, resync_dialogs(term)}
  end

  def handle_info({:__decided__, {:error, {:not_interrupted, status}}}, term) do
    {:noreply, resync_dialogs(assign(term, status: status))}
  end

  def handle_info({:__decided__, {:error, reason}}, term) do
    {:noreply, fail_async(term, "decision failed", reason)}
  end

  def handle_info({:__budget_decided__, {:ok, _status}}, term), do: {:noreply, term}

  def handle_info({:__budget_decided__, {:error, reason}}, term) do
    {:noreply, fail_async(term, "budget answer failed", reason)}
  end

  def handle_info({:__doom_decided__, {:ok, _status}}, term), do: {:noreply, term}

  def handle_info({:__doom_decided__, {:error, reason}}, term) do
    {:noreply, fail_async(term, "doom answer failed", reason)}
  end

  def handle_info({:__question_answered__, {:ok, _status}}, term), do: {:noreply, term}

  def handle_info({:__question_answered__, {:error, reason}}, term) do
    {:noreply, fail_async(term, "answer failed", reason)}
  end

  def handle_info({:__file_list__, ref, result}, %{assigns: %{file_popup: %{ref: ref}}} = term) do
    case result do
      {:ok, files} ->
        prepared = ListFiles.prepare(files)
        matches = ListFiles.filter_prepared(prepared, term.assigns.file_popup.query)

        {:noreply,
         assign(term,
           file_popup: %{
             term.assigns.file_popup
             | loading: false,
               prepared: prepared,
               matches: matches,
               index: 0
           }
         )}

      {:error, reason} ->
        original = term.assigns.file_popup.original

        {:noreply,
         term
         |> assign(file_popup: nil, composer: original)
         |> append_entry(%{role: :info, text: "· " <> ListFiles.error_message(reason)})
         |> focus_composer()}
    end
  end

  def handle_info({:__file_list__, _ref, _result}, term), do: {:noreply, term}

  # -- Async UI task supervision (OTP review finding 5) ----------------------

  def handle_info({ref, result}, %{assigns: %{ui_tasks: tasks}} = term)
      when is_map_key(tasks, ref) do
    {kind, _pid} = Map.fetch!(tasks, ref)
    Process.demonitor(ref, [:flush])
    term = untrack_ui_task(term, ref)
    {:noreply, ui_task_result(term, kind, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{assigns: %{ui_tasks: tasks}} = term)
      when is_map_key(tasks, ref) do
    {kind, _pid} = Map.fetch!(tasks, ref)
    term = untrack_ui_task(term, ref)
    {:noreply, ui_task_failed(term, kind, reason)}
  end

  def handle_info({:__undo_done__, result}, term) do
    note =
      case result do
        {:ok, 0} ->
          "· undone — no earlier checkpoint left"

        {:ok, n} ->
          "· undone — #{n} earlier checkpoint(s) left"

        {:error, :nothing_to_undo} ->
          "· nothing to undo"

        {:error, :busy} ->
          "· cannot undo while a turn runs"

        {:error, {:unknown_sandbox, repo}} ->
          "· unknown sandbox: #{repo}"

        {:error, {:undo_partial, %{restored: restored, failed: failed}}} ->
          restored_text = Enum.join(restored, ", ")

          failed_text =
            Enum.map_join(failed, "; ", fn {label, reason} ->
              "#{label}: #{error_text(reason)}"
            end)

          "· undo partial — restored: #{restored_text}; failed: #{failed_text}"

        {:error, reason} ->
          "· undo failed: #{error_text(reason)}"
      end

    {:noreply, term |> append_entry(%{role: :info, text: note}) |> focus_composer()}
  end

  def handle_info({:__export_done__, id, result}, term) do
    note =
      case result do
        {:ok, path} -> "· exported #{id} → #{path}"
        {:error, reason} -> "· export failed: #{inspect(reason)}"
      end

    {:noreply, term |> append_entry(%{role: :info, text: note})}
  end

  def handle_info({:__session_renamed__, id, result}, term) do
    case result do
      {:ok, renamed} ->
        palette = term.assigns.palette

        term =
          term
          |> append_entry(%{role: :info, text: "· renamed #{id} → #{renamed}"})
          |> then(fn t ->
            if palette, do: reload_session_palette(t, palette), else: t
          end)

        {:noreply, term}

      {:error, :running} ->
        {:noreply,
         term
         |> append_entry(%{role: :info, text: "· cannot rename a running session"})
         |> focus_composer()}

      {:error, reason} ->
        {:noreply,
         term
         |> append_entry(%{role: :info, text: "· rename failed: #{inspect(reason)}"})
         |> focus_composer()}
    end
  end

  def handle_info({:__session_deleted__, id, result}, term) do
    case result do
      :ok ->
        palette = term.assigns.palette

        term =
          term
          |> append_entry(%{role: :info, text: "· deleted session #{id}"})
          |> then(fn t ->
            if palette, do: reload_session_palette(t, palette), else: t
          end)

        {:noreply, term}

      {:error, reason} ->
        {:noreply,
         term
         |> append_entry(%{role: :info, text: "· delete failed: #{inspect(reason)}"})
         |> focus_composer()}
    end
  end

  def handle_info({:__new_session_started__, result}, term) do
    case result do
      {:ok, state} ->
        {:noreply, switch_to_session(term, state, "· new session #{state.id}")}

      {:error, :current_state_unavailable} ->
        if Map.get(term.assigns, :startup_picker?, false) do
          {:noreply, reopen_session_palette(term)}
        else
          {:noreply,
           term
           |> append_entry(%{
             role: :info,
             text: "· cannot start a new session: current state unavailable"
           })
           |> focus_composer()}
        end

      {:error, :state_failed} ->
        if Map.get(term.assigns, :startup_picker?, false) do
          {:noreply, reopen_session_palette(term)}
        else
          {:noreply,
           term
           |> append_entry(%{
             role: :info,
             text: "· new session started but state failed"
           })
           |> focus_composer()}
        end

      {:error, reason} ->
        if Map.get(term.assigns, :startup_picker?, false) do
          {:noreply, reopen_session_palette(term)}
        else
          {:noreply,
           term
           |> append_entry(%{role: :info, text: "· new session failed: #{error_text(reason)}"})
           |> focus_composer()}
        end
    end
  end

  def handle_info({:__sessions_deleted__, count, failed}, term) do
    palette = term.assigns.palette

    note =
      if failed > 0,
        do: "· deleted #{count} session(s), #{failed} failed",
        else: "· deleted #{count} session(s)"

    term =
      term
      |> append_entry(%{role: :info, text: note})
      |> then(fn t -> if palette, do: reload_session_palette(t, palette), else: t end)

    {:noreply, term}
  end

  def handle_info({:__sessions_pruned__, count, failed}, term) do
    palette = term.assigns.palette

    note =
      if failed > 0,
        do: "· pruned #{count} session(s), #{failed} failed",
        else: "· pruned #{count} session(s)"

    term =
      term
      |> append_entry(%{role: :info, text: note})
      |> then(fn t -> if palette, do: reload_session_palette(t, palette), else: t end)

    {:noreply, term}
  end

  def handle_info({:__session_switched__, id, result}, term) do
    case result do
      {:ok, state} ->
        {:noreply, switch_to_session(term, state, "· switched to session #{state.id}")}

      {:error, reason} ->
        if Map.get(term.assigns, :startup_picker?, false) do
          {:noreply, reopen_session_palette(term)}
        else
          {:noreply,
           term
           |> append_entry(%{
             role: :info,
             text: "· could not load session #{id}: #{error_text(reason)}"
           })
           |> focus_composer()}
        end
    end
  end

  def handle_info({:__handoff_delivered__, id, entry, result}, term) do
    case result do
      {:ok, state} ->
        {:noreply,
         switch_to_session(
           term,
           state,
           "· delivered handoff #{id} to #{entry.name || entry.root}"
         )}

      other ->
        {:noreply, show_transfer_error(term, :handoff, entry, other)}
    end
  end

  def handle_info({:__transfer_done__, operation, entry, on_dirty, result}, term) do
    case result do
      {:ok, state} when operation == :move ->
        {:noreply, switch_to_session(term, state, nil)}

      {:ok, state} ->
        {:noreply,
         switch_to_session(
           term,
           state,
           "· forked session #{state.id} at #{entry.name || entry.root}"
         )}

      {:error, {:conflict, :dirty, report}} when on_dirty != :allow ->
        {:noreply, prompt_dirty_transition(term, operation, entry, report)}

      other ->
        {:noreply, show_transfer_error(term, operation, entry, other)}
    end
  end

  def handle_info(_msg, term), do: {:noreply, term}

  defp stream_delta?({:llm_deltas, _delta}), do: true
  defp stream_delta?({:reasoning_deltas, _delta}), do: true
  defp stream_delta?(_event), do: false

  # -- Actions -----------------------------------------------------------------

  defp send_prompt(term, raw) do
    term = clear_note(term)
    text = String.trim(to_string(raw))

    cond do
      text == "" ->
        term

      match?({:command, _, _}, Commands.parse(text)) ->
        {:command, command, args} = Commands.parse(text)
        run_command(%{term | assigns: Map.put(term.assigns, :composer, "")}, command, args)

      true ->
        session_id = term.assigns.session_id

        term =
          term
          |> append_entry(%{role: :user, text: text, agent: term.assigns.agent})
          |> touch()
          |> cancel_stream_render()
          |> assign(
            composer: "",
            status: :running,
            stream: "",
            reasoning: "",
            tabs: Tabs.at_tail(term.assigns.tabs),
            active_tool: nil,
            tool_started_at: nil,
            last_activity_at: now_ms(),
            spin_frame: 0,
            history: [text | Map.get(term.assigns, :history, [])],
            history_index: nil,
            history_draft: nil,
            stop_confirm?: false,
            quit_confirm?: false
          )
          |> ensure_spin_timer()
          |> focus_composer()

        if term.assigns.test_mode? do
          term
        else
          parent = self()

          run_ui_task(term, :run, fn ->
            result = Session.run(session_id, text)
            send(parent, {:__ran__, result})
          end)
        end
    end
  end

  # -- Slash commands ----------------------------------------------------------

  defp run_command(term, %{action: :quit}, _args), do: {:stop, term}

  defp run_command(term, %{action: :help}, _args) do
    term
    |> assign(
      overlay_lines: Commands.help_lines(term.assigns.command_keys),
      overlay_title_override: "help"
    )
    |> focus_overlay()
  end

  defp run_command(term, %{action: :switch_agent}, []), do: open_agent_palette(term)
  defp run_command(term, %{action: :switch_agent}, [name | _]), do: set_agent(term, name)

  defp run_command(term, %{action: :switch_model}, []), do: open_model_palette(term)
  defp run_command(term, %{action: :switch_model}, [model | _]), do: set_model(term, model)

  defp run_command(term, %{action: :switch_session}, _args), do: open_session_palette(term)
  defp run_command(term, %{action: :move_session}, _args), do: open_transfer_palette(term, :move)
  defp run_command(term, %{action: :fork_session}, _args), do: open_transfer_palette(term, :fork)
  defp run_command(term, %{action: :handoff}, _args), do: open_handoff_palette(term)
  defp run_command(term, %{action: :show_projects}, _args), do: open_project_palette(term)

  defp run_command(term, %{action: :show_workspaces}, _args),
    do: open_workspace_palette(term, :all)

  defp run_command(term, %{action: :show_workspace}, _args) do
    lines = workspace_overlay_lines(term)

    term
    |> assign(overlay_lines: lines, overlay_title_override: "workspace")
    |> focus_overlay()
  end

  # `/sandbox` shows what the network is doing per repository and why; the
  # one verb it takes is `revoke`, because the view that grants a permission
  # should be able to take it back.
  defp run_command(term, %{action: :show_sandbox}, args) do
    sandboxes = session_sandboxes(term)

    case args do
      ["revoke" | rest] ->
        note = "· " <> SandboxStatus.revoke(sandboxes, List.first(rest))
        term |> append_entry(%{role: :info, text: note}) |> focus_composer()

      _ ->
        lines =
          SandboxStatus.lines(
            workspace: term.assigns.workspace,
            sandboxes: sandboxes
          )

        term
        |> assign(overlay_lines: lines, overlay_scroll: 0, overlay_title_override: "sandbox")
        |> focus_overlay()
    end
  end

  defp run_command(term, %{action: :show_about}, _args) do
    lines =
      About.lines(
        workspace: term.assigns.workspace,
        workspace_root: term.assigns.workspace_root
      )

    term
    |> assign(overlay_lines: lines, overlay_scroll: 0, overlay_title_override: "about")
    |> focus_overlay()
  end

  defp run_command(term, %{action: :create_workspace}, _args), do: open_workspace_create(term)
  defp run_command(term, %{action: :show_review}, _args), do: open_review(term)

  defp run_command(term, %{action: :new_session}, _args), do: start_new_session(term)

  defp run_command(term, %{action: :export}, args) do
    format = List.first(args) || "md"
    export_session(term, format)
  end

  defp run_command(term, %{action: :undo}, args) do
    session_id = term.assigns.session_id
    parent = self()

    opts =
      case List.first(args) do
        repo when is_binary(repo) and repo != "" -> [repo: repo]
        _ -> []
      end

    term
    |> run_ui_task(:undo, fn ->
      result = Session.undo(session_id, opts)
      send(parent, {:__undo_done__, result})
    end)
    |> append_entry(%{role: :info, text: "· undoing…"})
    |> focus_composer()
  end

  defp run_command(term, %{action: :compact}, _args) do
    note =
      case Session.compact(term.assigns.session_id) do
        :started -> "· compacting context…"
        :nothing -> "· nothing to compact"
        :turn_running -> "· cannot compact while a turn runs"
        :already_compacting -> "· already compacting"
        {:error, reason} -> "· compact failed: #{inspect(reason)}"
      end

    term |> append_entry(%{role: :info, text: note}) |> focus_composer()
  end

  defp run_command(term, %{action: :show_stats}, _args) do
    # Read the SAME mirrors the sidebar uses, never Session.state/1: during a
    # turn the worker owns the live copy, so the session process still holds
    # the values the turn started from.
    bytes = Map.get(term.assigns, :trailer_bytes, 0)

    stats =
      Stats.new(
        session_id: term.assigns.session_id,
        timing: Map.get(term.assigns, :timing) || Timing.new(),
        usage: Map.get(term.assigns, :usage) || Usage.new(),
        trailer: if(bytes > 0, do: {bytes, Prompt.trailer_max()})
      )

    lines = Stats.lines(stats)
    text = Enum.join(lines, "\n") <> "\n"

    term
    |> assign(
      overlay_lines: lines,
      overlay_title_override: "stats",
      overlay_copy: text
    )
    |> focus_overlay()
  end

  defp run_command(term, %{action: :subagents}, _args) do
    tabs = term.assigns.tabs

    if Tabs.empty?(tabs) do
      term
      |> append_entry(%{role: :info, text: "· no subagents in this session"})
      |> focus_composer()
    else
      items =
        tabs
        |> Tabs.popup_items()
        |> Enum.map(fn item -> %{value: item.id, label: item.label} end)

      open_palette(term, :subagents, "Subagents", items)
    end
  end

  defp run_command(term, %{action: :refresh_catalog}, _args) do
    _ = Catalog.refresh()

    term
    |> append_entry(%{role: :info, text: "· refreshing the model catalog…"})
    |> focus_composer()
  end

  defp run_command(term, %{action: :show_keymaps}, _args) do
    term
    |> assign(
      overlay_lines: Keymap.help_lines(term.assigns.keymap),
      overlay_title_override: "keymaps"
    )
    |> focus_overlay()
  end

  defp run_command(term, %{action: :toggle_tool_output}, _args), do: toggle_tool_output(term)

  defp run_command(term, %{action: :toggle_sidebar}, _args) do
    term
    |> assign(sidebar_visible?: not Map.get(term.assigns, :sidebar_visible?, true))
    |> refresh_entry_caches()
    |> focus_composer()
  end

  defp run_command(term, %{action: :toggle_debug}, _args) do
    term
    |> assign(debug_visible?: not Map.get(term.assigns, :debug_visible?, false))
    |> focus_composer()
  end

  defp run_command(term, %{action: action}, _args) do
    note = "· /#{action} is not migrated to the Breeze view yet"
    term |> append_entry(%{role: :info, text: note}) |> focus_composer()
  end

  defp stats_overlay?(assigns) do
    title = Map.get(assigns, :overlay_title_override)
    is_binary(title) and String.starts_with?(title, "stats")
  end

  defp copy_stats(term) do
    text = term.assigns.overlay_copy
    session_id = term.assigns.session_id

    note =
      case Stats.write_file(session_id, text) do
        {:ok, path} -> "stats copied (#{path})"
        :error -> "stats copied (clipboard only — no file)"
      end

    Stats.copy(text, Map.get(term.assigns, :test_mode?, false))

    term
    |> assign(overlay_title_override: "stats  (copied)", note: note)
    |> focus_overlay()
  end

  defp open_agent_palette(term) do
    agents = primary_agents(term)
    current = term.assigns.agent

    items =
      Enum.map(agents, fn agent ->
        label = if agent.name == current, do: "#{agent.name} (current)", else: agent.name
        %{value: agent.name, label: label, detail: agent.description || ""}
      end)

    open_palette(term, :agents, "Agent", items)
  end

  defp open_model_palette(term) do
    state = current_state(term)
    provider_config = Map.get(state || %{}, :provider_config, %{})
    current = term.assigns.model

    current_provider =
      case current do
        value when is_binary(value) -> value |> String.split(":", parts: 2) |> hd()
        _ -> nil
      end

    providers = Discovery.configured_providers(provider_config)

    ordered =
      case current_provider do
        p when is_binary(p) and p != "" ->
          if p in providers, do: [p | Enum.reject(providers, &(&1 == p))], else: providers

        _ ->
          providers
      end

    cond do
      ordered == [] ->
        items =
          if is_binary(current) do
            [%{value: current, label: "#{current} (current)"}]
          else
            []
          end

        palette = %{
          kind: :models,
          title: "Model",
          items: items,
          all_items: items,
          index: 0,
          op: nil,
          filter: "",
          header_lines: ["no configured providers — use /model provider:model"]
        }

        term |> assign(palette: palette) |> focus_overlay()

      length(ordered) == 1 ->
        open_model_palette_for_provider(term, hd(ordered))

      true ->
        items =
          Enum.map(ordered, fn provider ->
            label = if provider == current_provider, do: "#{provider} (current)", else: provider

            detail =
              if provider == current_provider and is_binary(current) do
                "current model: #{current}"
              else
                provider_detail(provider_config, provider)
              end

            %{value: provider, label: label, detail: detail}
          end)

        index = Enum.find_index(ordered, &(&1 == current_provider)) || 0

        palette = %{
          kind: :model_providers,
          title: "Model · provider",
          items: items,
          all_items: items,
          index: index,
          op: nil,
          filter: "",
          header_lines: ["configured providers"]
        }

        term |> assign(palette: palette) |> focus_overlay()
    end
  end

  defp provider_detail(provider_config, provider) do
    entry =
      cond do
        Map.has_key?(provider_config, "providers") ->
          get_in(provider_config, ["providers", provider]) || %{}

        true ->
          Map.get(provider_config, provider) || %{}
      end

    case Map.get(entry, "base_url") do
      url when is_binary(url) and url != "" -> "configured · #{url}"
      _ -> "configured"
    end
  end

  defp open_model_palette_for_provider(term, provider) do
    state = current_state(term)
    provider_config = Map.get(state || %{}, :provider_config, %{})
    current = term.assigns.model
    runner = Map.get(term.assigns, :model_discovery_runner) || (&Discovery.models/2)

    {entries, note} =
      case runner.(provider, provider_config) do
        {:ok, %{entries: entries, note: note}} when is_list(entries) -> {entries, note}
        {:error, reason} -> {[], "discovery failed: #{inspect(reason)}"}
        other -> {[], "unexpected discovery result: #{inspect(other)}"}
      end

    ids =
      entries
      |> Enum.map(&"#{provider}:#{&1.id}")
      |> Enum.uniq()
      |> Enum.sort()

    ids =
      if is_binary(current) and String.starts_with?(current, provider <> ":") do
        [current | Enum.reject(ids, &(&1 == current))]
      else
        ids
      end
      |> Enum.take(80)

    items =
      Enum.map(ids, fn id ->
        label = if id == current, do: "#{id} (current)", else: id
        %{value: id, label: label}
      end)

    header =
      cond do
        is_binary(note) and note != "" -> ["discovery: #{note}"]
        items == [] -> ["no models found for #{provider}"]
        true -> ["#{length(entries)} model(s) for #{provider}"]
      end

    palette = %{
      kind: :models,
      title: "Model · #{provider}",
      items: items,
      all_items: items,
      index: 0,
      op: nil,
      filter: "",
      header_lines: header
    }

    term |> assign(palette: palette) |> focus_overlay()
  end

  defp open_session_palette(term) do
    workspace = term.assigns.workspace_root || File.cwd!()

    palette =
      new_session_palette(workspace, term.assigns.mode == :inline,
        workspace_name: term.assigns.workspace
      )

    term
    |> assign(palette: palette)
    |> reload_session_palette(palette)
    |> focus_overlay()
  end

  defp open_workspace_sessions(term, entry, resolved_context \\ nil)

  defp open_workspace_sessions(
         term,
         %Workspace.Inventory.Entry{root: root} = entry,
         resolved_context
       )
       when is_binary(root) and root != "" do
    palette =
      new_session_palette(root, term.assigns.mode == :inline,
        workspace_name: entry.name,
        workspace_project: entry.project,
        workspace_topic: entry.topic,
        target_workspace: entry,
        target_context: resolved_context
      )

    term
    |> assign(palette: palette)
    |> reload_session_palette(palette)
    |> focus_overlay()
  end

  defp open_workspace_sessions(term, %Workspace.Inventory.Entry{} = entry, _resolved_context),
    do: missing_workspace_root(term, entry)

  defp new_session_palette(root, compact?, opts \\ []) do
    %{
      kind: :sessions,
      title: "Sessions",
      items: [],
      index: 0,
      op: nil,
      filter: "",
      search: nil,
      all?: false,
      workspace: root,
      workspace_name: Keyword.get(opts, :workspace_name),
      workspace_project: Keyword.get(opts, :workspace_project),
      workspace_topic: Keyword.get(opts, :workspace_topic),
      target_workspace: Keyword.get(opts, :target_workspace),
      target_context: Keyword.get(opts, :target_context),
      compact?: compact?,
      filtered_count: 0,
      filtered_size: 0,
      header_lines: []
    }
  end

  defp open_project_palette(term), do: open_nav_loading(term, :projects, "Projects", :all)

  defp open_workspace_palette(term, :all) do
    open_nav_loading(term, :workspaces, "Workspaces (Gitspace)", :all)
  end

  defp open_workspace_palette(term, project) do
    entries = Map.get(term.assigns, :inventory_entries) || []
    warning = Map.get(term.assigns, :inventory_warning)
    title = "Workspaces (Gitspace) · #{project || "(no project)"}"
    palette = new_nav_palette(:workspaces, title, project)
    palette = populate_nav_palette(palette, entries, warning)
    term |> assign(palette: palette) |> focus_overlay()
  end

  defp open_nav_loading(term, kind, title, project, extra \\ %{}) do
    palette =
      new_nav_palette(kind, title, project)
      |> Map.merge(extra)
      |> Map.put(:loading?, true)
      |> Map.put(:header_lines, ["loading workspace inventory…"])

    current =
      Workspace.new(
        name: term.assigns.workspace,
        root: term.assigns.workspace_root
      )

    runner =
      Map.get(term.assigns, :inventory_runner) ||
        (&Control.list_workspace_inventory_snapshot/1)

    runner_opts =
      if kind in [:projects, :workspaces] do
        [current: current, include_sessions: false, include_current: false]
      else
        [current: current]
      end

    term
    |> assign(palette: palette)
    |> run_ui_task(:inventory, fn -> runner.(runner_opts) end)
    |> focus_overlay()
  end

  # -- Workspace creation dialog ----------------------------------------------

  defp open_workspace_create(term, opts \\ []) do
    token = make_ref()
    request = make_ref()

    palette = %{
      kind: :workspace_create,
      title: "New workspace",
      items: [],
      all_items: [],
      index: 0,
      op: nil,
      filter: "",
      loading?: true,
      stage: :projects,
      projects: [],
      project: nil,
      preset_project: Keyword.get(opts, :preset_project),
      token: token,
      awaiting: request,
      fields: %{topic: "", branch: ""},
      field: :topic,
      from_topic: nil,
      workspaces: [],
      source_index: 0,
      sources_error: nil,
      member_index: 0,
      selected_members: MapSet.new(),
      spec: nil,
      command_line: nil,
      preview: nil,
      create_error: nil,
      error: nil,
      header_lines: []
    }

    term
    |> assign(palette: palette)
    |> run_workspace_projects(token, request)
    |> focus_overlay()
  end

  defp run_workspace_projects(term, token, request) do
    runner = Map.get(term.assigns, :workspace_creation_runner)
    opts = workspace_creation_opts(term, runner)

    run_ui_task(term, {:workspace_projects, token, request}, fn ->
      Control.list_gitspace_projects(opts)
    end)
  end

  defp workspace_creation_opts(term, runner) do
    cwd = term.assigns.workspace_root || File.cwd!()

    opts = [cwd: cwd, env: %{}]
    if is_function(runner, 3), do: Keyword.put(opts, :runner, runner), else: opts
  end

  defp workspace_wizard(term, token, request) do
    case term.assigns.palette do
      %{kind: :workspace_create, token: ^token, awaiting: ^request} = palette -> palette
      _ -> nil
    end
  end

  defp project_items(projects) do
    Enum.map(projects, fn %Workspace.Creation.Project{} = project ->
      parts =
        [
          project.path,
          if(project.repos != [], do: Enum.join(project.repos, ", ")),
          if(project.missing_repos != [],
            do: "missing: " <> Enum.join(project.missing_repos, ", ")
          ),
          "#{project.workspaces} workspace(s)"
        ]
        |> Enum.reject(&(&1 in [nil, ""]))

      %{
        value: project,
        label: project.name || project.path || "(unnamed project)",
        detail: Enum.join(parts, " · ")
      }
    end)
  end

  defp apply_workspace_projects_result(term, token, request, result) do
    case workspace_wizard(term, token, request) do
      nil ->
        term

      palette ->
        case result do
          {:ok, projects} when is_list(projects) ->
            items = project_items(projects)
            preset = Map.get(palette, :preset_project)

            selected =
              if is_binary(preset) and preset != "",
                do: Enum.find(projects, &(&1.name == preset)),
                else: nil

            cond do
              selected != nil ->
                palette =
                  %{
                    palette
                    | projects: projects,
                      all_items: items,
                      items: items,
                      loading?: false,
                      awaiting: nil
                  }
                  |> enter_workspace_details(selected)

                assign(term, palette: palette)

              projects == [] ->
                error = %Workspace.Creation.Error{
                  code: "not_found",
                  message: "no Gitspace projects found",
                  hint: "create one with `gitspace project new <name> --repo <repo>`"
                }

                palette = %{
                  palette
                  | projects: [],
                    all_items: [],
                    items: [],
                    loading?: false,
                    awaiting: nil,
                    error: error
                }

                assign(term, palette: palette)

              is_binary(preset) and preset != "" ->
                error = %Workspace.Creation.Error{
                  code: "not_found",
                  message: "project #{preset} not found in Gitspace",
                  hint: "select a project from the list or create it in Gitspace first"
                }

                palette = %{
                  palette
                  | projects: projects,
                    all_items: items,
                    items: items,
                    loading?: false,
                    awaiting: nil,
                    index: 0,
                    error: error
                }

                assign(term, palette: palette)

              true ->
                palette = %{
                  palette
                  | projects: projects,
                    all_items: items,
                    items: items,
                    loading?: false,
                    awaiting: nil,
                    index: 0,
                    error: nil
                }

                assign(term, palette: palette)
            end

          {:error, error} ->
            palette = %{
              palette
              | projects: [],
                all_items: [],
                items: [],
                loading?: false,
                awaiting: nil,
                error: error
            }

            assign(term, palette: palette)

          other ->
            error = %Workspace.Creation.Error{
              code: "error",
              message: "gitspace returned an invalid project list: #{error_text(other)}"
            }

            assign(term, palette: %{palette | loading?: false, awaiting: nil, error: error})
        end
    end
  end

  defp enter_workspace_details(palette, %Workspace.Creation.Project{} = project) do
    %{
      palette
      | stage: :details,
        project: project,
        fields: %{topic: "", branch: ""},
        field: :topic,
        from_topic: nil,
        workspaces: [],
        source_index: 0,
        sources_error: nil,
        member_index: 0,
        selected_members: MapSet.new(project.repos),
        loading?: false,
        awaiting: nil,
        op: nil,
        filter: "",
        spec: nil,
        command_line: nil,
        preview: nil,
        create_error: nil,
        error: nil
    }
  end

  defp back_to_workspace_projects(palette) do
    items = Map.get(palette, :all_items, [])

    %{
      palette
      | stage: :projects,
        op: nil,
        filter: "",
        items: items,
        index: 0,
        loading?: false,
        awaiting: nil,
        spec: nil,
        command_line: nil,
        preview: nil,
        create_error: nil,
        error: nil
    }
  end

  defp apply_workspace_sources_result(term, token, request, result) do
    case workspace_wizard(term, token, request) do
      %{stage: :sources} = palette ->
        case result do
          {:ok, workspaces} when is_list(workspaces) ->
            palette = %{
              palette
              | loading?: false,
                awaiting: nil,
                workspaces: workspaces,
                source_index: 0,
                sources_error: nil
            }

            assign(term, palette: palette)

          {:error, error} ->
            palette = %{palette | loading?: false, awaiting: nil, sources_error: error}
            assign(term, palette: palette)

          other ->
            error = %Workspace.Creation.Error{
              code: "error",
              message: "gitspace returned an invalid workspace list: #{error_text(other)}"
            }

            assign(term,
              palette: %{palette | loading?: false, awaiting: nil, sources_error: error}
            )
        end

      _ ->
        term
    end
  end

  defp workspace_sources_failed(term, token, request, reason) do
    case workspace_wizard(term, token, request) do
      %{stage: :sources} = palette ->
        error = %Workspace.Creation.Error{
          code: "error",
          message: "loading Gitspace topics failed: #{error_text(reason)}"
        }

        assign(term, palette: %{palette | loading?: false, awaiting: nil, sources_error: error})

      _ ->
        term
    end
  end

  defp apply_workspace_preview_result(term, token, request, result) do
    case workspace_wizard(term, token, request) do
      %{stage: :preview} = palette ->
        palette = %{palette | loading?: false, awaiting: nil, preview: result}
        assign(term, palette: palette)

      _ ->
        term
    end
  end

  defp apply_workspace_create_result(term, token, request, result) do
    case workspace_wizard(term, token, request) do
      %{stage: :creating} = palette ->
        case result do
          {:ok, %Workspace.Creation.Result{} = created} ->
            entry = %Workspace.Inventory.Entry{
              name: created.workspace,
              project: created.project,
              topic: created.topic,
              root: created.path,
              labels: created.labels,
              member_count: length(created.members),
              source: :gitspace
            }

            note =
              "· created workspace #{created.workspace} at #{created.path || "(unknown path)"}"

            resolved_context =
              case Control.resolve_workspace_creation_context(created) do
                {:ok, resolved} -> resolved
                {:error, _reason} -> nil
              end

            term =
              term
              |> append_entry(%{role: :info, text: note})
              |> assign(palette: nil)

            if is_binary(entry.root) and entry.root != "" do
              open_workspace_sessions(term, entry, resolved_context)
            else
              focus_composer(term)
            end

          {:error, error} ->
            palette = %{
              palette
              | stage: :preview,
                loading?: false,
                awaiting: nil,
                create_error: error
            }

            assign(term, palette: palette)

          other ->
            error = %Workspace.Creation.Error{
              code: "error",
              message: "workspace creation failed: #{error_text(other)}"
            }

            palette = %{
              palette
              | stage: :preview,
                loading?: false,
                awaiting: nil,
                create_error: error
            }

            assign(term, palette: palette)
        end

      _ ->
        term
    end
  end

  defp workspace_projects_failed(term, token, request, reason) do
    case workspace_wizard(term, token, request) do
      nil ->
        term

      palette ->
        error = %Workspace.Creation.Error{
          code: "error",
          message: "loading Gitspace projects failed: #{error_text(reason)}"
        }

        assign(term, palette: %{palette | loading?: false, awaiting: nil, error: error})
    end
  end

  defp workspace_preview_failed(term, token, request, reason) do
    case workspace_wizard(term, token, request) do
      %{stage: :preview} = palette ->
        error = %Workspace.Creation.Error{
          code: "error",
          message: "workspace preview failed: #{error_text(reason)}"
        }

        palette = %{palette | loading?: false, awaiting: nil, preview: {:error, error}}
        assign(term, palette: palette)

      _ ->
        term
    end
  end

  defp workspace_create_failed(term, token, request, reason) do
    case workspace_wizard(term, token, request) do
      %{stage: :creating} = palette ->
        error = %Workspace.Creation.Error{
          code: "error",
          message: "workspace creation failed: #{error_text(reason)}"
        }

        palette = %{
          palette
          | stage: :preview,
            loading?: false,
            awaiting: nil,
            create_error: error
        }

        assign(term, palette: palette)

      _ ->
        term
    end
  end

  defp workspace_create_input(term, %{"key" => key} = event) do
    palette = term.assigns.palette

    case palette.stage do
      :projects -> workspace_projects_input(term, palette, key, event)
      :details -> workspace_details_input(term, palette, key, event)
      :sources -> workspace_sources_input(term, palette, key)
      :members -> workspace_members_input(term, palette, key)
      :preview -> workspace_preview_input(term, palette, key)
      :creating -> term
    end
  end

  defp workspace_create_input(term, _event), do: term

  defp workspace_projects_input(term, palette, key, event) do
    cond do
      Map.get(palette, :loading?, false) ->
        if key == "Escape", do: close_overlay(term), else: term

      palette.op != nil ->
        case palette.op do
          {:filter, buf} ->
            cond do
              key == "Escape" ->
                items = filter_nav_items(palette.all_items, "")
                assign(term, palette: %{palette | op: nil, filter: "", items: items, index: 0})

              key == "Enter" ->
                assign(term, palette: %{palette | op: nil})

              backspace_key?(key) ->
                apply_workspace_project_filter(term, palette, String.slice(buf, 0..-2//1))

              true ->
                case printable_input(event) do
                  nil -> term
                  text -> apply_workspace_project_filter(term, palette, buf <> text)
                end
            end

          _ ->
            assign(term, palette: %{palette | op: nil})
        end

      key == "Escape" ->
        close_overlay(term)

      key in ["ArrowUp", "ArrowDown"] ->
        last = max(length(palette.items) - 1, 0)
        idx = palette.index + if(key == "ArrowUp", do: -1, else: 1)
        assign(term, palette: %{palette | index: idx |> max(0) |> min(last)})

      key == "/" ->
        assign(term,
          palette: %{palette | op: {:filter, ""}, filter: "", items: palette.all_items, index: 0}
        )

      key == "Enter" ->
        case Enum.at(palette.items, Map.get(palette, :index, 0)) do
          %{value: %Workspace.Creation.Project{} = project} ->
            assign(term, palette: enter_workspace_details(palette, project))

          _ ->
            term
        end

      key in ["r", "R"] and palette.error != nil ->
        request = make_ref()
        palette = %{palette | loading?: true, awaiting: request, error: nil}
        term |> assign(palette: palette) |> run_workspace_projects(palette.token, request)

      true ->
        term
    end
  end

  defp apply_workspace_project_filter(term, palette, buf) do
    items = filter_nav_items(palette.all_items, buf)
    palette = %{palette | op: {:filter, buf}, filter: buf, items: items, index: 0}
    assign(term, palette: palette)
  end

  defp workspace_details_input(term, palette, key, event) do
    field = palette.field
    value = Map.get(palette.fields, field, "")

    cond do
      key == "Escape" ->
        palette =
          case field do
            :topic -> back_to_workspace_projects(palette)
            :branch -> %{palette | field: :topic, error: nil}
          end

        assign(term, palette: palette)

      key in ["Enter", "Tab"] ->
        advance_workspace_details(term, palette)

      backspace_key?(key) ->
        next = value |> String.graphemes() |> Enum.drop(-1) |> Enum.join()
        put_workspace_field(term, palette, field, next)

      true ->
        case printable_input(event) do
          nil -> term
          text -> put_workspace_field(term, palette, field, value <> text)
        end
    end
  end

  defp put_workspace_field(term, palette, field, value) do
    palette = %{palette | fields: Map.put(palette.fields, field, value), error: nil}
    assign(term, palette: palette)
  end

  defp advance_workspace_details(term, palette) do
    case palette.field do
      :topic ->
        if String.trim(Map.get(palette.fields, :topic, "")) == "" do
          error = %Workspace.Creation.Error{code: "usage", message: "topic is required"}
          assign(term, palette: %{palette | error: error})
        else
          assign(term, palette: %{palette | field: :branch, error: nil})
        end

      :branch ->
        if palette.project.repos == [] do
          error = %Workspace.Creation.Error{
            code: "usage",
            message: "project #{palette.project.name} has no repositories to add"
          }

          assign(term, palette: %{palette | error: error})
        else
          start_workspace_sources(term, palette)
        end
    end
  end

  defp start_workspace_sources(term, palette) do
    request = make_ref()
    runner = Map.get(term.assigns, :workspace_creation_runner)
    opts = workspace_creation_opts(term, runner)

    palette = %{
      palette
      | stage: :sources,
        loading?: true,
        awaiting: request,
        sources_error: nil,
        source_index: 0
    }

    term = assign(term, palette: palette)

    run_ui_task(term, {:workspace_sources, palette.token, request}, fn ->
      Control.list_gitspace_workspaces(opts)
    end)
  end

  defp workspace_sources_input(term, palette, key) do
    items = workspace_source_items(palette)

    cond do
      Map.get(palette, :loading?, false) ->
        if key == "Escape", do: workspace_sources_back(term, palette), else: term

      key == "Escape" ->
        workspace_sources_back(term, palette)

      key in ["r", "R"] and palette.sources_error != nil ->
        start_workspace_sources(term, %{palette | sources_error: nil})

      palette.sources_error == nil and key in ["ArrowUp", "ArrowDown"] ->
        delta = if key == "ArrowUp", do: -1, else: 1
        idx = palette.source_index + delta
        idx = idx |> max(0) |> min(max(length(items) - 1, 0))
        assign(term, palette: %{palette | source_index: idx})

      palette.sources_error == nil and key == "Enter" ->
        case Enum.at(items, palette.source_index) do
          %{value: from} ->
            palette = %{
              palette
              | from_topic: from,
                stage: :members,
                member_index: 0,
                error: nil
            }

            assign(term, palette: palette)

          _ ->
            term
        end

      true ->
        term
    end
  end

  defp workspace_sources_back(term, palette) do
    assign(term,
      palette: %{
        palette
        | stage: :details,
          field: :branch,
          loading?: false,
          awaiting: nil,
          sources_error: nil
      }
    )
  end

  defp workspace_source_items(palette) do
    default_ref = (palette.project && palette.project.default_ref) || "repo default"

    default = %{
      value: nil,
      label: "(project default)",
      detail: "all members start at #{default_ref}"
    }

    workspaces =
      palette.workspaces
      |> Enum.filter(fn workspace ->
        workspace.project in [nil, palette.project.name]
      end)
      |> Enum.map(fn workspace ->
        detail =
          case workspace.members do
            [] ->
              "no member details"

            members ->
              Enum.map_join(members, ", ", fn member ->
                label = member.name || member.repo || "?"
                branch = member.branch || if(member.detached, do: "detached", else: "-")
                "#{label}@#{branch}"
              end)
          end

        %{value: workspace.topic || workspace.name, label: workspace.name, detail: detail}
      end)

    [default | workspaces]
  end

  defp workspace_members_input(term, palette, key) do
    repos = palette.project.repos
    count = length(repos)

    cond do
      key == "Escape" ->
        assign(term, palette: %{palette | stage: :sources, error: nil})

      key in ["ArrowUp", "ArrowDown"] ->
        idx =
          palette.member_index + if(key == "ArrowUp", do: -1, else: 1)

        assign(term, palette: %{palette | member_index: idx |> max(0) |> min(max(count - 1, 0))})

      key in [" ", "Space"] ->
        case Enum.at(repos, palette.member_index) do
          nil ->
            term

          repo ->
            selected =
              if MapSet.member?(palette.selected_members, repo),
                do: MapSet.delete(palette.selected_members, repo),
                else: MapSet.put(palette.selected_members, repo)

            assign(term, palette: %{palette | selected_members: selected, error: nil})
        end

      key in ["a", "A"] ->
        all? = count > 0 and MapSet.size(palette.selected_members) == count
        selected = if all?, do: MapSet.new(), else: MapSet.new(repos)
        assign(term, palette: %{palette | selected_members: selected, error: nil})

      key == "Enter" ->
        if MapSet.size(palette.selected_members) == 0 do
          error = %Workspace.Creation.Error{
            code: "usage",
            message: "select at least one member repository"
          }

          assign(term, palette: %{palette | error: error})
        else
          start_workspace_preview(term, palette)
        end

      true ->
        term
    end
  end

  defp workspace_create_spec(palette) do
    %{
      project: palette.project.name,
      topic: String.trim(Map.get(palette.fields, :topic, "")),
      from: palette.from_topic,
      branch: trim_or_nil(Map.get(palette.fields, :branch, "")),
      members: Enum.filter(palette.project.repos, &MapSet.member?(palette.selected_members, &1))
    }
  end

  defp trim_or_nil(value) do
    case String.trim(to_string(value)) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp start_workspace_preview(term, palette) do
    spec = workspace_create_spec(palette)

    case Control.workspace_creation_command(spec) do
      {:ok, _args} ->
        request = make_ref()
        runner = Map.get(term.assigns, :workspace_creation_runner)
        opts = workspace_creation_opts(term, runner)

        palette = %{
          palette
          | stage: :preview,
            loading?: true,
            awaiting: request,
            spec: spec,
            command_line: Control.workspace_creation_command_line(spec),
            preview: nil,
            create_error: nil,
            error: nil
        }

        term = assign(term, palette: palette)

        run_ui_task(term, {:workspace_preview, palette.token, request}, fn ->
          Control.preview_workspace_creation(spec, opts)
        end)

      {:error, error} ->
        assign(term, palette: %{palette | error: error})
    end
  end

  defp workspace_preview_input(term, palette, key) do
    cond do
      Map.get(palette, :loading?, false) ->
        if key == "Escape" do
          palette = %{
            palette
            | stage: :members,
              loading?: false,
              awaiting: nil,
              preview: nil,
              create_error: nil,
              error: nil
          }

          assign(term, palette: palette)
        else
          term
        end

      key in ["e", "E", "Escape"] ->
        palette = %{
          palette
          | stage: :members,
            loading?: false,
            awaiting: nil,
            preview: nil,
            create_error: nil,
            error: nil
        }

        assign(term, palette: palette)

      key == "Enter" ->
        case palette.preview do
          {:ok, _result} when palette.create_error == nil ->
            start_workspace_create(term, palette)

          _ ->
            term
        end

      true ->
        term
    end
  end

  defp start_workspace_create(term, palette) do
    spec = palette.spec
    request = make_ref()
    runner = Map.get(term.assigns, :workspace_creation_runner)
    opts = workspace_creation_opts(term, runner)

    palette = %{palette | stage: :creating, loading?: true, awaiting: request, create_error: nil}
    term = assign(term, palette: palette)

    run_ui_task(term, {:workspace_create, palette.token, request}, fn ->
      Control.create_workspace(spec, opts)
    end)
  end

  defp workspace_create_title(palette) do
    case palette.stage do
      :projects -> "New workspace · project"
      :details -> "New workspace · details · #{palette.project && palette.project.name}"
      :sources -> "New workspace · source · #{palette.project && palette.project.name}"
      :members -> "New workspace · members · #{palette.project && palette.project.name}"
      :preview -> "New workspace · preview · #{workspace_create_name(palette)}"
      :creating -> "New workspace · creating · #{workspace_create_name(palette)}"
    end
  end

  defp workspace_create_name(palette) do
    project = palette.project && palette.project.name
    topic = String.trim(Map.get(palette.fields, :topic, ""))

    case {project, topic} do
      {p, t} when is_binary(p) and p != "" and t != "" -> "#{p}@#{t}"
      {p, _} when is_binary(p) and p != "" -> p
      _ -> "(new workspace)"
    end
  end

  defp workspace_create_keybindings(palette) do
    case palette.stage do
      :projects ->
        cond do
          Map.get(palette, :loading?, false) ->
            [%{key: "Esc", label: "cancel"}]

          palette.op != nil ->
            [
              %{key: "type", label: "filter text"},
              %{key: "Enter", label: "apply"},
              %{key: "Esc", label: "clear"}
            ]

          palette.error != nil ->
            [%{key: "r", label: "retry"}, %{key: "Esc", label: "close"}]

          true ->
            [
              %{key: "↑/↓", label: "select project"},
              %{key: "Enter", label: "next"},
              %{key: "/", label: "filter"},
              %{key: "Esc", label: "cancel"}
            ]
        end

      :details ->
        [
          %{key: "type", label: "value"},
          %{key: "Enter/Tab", label: "next"},
          %{key: "Esc", label: "back"}
        ]

      :sources ->
        cond do
          Map.get(palette, :loading?, false) ->
            [%{key: "Esc", label: "back"}]

          palette.sources_error != nil ->
            [%{key: "r", label: "retry"}, %{key: "Esc", label: "back"}]

          true ->
            [
              %{key: "↑/↓", label: "select topic"},
              %{key: "Enter", label: "next"},
              %{key: "Esc", label: "back"}
            ]
        end

      :members ->
        [
          %{key: "↑/↓", label: "member"},
          %{key: "space", label: "toggle"},
          %{key: "a", label: "all"},
          %{key: "Enter", label: "preview"},
          %{key: "Esc", label: "back"}
        ]

      :preview ->
        cond do
          Map.get(palette, :loading?, false) ->
            [%{key: "Esc", label: "back"}]

          match?({:ok, _}, palette.preview) and palette.create_error == nil ->
            [
              %{key: "Enter", label: "create"},
              %{key: "e", label: "back"},
              %{key: "Esc", label: "back"}
            ]

          true ->
            [%{key: "e", label: "edit"}, %{key: "Esc", label: "back"}]
        end

      :creating ->
        []
    end
  end

  defp workspace_create_lines(palette, assigns) do
    case palette.stage do
      :projects -> workspace_project_stage_lines(palette, assigns)
      :details -> workspace_details_stage_lines(palette)
      :sources -> workspace_sources_stage_lines(palette, assigns)
      :members -> workspace_members_stage_lines(palette, assigns)
      :preview -> workspace_preview_stage_lines(palette, assigns)
      :creating -> workspace_preview_stage_lines(palette, assigns)
    end
  end

  defp workspace_project_stage_lines(palette, assigns) do
    cond do
      Map.get(palette, :loading?, false) ->
        [Dialog.plain("loading Gitspace projects…")]

      palette.error != nil and palette.projects == [] ->
        creation_error_lines(palette.error)

      true ->
        header =
          case palette.op do
            {:filter, buf} ->
              [
                Dialog.line([
                  Dialog.span("filter: ", "text-accent bold"),
                  Dialog.span(buf, "text")
                ])
              ]

            _ ->
              []
          end

        header =
          header ++
            if(palette.error == nil,
              do: [],
              else: [Dialog.blank() | creation_error_lines(palette.error)]
            )

        header = header ++ if(header == [], do: [], else: [Dialog.blank()])
        available = overlay_list_rows(assigns, length(header))
        compact? = Map.get(assigns, :mode) == :inline
        header ++ palette_item_lines(palette.items, palette.index, available, compact?)
    end
  end

  defp workspace_details_stage_lines(palette) do
    project = palette.project
    fields = palette.fields

    field_line = fn field, label, hint ->
      active? = palette.field == field

      Dialog.line([
        Dialog.span(
          if(active?, do: "› ", else: "  "),
          if(active?, do: "text-accent bold", else: "text-muted")
        ),
        Dialog.span(String.pad_trailing(label, 8), "text-primary"),
        Dialog.span(Map.get(fields, field, ""), if(active?, do: "bold text", else: "text")),
        Dialog.span(hint, "text-muted")
      ])
    end

    default_base = project.default_ref || "repo default"

    default_branch =
      if is_binary(project.branch_template) and project.branch_template != "",
        do: "  (optional, template #{project.branch_template})",
        else: "  (optional, derived from topic)"

    lines = [
      Dialog.line([
        Dialog.span(String.pad_trailing("project", 8), "text-primary"),
        Dialog.span("#{project.name} · #{length(project.repos)} repo(s)", "bold text")
      ]),
      Dialog.line([
        Dialog.span(String.pad_trailing("", 8), "text-muted"),
        Dialog.span(Enum.join(project.repos, ", "), "text-muted")
      ]),
      Dialog.blank(),
      field_line.(:topic, "topic", "  (required)"),
      field_line.(:branch, "branch", default_branch),
      Dialog.blank(),
      Dialog.line([
        Dialog.span("  ", nil),
        Dialog.span(
          "next: choose start source — project default (#{default_base}) or another topic",
          "text-muted"
        )
      ])
    ]

    missing =
      if project.missing_repos == [],
        do: [],
        else: [
          Dialog.line([
            Dialog.span("missing repos: ", "text-warning"),
            Dialog.span(Enum.join(project.missing_repos, ", "), "text-muted")
          ])
        ]

    lines ++ missing ++ creation_error_block(palette.error)
  end

  defp workspace_sources_stage_lines(palette, assigns) do
    header = [
      Dialog.line([
        Dialog.span("workspace ", "text-primary"),
        Dialog.span(workspace_create_name(palette), "bold text")
      ]),
      Dialog.line([
        Dialog.span("source  ", "text-primary"),
        Dialog.span("choose the topic to fork from", "text-muted")
      ]),
      Dialog.blank()
    ]

    cond do
      Map.get(palette, :loading?, false) ->
        header ++ [Dialog.plain("loading topics…")]

      palette.sources_error != nil ->
        header ++ creation_error_lines(palette.sources_error)

      true ->
        items = workspace_source_items(palette)
        available = max(overlay_list_rows(assigns, length(header)), 1)
        start = list_window_start(palette.source_index, length(items), available)

        rows =
          items
          |> Enum.with_index()
          |> Enum.slice(start, available)
          |> Enum.map(fn {item, i} ->
            selected? = i == palette.source_index

            Dialog.line([
              Dialog.span(
                if(selected?, do: "› ", else: "  "),
                if(selected?, do: "text-accent bold", else: "text-muted")
              ),
              Dialog.span(
                item.label,
                if(selected?, do: "bold text-primary", else: "text-primary")
              ),
              Dialog.span("  " <> item.detail, "text-muted")
            ])
          end)

        header ++ rows
    end
  end

  defp workspace_members_stage_lines(palette, assigns) do
    repos = palette.project.repos
    selected = palette.selected_members

    header = [
      Dialog.line([
        Dialog.span("project ", "text-primary"),
        Dialog.span(
          "#{palette.project.name}@#{String.trim(Map.get(palette.fields, :topic, ""))}",
          "bold text"
        )
      ]),
      Dialog.line([
        Dialog.span(
          "#{MapSet.size(selected)} of #{length(repos)} member(s) selected",
          "text-muted"
        )
      ]),
      Dialog.blank()
    ]

    available = max(overlay_list_rows(assigns, length(header) + 1), 1)
    start = list_window_start(palette.member_index, length(repos), available)

    item_lines =
      if repos == [] do
        [Dialog.plain("(no repositories)")]
      else
        repos
        |> Enum.with_index()
        |> Enum.slice(start, available)
        |> Enum.map(fn {repo, i} ->
          selected? = i == palette.member_index
          checked? = MapSet.member?(selected, repo)

          Dialog.line([
            Dialog.span(
              if(selected?, do: "› ", else: "  "),
              if(selected?, do: "text-accent bold", else: "text-muted")
            ),
            Dialog.span(
              if(checked?, do: "[x] ", else: "[ ] "),
              if(checked?, do: "text-success", else: "text-muted")
            ),
            Dialog.span(repo, if(selected?, do: "bold text-primary", else: "text-primary"))
          ])
        end)
      end

    header ++ item_lines ++ creation_error_block(palette.error)
  end

  defp workspace_preview_stage_lines(palette, assigns) do
    width = max(overlay_text_width(assigns) - 1, 20)

    header =
      [
        Dialog.line([
          Dialog.span("workspace ", "text-primary"),
          Dialog.span(workspace_create_name(palette), "bold text")
        ])
      ] ++
        wrapped_command_lines(palette.command_line || "gitspace workspace new", width)

    preview_lines =
      if palette.stage == :creating or Map.get(palette, :loading?, false) do
        [
          Dialog.line([
            Dialog.span(
              if(palette.stage == :creating,
                do: "creating workspace…",
                else: "planning workspace (gitspace --dry-run)…"
              ),
              "text-warning"
            )
          ])
        ]
      else
        case palette.preview do
          {:ok, result} ->
            workspace_result_lines(result)

          {:error, {:partial, result, error}} ->
            workspace_result_lines(result) ++ [Dialog.blank() | creation_error_lines(error)]

          {:error, error} ->
            creation_error_lines(error)

          nil ->
            [Dialog.plain("(no preview)")]

          other ->
            creation_error_lines(other)
        end
      end

    create_error_lines =
      case palette.create_error do
        nil ->
          []

        {:partial, result, error} ->
          [Dialog.blank(), Dialog.line([Dialog.span("create incomplete:", "bold text-warning")])] ++
            workspace_result_lines(result) ++ creation_error_lines(error)

        error ->
          [Dialog.blank() | creation_error_lines(error)]
      end

    header ++ [Dialog.blank()] ++ preview_lines ++ create_error_lines
  end

  defp wrapped_command_lines(command, width) do
    prefix = "command: "
    indent = String.duplicate(" ", String.length(prefix))

    command
    |> String.split(~r/\s+/, trim: true)
    |> wrap_words(max(width - String.length(prefix), 10))
    |> case do
      [] -> [prefix]
      [first | rest] -> [prefix <> first | Enum.map(rest, &(indent <> &1))]
    end
  end

  defp wrap_words(words, width) do
    words
    |> Enum.reduce([], fn word, lines ->
      case lines do
        [] ->
          [word]

        [current | rest] ->
          if String.length(current) + 1 + String.length(word) <= width do
            [current <> " " <> word | rest]
          else
            [word, current | rest]
          end
      end
    end)
    |> Enum.reverse()
  end

  defp workspace_result_lines(%Workspace.Creation.Result{} = result) do
    action =
      cond do
        result.dry_run and result.created -> "would create"
        result.dry_run -> "would update"
        result.created -> "created"
        true -> "updated"
      end

    fields =
      [
        Dialog.line([
          Dialog.span("plan: ", "text-primary"),
          Dialog.span(
            "#{action} workspace #{result.workspace || "(unnamed)"}",
            "bold text-primary"
          )
        ]),
        Dialog.line([
          Dialog.span("path: ", "text-primary"),
          Dialog.span(result.path || "-", "text")
        ]),
        Dialog.line([
          Dialog.span("marker: ", "text-primary"),
          Dialog.span(result.marker_path || "-", "text-muted")
        ])
      ] ++
        if(is_binary(result.from) and result.from != "",
          do: [
            Dialog.line([
              Dialog.span("from: ", "text-primary"),
              Dialog.span(result.from, "text")
            ])
          ],
          else: []
        ) ++
        if(result.base,
          do: [
            Dialog.line([Dialog.span("base: ", "text-primary"), Dialog.span(result.base, "text")])
          ],
          else: []
        ) ++
        if(result.description,
          do: [
            Dialog.line([
              Dialog.span("description: ", "text-primary"),
              Dialog.span(result.description, "text")
            ])
          ],
          else: []
        ) ++
        if(result.labels != [],
          do: [
            Dialog.line([
              Dialog.span("labels: ", "text-primary"),
              Dialog.span(Enum.join(result.labels, ", "), "text")
            ])
          ],
          else: []
        )

    members =
      case result.members do
        [] ->
          [Dialog.plain("members: (none)")]

        members ->
          [Dialog.line([Dialog.span("members:", "text-primary")])] ++
            Enum.map(members, fn member ->
              branch =
                cond do
                  member.branch not in [nil, ""] -> "branch=#{member.branch}"
                  member.detached -> "detached"
                  true -> "branch=-"
                end

              role = if member.role in [nil, ""], do: "", else: " role=#{member.role}"

              from =
                if is_binary(member.ref) and member.ref != "" and member.ref != member.branch,
                  do: " from=#{member.ref}",
                  else: ""

              Dialog.line([
                Dialog.span("  · ", "text-muted"),
                Dialog.span("#{member.name || member.repo} ", "bold text-primary"),
                Dialog.span(
                  "(#{member.repo}, #{member.ownership}) #{branch}#{from}#{role} action=#{member.action} → #{member.path || "-"}",
                  "text-muted"
                )
              ])
            end)
      end

    fields ++ members
  end

  defp creation_error_block(nil), do: []

  defp creation_error_block(error) do
    [Dialog.blank() | creation_error_lines(error)]
  end

  defp creation_error_lines(%Workspace.Creation.Error{} = error) do
    creation_error_lines(error.message, error.hint, error.details)
  end

  defp creation_error_lines(message) when is_binary(message) do
    [Dialog.line([Dialog.span("error: ", "bold text-error"), Dialog.span(message, "text-error")])]
  end

  defp creation_error_lines(other) do
    [
      Dialog.line([
        Dialog.span("error: ", "bold text-error"),
        Dialog.span(error_text(other), "text-error")
      ])
    ]
  end

  defp creation_error_lines(message, hint, details) do
    base = [
      Dialog.line([Dialog.span("error: ", "bold text-error"), Dialog.span(message, "text-error")])
    ]

    base =
      if is_binary(hint) and hint != "" do
        base ++
          [
            Dialog.line([
              Dialog.span("hint: ", "text-warning"),
              Dialog.span(hint, "text-warning")
            ])
          ]
      else
        base
      end

    failures =
      details
      |> failure_list()
      |> Enum.map(fn failure ->
        repo = map_get(failure, :repo) || "member"
        reason = map_get(failure, :reason) || map_get(failure, :message) || "failed"
        failure_hint = map_get(failure, :hint)

        suffix =
          if is_binary(failure_hint) and failure_hint != "",
            do: " (hint: #{failure_hint})",
            else: ""

        Dialog.line([
          Dialog.span("  · ", "text-error"),
          Dialog.span("#{repo}: ", "bold text-error"),
          Dialog.span("#{reason}#{suffix}", "text-muted")
        ])
      end)

    base ++ failures
  end

  defp failure_list(%{} = details) do
    (map_get(details, :failures) || [])
    |> List.wrap()
    |> Enum.filter(&is_map/1)
  end

  defp failure_list(_), do: []

  defp map_get(%{} = map, key) do
    cond do
      Map.has_key?(map, key) -> Map.get(map, key)
      Map.has_key?(map, Atom.to_string(key)) -> Map.get(map, Atom.to_string(key))
      true -> nil
    end
  end

  defp map_get(_, _), do: nil

  # -- Root-level confirmation modal ------------------------------------------

  defp open_confirm(term, attrs) do
    confirm = %{
      title: Keyword.fetch!(attrs, :title),
      message: Keyword.fetch!(attrs, :message),
      details: Keyword.get(attrs, :details, []),
      action: Keyword.fetch!(attrs, :action),
      confirm_label: Keyword.get(attrs, :confirm_label, "confirm")
    }

    assign(term, confirm: confirm)
  end

  defp close_confirm(term) do
    term
    |> assign(confirm: nil)
    |> focus_for_dialogs()
  end

  defp confirm_input(term, %{"key" => key}) do
    confirm = term.assigns.confirm

    cond do
      key in ["y", "Y"] ->
        term = close_confirm(term)
        confirm_accept(term, confirm.action)

      key in ["n", "N", "Escape"] ->
        close_confirm(term)

      true ->
        term
    end
  end

  defp confirm_input(term, _event), do: term

  defp confirm_accept(term, {:session_delete, id}) do
    case term.assigns.palette do
      %{kind: :sessions} = palette -> confirm_session_delete(term, palette, id)
      _ -> term
    end
  end

  defp confirm_accept(term, {:sessions_delete_many, ids}) do
    case term.assigns.palette do
      %{kind: :sessions} = palette -> confirm_session_delete_many(term, palette, ids)
      _ -> term
    end
  end

  defp confirm_accept(term, {:sessions_prune, ids, why}) do
    case term.assigns.palette do
      %{kind: :sessions} = palette -> confirm_session_prune(term, palette, ids, why)
      _ -> term
    end
  end

  defp confirm_accept(term, _action), do: term

  defp confirm_modal_view(assigns, screen_width, _screen_height) do
    case Map.get(assigns, :confirm) do
      nil ->
        nil

      confirm ->
        width = screen_width |> Kernel.-(8) |> max(28) |> min(64)
        inner = max(width - 4, 10)

        message_lines =
          confirm.message
          |> wrap_text_to_width(inner)
          |> Enum.map(&Dialog.line([Dialog.span(&1, "text")]))

        detail_lines =
          confirm.details
          |> Dialog.normalize_lines()
          |> Enum.map(&Dialog.fit_line(&1, inner))

        keybindings = [
          %{key: "y", label: confirm.confirm_label || "confirm"},
          %{key: "n/Esc", label: "cancel"}
        ]

        key_lines = Dialog.keybinding_lines(keybindings, inner)

        lines =
          message_lines ++
            if(detail_lines == [], do: [], else: [Dialog.blank() | detail_lines]) ++
            [Dialog.blank() | key_lines]

        %{
          width: width,
          height: length(lines) + 4,
          title: confirm.title,
          lines: lines
        }
    end
  end

  defp wrap_text_to_width(text, width) do
    text
    |> to_string()
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case String.split(line, ~r/\s+/, trim: true) do
        [] -> [""]
        words -> wrap_words(words, max(width, 5))
      end
    end)
  end

  # -- Per-sandbox review / diff / checkpoints --------------------------------

  defp open_review(term) do
    token = make_ref()
    term = clear_transient_overlays(term)

    review = %{
      token: token,
      loading?: true,
      undoing?: nil,
      snapshot: nil,
      error: nil,
      lines: [],
      sections: [],
      selected: 0,
      scroll: 0,
      confirm_undo: nil
    }

    term
    |> assign(review: review)
    |> start_review_load(token)
    |> focus_overlay()
  end

  defp start_review_load(term, token) do
    session_id = term.assigns.session_id
    runner = Map.get(term.assigns, :review_runner) || (&Control.session_review/1)

    run_ui_task(term, {:review_load, token}, fn -> runner.(session_id) end)
  end

  defp refresh_review(term, review) do
    token = make_ref()
    review = %{review | token: token, loading?: true, error: nil, confirm_undo: nil}
    term = assign(term, review: review)
    start_review_load(term, token)
  end

  defp apply_review_result(term, token, result) do
    case term.assigns.review do
      %{token: ^token} = review ->
        case result do
          {:ok, %Review.Snapshot{} = snapshot} ->
            apply_review_snapshot(term, review, snapshot, [])
            |> focus_overlay()

          {:error, reason} ->
            assign(term, review: %{review | loading?: false, error: reason})

          other ->
            error = {:invalid_review_result, other}
            assign(term, review: %{review | loading?: false, error: error})
        end

      _ ->
        term
    end
  end

  defp apply_review_snapshot(term, review, %Review.Snapshot{} = snapshot, opts) do
    layout = review_layout(snapshot)
    count = length(layout.sections)
    selected = review.selected |> max(0) |> min(max(count - 1, 0))

    scroll =
      if Keyword.get(opts, :jump_selected?, false) do
        case Enum.at(layout.sections, selected) do
          {_sandbox, start} -> start
          nil -> 0
        end
      else
        max_scroll = max(length(layout.lines) - 1, 0)
        review.scroll |> max(0) |> min(max_scroll)
      end

    review = %{
      review
      | loading?: false,
        undoing?: nil,
        error: nil,
        snapshot: snapshot,
        lines: layout.lines,
        sections: layout.sections,
        selected: selected,
        scroll: scroll,
        confirm_undo: nil
    }

    assign(term, review: review)
  end

  defp apply_review_undo_result(term, token, %Review.Sandbox{} = sandbox, result) do
    case term.assigns.review do
      %{token: ^token} = review ->
        {undo_result, review_result} = result
        review = %{review | undoing?: nil, confirm_undo: nil}
        term = assign(term, review: review)

        term =
          case review_result do
            {:ok, %Review.Snapshot{} = snapshot} ->
              apply_review_snapshot(term, review, snapshot, jump_selected?: true)

            _ ->
              term
          end

        assign(term, note: review_undo_note(sandbox, undo_result))

      _ ->
        term
    end
  end

  defp review_undo_note(sandbox, result) do
    label = sandbox.label || sandbox.id || "sandbox"

    case result do
      {:ok, 0} ->
        "· undid last checkpoint for #{label} — no earlier checkpoint left"

      {:ok, n} ->
        "· undid last checkpoint for #{label} — #{n} checkpoint(s) left"

      {:error, :nothing_to_undo} ->
        "· nothing to undo for #{label}"

      {:error, :busy} ->
        "· cannot undo while a turn runs"

      {:error, {:unknown_sandbox, repo}} ->
        "· unknown sandbox: #{repo}"

      {:error, {:undo_partial, %{restored: restored, failed: failed}}} ->
        restored_text = Enum.join(restored, ", ")

        failed_text =
          Enum.map_join(failed, "; ", fn {name, reason} ->
            "#{name}: #{error_text(reason)}"
          end)

        "· undo partial for #{label} — restored: #{restored_text}; failed: #{failed_text}"

      {:error, reason} ->
        "· undo failed for #{label}: #{error_text(reason)}"
    end
  end

  defp review_input(term, %{"key" => key}) do
    review = term.assigns.review

    cond do
      review == nil ->
        term

      Map.get(review, :undoing?) != nil ->
        term

      Map.get(review, :loading?, false) ->
        if key == "Escape", do: close_review(term), else: term

      review.confirm_undo != nil ->
        cond do
          key in ["y", "Y"] ->
            start_review_undo(term, review, review.confirm_undo)

          key in ["n", "N", "Escape"] ->
            assign(term, review: %{review | confirm_undo: nil})

          true ->
            term
        end

      key == "Escape" ->
        close_review(term)

      key in ["r", "R"] ->
        refresh_review(term, review)

      key in ["u", "U"] ->
        review_prompt_undo(term, review)

      key in ["[", "ArrowLeft"] ->
        review_select_sandbox(term, review, -1)

      key in ["]", "ArrowRight"] ->
        review_select_sandbox(term, review, 1)

      key in ["ArrowUp", "k"] ->
        review_scroll(term, review, -1)

      key in ["ArrowDown", "j"] ->
        review_scroll(term, review, 1)

      key in ["PageUp", "page_up"] ->
        review_scroll(term, review, -review_visible_lines_term(term))

      key in ["PageDown", "page_down"] ->
        review_scroll(term, review, review_visible_lines_term(term))

      key in ["Home", "g"] ->
        review_scroll_to(term, review, 0)

      key in ["End", "G"] ->
        review_scroll_to(term, review, review_max_scroll(term, review))

      true ->
        term
    end
  end

  defp review_input(term, _event), do: term

  defp close_review(term) do
    term
    |> assign(review: nil)
    |> focus_composer()
  end

  defp review_visible_lines(assigns), do: max(overlay_list_rows(assigns, 1), 1)

  defp review_visible_lines_term(term) do
    max(transcript_height_for_term(term) - 7, 1)
  end

  defp review_max_scroll(term, review) do
    max(length(review.lines) - review_visible_lines_term(term), 0)
  end

  defp review_scroll(term, review, delta) do
    review_scroll_to(term, review, review.scroll + delta)
  end

  defp review_scroll_to(term, review, scroll) do
    scroll = scroll |> max(0) |> min(review_max_scroll(term, review))
    assign(term, review: %{review | scroll: scroll})
  end

  defp review_select_sandbox(term, review, delta) do
    count = length(review.sections)

    if count == 0 do
      term
    else
      selected =
        cond do
          delta < 0 and review.selected <= 0 -> count - 1
          delta > 0 and review.selected >= count - 1 -> 0
          true -> review.selected + delta
        end
        |> max(0)
        |> min(count - 1)

      start =
        case Enum.at(review.sections, selected) do
          {_sandbox, line} -> line
          nil -> 0
        end

      scroll = start |> max(0) |> min(review_max_scroll(term, review))
      assign(term, review: %{review | selected: selected, scroll: scroll})
    end
  end

  defp review_selected_sandbox(review) do
    case Enum.at(review.sections, review.selected) do
      {sandbox, _start} -> sandbox
      nil -> nil
    end
  end

  defp review_prompt_undo(term, review) do
    case review_selected_sandbox(review) do
      nil ->
        assign(term, note: "· no sandbox selected")

      %Review.Sandbox{checkpoint_count: 0, label: label} ->
        assign(term, note: "· no checkpoint for #{label}")

      %Review.Sandbox{} = sandbox ->
        assign(term, review: %{review | confirm_undo: sandbox})
    end
  end

  defp start_review_undo(term, review, %Review.Sandbox{} = sandbox) do
    token = review.token
    session_id = term.assigns.session_id
    undo_runner = Map.get(term.assigns, :undo_runner) || (&Control.undo/2)
    review_runner = Map.get(term.assigns, :review_runner) || (&Control.session_review/1)
    review = %{review | confirm_undo: nil, undoing?: sandbox.id}
    term = assign(term, review: review)

    run_ui_task(term, {:review_undo, token, sandbox}, fn ->
      undo_result = undo_runner.(session_id, repo: sandbox.id)

      review_result =
        case undo_result do
          {:ok, _} -> review_runner.(session_id)
          {:error, {:undo_partial, _}} -> review_runner.(session_id)
          _ -> :skip
        end

      {undo_result, review_result}
    end)
  end

  defp review_title(review) do
    case review.snapshot do
      %Review.Snapshot{} ->
        label =
          case review_selected_sandbox(review) do
            %Review.Sandbox{label: label} -> label
            nil -> nil
          end

        count = length(review.sections)

        selected =
          if is_binary(label) and count > 0,
            do: "#{review.selected + 1}/#{count} #{label}",
            else: nil

        ["Review", review.snapshot.workspace_name, selected]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(" · ")

      _ ->
        "Review"
    end
  end

  defp review_layout(%Review.Snapshot{} = snapshot) do
    total = length(snapshot.sandboxes)
    changed = Enum.count(snapshot.sandboxes, &(&1.error == nil and &1.changed_files > 0))
    checkpoints = Enum.reduce(snapshot.sandboxes, 0, &(&1.checkpoint_count + &2))

    header = [
      Dialog.line([
        Dialog.span(String.pad_trailing("workspace", 10), "text-primary"),
        Dialog.span(snapshot.workspace_name || "-", "bold text")
      ]),
      Dialog.line([
        Dialog.span(String.pad_trailing("root", 10), "text-primary"),
        Dialog.span(snapshot.workspace_root || "-", "text-muted")
      ]),
      Dialog.line([
        Dialog.span(String.pad_trailing("summary", 10), "text-primary"),
        Dialog.span(
          "#{total} sandbox(es) · #{changed} changed · #{checkpoints} checkpoint(s)",
          "text-muted"
        )
      ]),
      Dialog.blank()
    ]

    if total == 0 do
      %{lines: header ++ [Dialog.plain("(no sandboxes in this session)")], sections: []}
    else
      {blocks, sections, _offset} =
        snapshot.sandboxes
        |> Enum.with_index()
        |> Enum.reduce({[], [], length(header)}, fn {sandbox, index}, {lines, sections, offset} ->
          block = review_sandbox_lines(sandbox, index, total)

          {lines ++ block ++ [Dialog.blank()], sections ++ [{sandbox, offset}],
           offset + length(block) + 1}
        end)

      %{lines: header ++ blocks, sections: sections}
    end
  end

  defp review_sandbox_lines(%Review.Sandbox{} = sandbox, index, total) do
    branch = sandbox.branch || sandbox.ref || sandbox.base || "-"
    mode = if sandbox.read_only, do: "read-only", else: "read-write"
    role = if sandbox.role in [nil, ""], do: "", else: " · role #{sandbox.role}"

    header = [
      Dialog.line([
        Dialog.span("== #{index + 1}/#{total} · #{sandbox.label} ==", "bold text-primary")
      ]),
      Dialog.line([
        Dialog.span("  ", nil),
        Dialog.span(sandbox.ownership || "owned", "text-accent"),
        Dialog.span(" · #{mode} · branch #{branch}#{role}", "text-muted")
      ]),
      Dialog.line([
        Dialog.span("  checkpoints: ", "text-primary"),
        Dialog.span(
          "#{sandbox.checkpoint_count}#{last_checkpoint_suffix(sandbox.last_checkpoint_at)}",
          if(sandbox.checkpoint_count > 0, do: "text-accent", else: "text-muted")
        )
      ])
    ]

    body =
      cond do
        is_binary(sandbox.error) ->
          [
            Dialog.line([
              Dialog.span("  error: ", "bold text-error"),
              Dialog.span(sandbox.error, "text-error")
            ])
          ]

        true ->
          [
            Dialog.line([
              Dialog.span("  changes: ", "text-primary"),
              Dialog.span(
                "#{sandbox.changed_files} file(s), +#{sandbox.insertions} / -#{sandbox.deletions}",
                if(sandbox.changed_files > 0, do: "text-warning", else: "text-muted")
              )
            ])
          ] ++
            review_changes_lines(sandbox) ++ review_diff_lines(sandbox.diff)
      end

    header ++ body
  end

  defp last_checkpoint_suffix(nil), do: ""

  defp last_checkpoint_suffix(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, dt} -> " (last #{Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")})"
      _ -> " (last #{ms})"
    end
  end

  defp last_checkpoint_suffix(_), do: ""

  defp review_changes_lines(%Review.Sandbox{changes: []}) do
    [Dialog.line([Dialog.span("  working tree clean", "text-success")])]
  end

  defp review_changes_lines(%Review.Sandbox{changes: changes}) do
    [Dialog.line([Dialog.span("  files:", "text-primary")])] ++
      Enum.map(changes, &review_change_line/1)
  end

  defp review_change_line(%Review.Change{} = change) do
    status = String.pad_trailing(change.status, 2)

    path =
      if is_binary(change.old_path) and change.old_path != "",
        do: "#{change.old_path} -> #{change.path}",
        else: change.path

    status_class =
      cond do
        change.untracked? -> "text-warning"
        change.status in ["A"] -> "text-success"
        change.status in ["D"] -> "text-error"
        true -> "text-accent"
      end

    Dialog.line([
      Dialog.span("    #{status} ", status_class),
      Dialog.span(path, "text")
    ])
  end

  defp review_diff_lines(diff) when diff in [nil, ""] do
    [
      Dialog.line([
        Dialog.span(
          "  diff: (no tracked changes; untracked files are listed above)",
          "text-muted"
        )
      ])
    ]
  end

  defp review_diff_lines(diff) do
    lines =
      diff
      |> String.trim_trailing("\n")
      |> String.split("\n")

    if lines == [""] do
      review_diff_lines(nil)
    else
      [Dialog.line([Dialog.span("  diff:", "text-primary")])] ++
        Enum.map(lines, fn line -> Dialog.line([Dialog.span(line, review_diff_class(line))]) end)
    end
  end

  defp review_diff_class("+++" <> _), do: "bold text-muted"
  defp review_diff_class("---" <> _), do: "bold text-muted"
  defp review_diff_class("@@" <> _), do: "bold text-accent"
  defp review_diff_class("diff --git" <> _), do: "bold text-primary"
  defp review_diff_class("+" <> _), do: "text-success"
  defp review_diff_class("-" <> _), do: "text-error"
  defp review_diff_class(_), do: "text-muted"

  defp review_status_line(review, start, shown, total) do
    count = length(review.sections)

    selected =
      case review_selected_sandbox(review) do
        %Review.Sandbox{label: label} -> "#{review.selected + 1}/#{count} #{label}"
        nil -> "0/0"
      end

    range =
      if total == 0,
        do: "0/0",
        else: "#{start + 1}-#{min(start + shown, total)}/#{total}"

    refreshing = if Map.get(review, :loading?, false), do: " · refreshing…", else: ""

    Dialog.line([
      Dialog.span(selected, "bold text-primary"),
      Dialog.span(" · lines #{range}#{refreshing}", "text-muted")
    ])
  end

  defp review_error_lines(error) when is_binary(error) do
    [Dialog.line([Dialog.span("error: ", "bold text-error"), Dialog.span(error, "text-error")])]
  end

  defp review_error_lines(other) do
    [
      Dialog.line([
        Dialog.span("error: ", "bold text-error"),
        Dialog.span(error_text(other), "text-error")
      ])
    ]
  end

  defp workspace_context_resolver(term) do
    Map.get(term.assigns, :workspace_context_resolver) ||
      (&Control.resolve_workspace_context/1)
  end

  defp new_nav_palette(kind, title, project) do
    %{
      kind: kind,
      title: title,
      items: [],
      all_items: [],
      index: 0,
      op: nil,
      filter: "",
      loading?: false,
      project: project,
      current_root: nil,
      operation: nil,
      handoff_id: nil,
      header_lines: [],
      entries: []
    }
  end

  defp apply_inventory_result(term, result) do
    {entries, warning} = normalize_inventory_result(result)
    term = assign(term, inventory_entries: entries, inventory_warning: warning)

    case term.assigns.palette do
      %{kind: kind} = palette when kind in [:projects, :workspaces, :transfer, :handoff_target] ->
        palette = populate_nav_palette(palette, entries, warning)
        assign(term, palette: palette)

      _ ->
        term
    end
  end

  defp ui_task_result(term, :inventory, result), do: apply_inventory_result(term, result)

  defp ui_task_result(term, {:workspace_projects, token, request}, result),
    do: apply_workspace_projects_result(term, token, request, result)

  defp ui_task_result(term, {:workspace_sources, token, request}, result),
    do: apply_workspace_sources_result(term, token, request, result)

  defp ui_task_result(term, {:workspace_preview, token, request}, result),
    do: apply_workspace_preview_result(term, token, request, result)

  defp ui_task_result(term, {:workspace_create, token, request}, result),
    do: apply_workspace_create_result(term, token, request, result)

  defp ui_task_result(term, {:review_load, token}, result),
    do: apply_review_result(term, token, result)

  defp ui_task_result(term, {:review_undo, token, sandbox}, result),
    do: apply_review_undo_result(term, token, sandbox, result)

  defp ui_task_result(term, _kind, _result), do: term

  defp normalize_inventory_result(%{entries: entries, warning: warning}) when is_list(entries),
    do: {entries, warning}

  defp normalize_inventory_result(entries) when is_list(entries), do: {entries, nil}

  defp normalize_inventory_result(_other),
    do: {[], "workspace inventory returned an invalid result"}

  defp populate_nav_palette(palette, entries, warning) do
    base_items = nav_base_items(palette, entries)
    items = filter_nav_items(base_items, Map.get(palette, :filter, ""))
    index = min(max(Map.get(palette, :index, 0), 0), max(length(items) - 1, 0))

    %{
      palette
      | entries: entries,
        loading?: false,
        all_items: base_items,
        items: items,
        index: index,
        header_lines: if(is_binary(warning), do: [warning], else: [])
    }
  end

  defp nav_base_items(%{kind: :projects}, entries) do
    entries
    |> gitspace_workspaces()
    |> Enum.group_by(& &1.project)
    |> Enum.map(fn {project, workspaces} ->
      workspace_names = workspaces |> Enum.map(& &1.name) |> Enum.reject(&is_nil/1)

      %{
        value: project,
        label: project || "(no project)",
        detail: "#{length(workspaces)} workspace(s) · #{Enum.join(workspace_names, ", ")}"
      }
    end)
    |> Enum.sort_by(& &1.label)
  end

  defp nav_base_items(%{kind: :workspaces, project: project}, entries) do
    entries
    |> gitspace_workspaces()
    |> filter_nav_project(project)
    |> workspace_nav_items()
  end

  defp nav_base_items(
         %{kind: :transfer, project: project, current_root: current_root},
         entries
       ) do
    entries
    |> filter_nav_project(project)
    |> Enum.reject(fn entry ->
      is_binary(entry.root) and is_binary(current_root) and
        Path.expand(entry.root) == Path.expand(current_root)
    end)
    |> workspace_nav_items()
  end

  defp nav_base_items(%{kind: :handoff_target, project: project}, entries) do
    entries
    |> filter_nav_project(project)
    |> workspace_nav_items()
  end

  defp gitspace_workspaces(entries),
    do: Enum.filter(entries, &(&1.source == :gitspace))

  defp filter_nav_project(entries, :all), do: entries
  defp filter_nav_project(entries, project), do: Enum.filter(entries, &(&1.project == project))

  defp workspace_nav_items(entries) do
    Enum.map(entries, fn entry ->
      %{
        value: entry,
        label: entry.name || entry.root || "(unknown workspace)",
        detail: workspace_entry_detail(entry)
      }
    end)
  end

  defp filter_nav_items(items, buf) do
    needle = buf |> to_string() |> String.trim() |> String.downcase()

    if needle == "" do
      items
    else
      Enum.filter(items, fn item ->
        String.downcase("#{Map.get(item, :label, "")} #{Map.get(item, :detail, "")}")
        |> String.contains?(needle)
      end)
    end
  end

  defp workspace_entry_detail(%Workspace.Inventory.Entry{} = entry) do
    parts =
      [
        entry.root,
        if(entry.source != :gitspace, do: "session-only"),
        if(entry.member_count, do: "#{entry.member_count} member(s)"),
        if(entry.dirty > 0, do: "#{entry.dirty} dirty")
      ]
      |> Enum.reject(&(&1 in [nil, ""]))

    detail = Enum.join(parts, " · ")
    if entry.labels == [], do: detail, else: detail <> " · " <> Enum.join(entry.labels, ",")
  end

  defp reload_session_palette(term, palette) do
    filtered = session_palette_filtered(palette)

    items =
      filtered
      |> Enum.take(100)
      |> Enum.map(&session_palette_item(&1, palette))

    index = min(Map.get(palette, :index, 0), max(length(items) - 1, 0))

    total_size =
      Enum.reduce(filtered, 0, fn session, acc -> acc + Map.get(session, :size, 0) end)

    palette =
      palette
      |> Map.put(:items, items)
      |> Map.put(:index, max(index, 0))
      |> Map.put(:title, session_palette_title(palette))
      |> Map.put(:filtered_count, length(filtered))
      |> Map.put(:filtered_size, total_size)
      |> Map.put(:header_lines, [])

    assign(term, palette: palette)
  end

  defp session_palette_filtered(palette) do
    search = palette |> Map.get(:search) |> to_string() |> String.trim()
    filter = palette.filter |> to_string() |> String.trim()

    sessions =
      if search != "" do
        Store.search(search)
      else
        if Map.get(palette, :all?, false) do
          Store.list()
        else
          Store.list_in(Map.get(palette, :workspace))
        end
      end

    if filter == "" do
      sessions
    else
      needle = String.downcase(filter)

      Enum.filter(sessions, fn s ->
        String.downcase("#{session_search_text(s)}") |> String.contains?(needle)
      end)
    end
  end

  defp session_search_text(s) do
    matches =
      case Map.get(s, :matches) do
        list when is_list(list) -> Enum.map_join(list, " ", &to_string(Map.get(&1, :text, "")))
        _ -> ""
      end

    base =
      "#{Map.get(s, :id)} #{Map.get(s, :model) || ""} #{Map.get(s, :status)} " <>
        "#{Map.get(s, :workspace_root) || ""} #{Map.get(s, :workspace_name) || ""} " <>
        "#{Map.get(s, :project) || ""}"

    base <> " " <> matches
  end

  defp session_palette_item(s, _palette) do
    id = s |> Map.get(:id) |> to_string() |> String.slice(0, 22)
    status = s |> Map.get(:status) |> to_string()
    age = Format.age(Map.get(s, :saved_at))
    size = Format.bytes(Map.get(s, :size, 0))

    label = "#{id}  #{status}  #{age}  #{size}"

    detail =
      case Map.get(s, :matches) do
        [%{text: text} | _] = matches ->
          more = if length(matches) > 1, do: " (+#{length(matches) - 1})", else: ""

          snippet =
            text
            |> to_string()
            |> String.replace(~r/\s+/, " ")
            |> String.slice(0, 80)

          "↳ #{snippet}#{more}"

        _ ->
          model = Map.get(s, :model) || "-"
          project = Map.get(s, :project)
          workspace = Map.get(s, :workspace_name)
          root = Map.get(s, :workspace_root)

          cond do
            is_binary(project) and project != "" and is_binary(workspace) and workspace != "" ->
              "#{model} · #{workspace}"

            is_binary(root) and root != "" ->
              "#{model} · cwd: #{Format.short_path(root, 30)}"

            is_binary(workspace) and workspace != "" ->
              "#{model} · #{workspace}"

            true ->
              model
          end
      end

    workspace_root = Map.get(s, :workspace_root)
    available? = session_root_available?(workspace_root)

    %{
      value: s.id,
      label: label,
      detail: detail,
      id: id,
      status: status,
      age: age,
      size: size,
      workspace_root: workspace_root,
      available?: available?
    }
  end

  defp session_root_available?(root) do
    is_binary(root) and root != "" and File.dir?(root)
  end

  defp session_palette_meta_line(palette) do
    count = Map.get(palette, :filtered_count, length(Map.get(palette, :items, [])))
    size = Format.bytes(Map.get(palette, :filtered_size, 0))
    search = palette |> Map.get(:search) |> to_string() |> String.trim()
    filter = palette.filter |> to_string() |> String.trim()

    scope =
      cond do
        search != "" -> "search"
        Map.get(palette, :all?, false) -> "all workspaces"
        true -> Map.get(palette, :workspace_name) || "this dir"
      end

    spans =
      [
        Dialog.span("#{count} session(s)", "bold text-primary"),
        Dialog.span(" · #{size}", "text-muted"),
        Dialog.span("  [#{scope}]", "text-accent")
      ]
      |> then(fn acc ->
        if search != "", do: acc ++ [Dialog.span("  search: #{search}", "text-accent")], else: acc
      end)
      |> then(fn acc ->
        if filter != "", do: acc ++ [Dialog.span("  filter: #{filter}", "text-accent")], else: acc
      end)

    Dialog.line(spans)
  end

  defp session_palette_prompt_line(palette) do
    case Map.get(palette, :op) do
      {:filter, buf} ->
        Dialog.line([Dialog.span("filter: ", "text-primary"), Dialog.span(buf, "text")])

      {:search, buf} ->
        Dialog.line([Dialog.span("search: ", "text-primary"), Dialog.span(buf, "text")])

      {:rename, id, buf} ->
        Dialog.line([Dialog.span("rename #{id}: ", "text-primary"), Dialog.span(buf, "text")])

      {:prune, buf} ->
        Dialog.line([
          Dialog.span("prune older than N days: ", "text-primary"),
          Dialog.span(buf, "text")
        ])

      {:prune_size, buf} ->
        Dialog.line([
          Dialog.span("prune larger than N MB: ", "text-primary"),
          Dialog.span(buf, "text")
        ])

      _ ->
        nil
    end
  end

  defp session_status_class("idle"), do: "text-success"
  defp session_status_class("running"), do: "text-warning"
  defp session_status_class("streaming"), do: "text-warning"
  defp session_status_class("interrupted"), do: "text-warning"
  defp session_status_class("error"), do: "text-error"
  defp session_status_class(_), do: "text-muted"

  defp session_palette_lines(palette, assigns) do
    header = [
      session_palette_meta_line(palette),
      Dialog.blank(),
      Dialog.blank()
    ]

    prompt = session_palette_prompt_line(palette)
    header = if prompt == nil, do: header, else: header ++ [prompt]

    available = overlay_list_rows(assigns, length(header))
    compact? = Map.get(assigns, :mode) == :inline

    header ++ session_item_lines(palette.items, Map.get(palette, :index, 0), available, compact?)
  end

  defp session_item_lines([], _index, _available, _compact?) do
    [Dialog.line([Dialog.span("(no sessions)", "text-muted")])]
  end

  defp session_item_lines(items, index, available, compact?) do
    available = max(available, 1)
    visible = if compact?, do: available, else: max(div(available, 2), 1)
    start = list_window_start(index, length(items), visible)

    items
    |> Enum.with_index()
    |> Enum.slice(start, visible)
    |> Enum.flat_map(fn {item, i} ->
      selected? = i == index
      available? = Map.get(item, :available?, true)

      marker =
        cond do
          selected? and available? -> Dialog.span("› ", "text-accent bold")
          selected? -> Dialog.span("› ", "text-muted")
          true -> Dialog.span("  ", "text-muted")
        end

      id_class =
        cond do
          not available? -> "text-muted"
          selected? -> "bold text-primary"
          true -> "text-primary"
        end

      status_class =
        if available?,
          do: session_status_class(to_string(Map.get(item, :status, ""))),
          else: "text-muted"

      first =
        Dialog.line([
          marker,
          Dialog.span(String.pad_trailing(to_string(Map.get(item, :id, "")), 22), id_class),
          Dialog.span(" "),
          Dialog.span(
            String.pad_trailing(to_string(Map.get(item, :status, "")), 11),
            status_class
          ),
          Dialog.span(String.pad_trailing(to_string(Map.get(item, :age, "")), 8), "text-muted"),
          Dialog.span(to_string(Map.get(item, :size, "")), "text-muted")
        ])

      detail = Map.get(item, :detail)

      detail_line =
        cond do
          not available? ->
            Dialog.line([
              Dialog.span("    missing workspace root: ", "text-warning"),
              Dialog.span(
                Format.short_path(Map.get(item, :workspace_root), 32),
                "text-muted"
              )
            ])

          compact? or detail in [nil, ""] ->
            nil

          true ->
            Dialog.line([Dialog.span("    " <> detail, "text-muted")])
        end

      if detail_line == nil, do: [first], else: [first, detail_line]
    end)
  end

  defp session_picker_keybindings(palette) do
    case Map.get(palette, :op) do
      {:filter, _} ->
        [
          %{key: "type", label: "filter text"},
          %{key: "Enter", label: "apply"},
          %{key: "Esc", label: "clear"}
        ]

      {:search, _} ->
        [
          %{key: "type", label: "search text"},
          %{key: "Enter", label: "apply"},
          %{key: "Esc", label: "clear"}
        ]

      {:rename, _, _} ->
        [
          %{key: "type", label: "new id"},
          %{key: "Enter", label: "rename"},
          %{key: "Esc", label: "cancel"}
        ]

      {:prune, _} ->
        [
          %{key: "digits", label: "days"},
          %{key: "Enter", label: "continue"},
          %{key: "Esc", label: "cancel"}
        ]

      {:prune_size, _} ->
        [
          %{key: "digits", label: "MB"},
          %{key: "Enter", label: "continue"},
          %{key: "Esc", label: "cancel"}
        ]

      _ ->
        [
          %{key: "Enter", label: "resume"},
          %{key: "n", label: "new"},
          %{key: "a", label: "all/dir"},
          %{key: "/", label: "filter"},
          %{key: "s", label: "search"},
          %{key: "d", label: "delete"},
          %{key: "D", label: "delete all"},
          %{key: "r", label: "rename"},
          %{key: "e/E", label: "export"},
          %{key: "P", label: "prune age"},
          %{key: "S", label: "prune size"},
          %{key: "Esc", label: "close"}
        ]
    end
  end

  defp session_palette_title(palette) do
    scope = if Map.get(palette, :all?, false), do: "all workspaces", else: palette_scope(palette)
    filter = if palette.filter != "", do: " /#{palette.filter}", else: ""
    "Sessions (#{scope})#{filter}"
  end

  defp palette_scope(%{workspace_name: name}) when is_binary(name) and name != "", do: name

  defp palette_scope(%{workspace: root}) when is_binary(root) do
    Path.basename(root)
  end

  defp palette_scope(_), do: "workspace"

  defp open_palette(term, kind, title, items) do
    palette = %{
      kind: kind,
      title: title,
      items: items,
      all_items: items,
      index: 0,
      op: nil,
      filter: "",
      header_lines: []
    }

    term
    |> assign(palette: palette)
    |> focus_overlay()
  end

  defp open_command_popup(term) do
    popup = %{query: "", matches: Commands.filter("", term.assigns.command_keys), index: 0}

    term
    |> assign(composer: "", command_popup: popup)
    |> focus_overlay()
  end

  defp command_popup_input(term, %{"key" => key} = event) do
    popup = term.assigns.command_popup

    cond do
      key == "Escape" ->
        {:noreply, restore_command_text(term, popup)}

      key == "Enter" ->
        case Enum.at(popup.matches, popup.index) do
          nil ->
            {:noreply, restore_command_text(term, popup)}

          command ->
            term = assign(term, command_popup: nil, composer: "")

            case run_command(term, command, []) do
              {:stop, term} -> {:stop, term}
              term -> {:noreply, term}
            end
        end

      key == "ArrowUp" ->
        idx = max(popup.index - 1, 0)
        {:noreply, assign(term, command_popup: %{popup | index: idx})}

      key == "ArrowDown" ->
        last = max(length(popup.matches) - 1, 0)
        idx = min(popup.index + 1, last)
        {:noreply, assign(term, command_popup: %{popup | index: idx})}

      backspace_key?(key) ->
        query = String.slice(popup.query, 0..-2//1)

        popup = %{
          popup
          | query: query,
            matches: Commands.filter(query, term.assigns.command_keys),
            index: 0
        }

        {:noreply, assign(term, command_popup: popup)}

      true ->
        case printable_input(event) do
          nil ->
            {:noreply, term}

          text ->
            query = popup.query <> text

            popup = %{
              popup
              | query: query,
                matches: Commands.filter(query, term.assigns.command_keys),
                index: 0
            }

            {:noreply, assign(term, command_popup: popup)}
        end
    end
  end

  defp command_popup_input(term, _event), do: {:noreply, term}

  defp restore_command_text(term, popup) do
    term
    |> assign(composer: "/" <> popup.query, command_popup: nil)
    |> focus_composer()
  end

  defp palette_input(term, %{"key" => key} = event) do
    case term.assigns.palette do
      %{kind: :sessions} ->
        session_palette_input(term, event)

      %{kind: :workspace_create} ->
        workspace_create_input(term, event)

      %{kind: kind}
      when kind in [:projects, :workspaces, :transfer, :handoffs, :handoff_target] ->
        nav_palette_input(term, event)

      %{kind: kind}
      when kind in [:agents, :models, :model_providers, :subagents] ->
        filter_palette_input(term, event)

      _ ->
        palette_key(term, key)
    end
  end

  defp palette_input(term, _event), do: term

  defp filter_palette_input(term, %{"key" => key} = event) do
    palette = term.assigns.palette

    case Map.get(palette, :op) do
      {:filter, buf} ->
        cond do
          key == "Escape" ->
            if buf == "" do
              close_overlay(term)
            else
              assign(term,
                palette: %{
                  palette
                  | op: nil,
                    items: Map.get(palette, :all_items, palette.items),
                    index: 0
                }
              )
            end

          key in ["ArrowUp", "ArrowDown", "Enter"] ->
            palette_key(term, key)

          backspace_key?(key) ->
            next = String.slice(buf, 0..-2//1)
            apply_palette_filter(term, palette, next)

          true ->
            case printable_input(event) do
              nil -> term
              text -> apply_palette_filter(term, palette, buf <> text)
            end
        end

      _ ->
        cond do
          key == "Escape" ->
            close_overlay(term)

          key in ["ArrowUp", "ArrowDown", "Enter"] ->
            palette_key(term, key)

          key == "/" ->
            assign(term,
              palette: %{
                palette
                | op: {:filter, ""},
                  items: Map.get(palette, :all_items, palette.items),
                  index: 0
              }
            )

          true ->
            case printable_input(event) do
              nil -> term
              text -> apply_palette_filter(term, palette, text)
            end
        end
    end
  end

  defp filter_palette_input(term, _event), do: term

  defp apply_palette_filter(term, palette, buf) do
    all_items = Map.get(palette, :all_items, palette.items)
    items = filter_nav_items(all_items, buf)
    palette = %{palette | op: {:filter, buf}, items: items, index: 0}
    assign(term, palette: palette)
  end

  defp open_transfer_palette(term, operation) do
    state = current_state(term)
    workspace = state && State.workspace(state)
    project = workspace && workspace.project

    project =
      cond do
        is_binary(project) ->
          project

        is_binary(term.assigns.workspace) ->
          term.assigns.workspace |> String.split("@", parts: 2) |> List.first()

        true ->
          :all
      end

    title =
      case operation do
        :move -> "Move session to workspace"
        :fork -> "Fork session to workspace"
      end

    extra = %{current_root: term.assigns.workspace_root, operation: operation}
    open_nav_loading(term, :transfer, title, project, extra)
  end

  defp start_transfer(term, operation, entry, on_dirty) do
    parent = self()
    session_id = term.assigns.session_id
    resolver = workspace_context_resolver(term)

    term =
      term
      |> clear_transition_prompt()
      |> assign(palette: nil)
      |> focus_composer()

    run_ui_task(term, {:transfer, operation}, fn ->
      result = perform_transfer(resolver, session_id, operation, entry, on_dirty)
      send(parent, {:__transfer_done__, operation, entry, on_dirty, result})
    end)
  end

  defp perform_transfer(resolver, session_id, operation, entry, on_dirty) do
    with {:ok, resolved} <- resolver.(entry) do
      opts = [
        workspace: resolved.workspace,
        sandboxes: resolved.sandboxes,
        runtime_env: Map.get(resolved, :env, %{}),
        resolve_env: false,
        on_dirty: on_dirty
      ]

      case operation do
        :move -> Control.move_session(session_id, opts)
        :fork -> Control.fork_session(session_id, opts)
      end
    end
  end

  defp transition_prompt_input(term, %{"key" => key}) do
    cond do
      key in ["y", "Y"] ->
        %{operation: operation, entry: entry} = term.assigns.transition_prompt
        start_transfer(term, operation, entry, :allow)

      key == "Escape" ->
        close_overlay(term)

      true ->
        term
    end
  end

  defp transition_prompt_input(term, _event), do: term

  defp clear_transition_prompt(term) do
    term
    |> assign(transition_prompt: nil, overlay_lines: nil, overlay_title_override: nil)
    |> cancel_menu_timer()
  end

  defp prompt_dirty_transition(term, operation, entry, report) do
    lines =
      ["Dirty working tree in this workspace:", ""] ++
        Enum.map(report, fn item ->
          status =
            item[:status]
            |> List.wrap()
            |> Enum.join("; ")
            |> String.slice(0, 80)

          "  · #{item[:sandbox] || item[:repo] || "sandbox"}: #{status}"
        end) ++
        ["", "#{operation_label(operation)} leaves these changes in the old workspace."]

    term
    |> assign(
      overlay_lines: lines,
      overlay_title_override: "dirty working tree",
      transition_prompt: %{operation: operation, entry: entry}
    )
    |> focus_overlay()
  end

  defp show_transfer_error(term, operation, entry, result) do
    lines = transfer_error_lines(operation, entry, result)

    term
    |> assign(
      overlay_lines: lines,
      overlay_title_override: "#{operation_label(operation)} blocked",
      transition_prompt: nil
    )
    |> focus_overlay()
  end

  defp operation_label(:move), do: "Move"
  defp operation_label(:fork), do: "Fork"
  defp operation_label(:handoff), do: "Handoff"

  defp transfer_error_lines(operation, entry, {:error, reason}),
    do: transfer_error_lines(operation, entry, reason)

  defp transfer_error_lines(operation, _entry, {:conflict, :dirty, report}) do
    ["Dirty working tree still blocks #{String.downcase(operation_label(operation))}:"] ++
      Enum.map(report, fn item ->
        "  · #{item[:sandbox] || item[:repo] || "sandbox"} has uncommitted changes"
      end)
  end

  defp transfer_error_lines(_operation, entry, {:conflict, :workspace_shape_mismatch, diffs}) do
    target = entry.name || entry.root || "target"

    ["Workspace shape mismatch with #{target}:", ""] ++
      Enum.map(diffs, fn diff ->
        "  · #{diff[:name]}: #{shape_summary(diff[:source])} → #{shape_summary(diff[:target])}"
      end) ++ ["", "Pick a workspace with the same member shape in the same project."]
  end

  defp transfer_error_lines(operation, _entry, {:conflict, :different_project, info}) do
    [
      "#{operation_label(operation)} needs the same project:",
      "  source: #{info[:source] || "-"}",
      "  target: #{info[:target] || "-"}"
    ]
  end

  defp transfer_error_lines(operation, _entry, {:conflict, :unknown_project, _info}) do
    [
      "#{operation_label(operation)} needs workspace project metadata on both sides.",
      "Resolve the workspace from a Gitspace manifest first."
    ]
  end

  defp transfer_error_lines(operation, _entry, {:conflict, :unknown_workspace_shape, _info}) do
    [
      "#{operation_label(operation)} needs a known workspace shape on both sides.",
      "The target manifest is missing or incomplete; run `gitspace doctor reindex`."
    ]
  end

  defp transfer_error_lines(operation, _entry, {:conflict, :target_project_mismatch, info}) do
    [
      "#{operation_label(operation)} target project mismatch:",
      "  expected: #{info[:expected] || "-"}",
      "  actual: #{info[:actual] || "-"}"
    ]
  end

  defp transfer_error_lines(_operation, _entry, {:conflict, :sandbox_locked, conflicts}) do
    ["Target sandbox is locked by another writer:"] ++
      Enum.map(conflicts, fn item ->
        "  · #{item[:root] || item[:sandbox] || inspect(item)}"
      end)
  end

  defp transfer_error_lines(operation, _entry, :busy) do
    ["#{operation_label(operation)} needs a turn boundary — wait for the current turn to finish."]
  end

  defp transfer_error_lines(_operation, _entry, reason), do: [error_text(reason)]

  defp shape_summary(nil), do: "(missing)"

  defp shape_summary(map) when is_map(map) do
    [map[:repo_identity], map[:ownership], map[:role], map[:location]]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp shape_summary(other), do: inspect(other)

  defp open_handoff_palette(term) do
    artifacts = Control.handoff_list(source_session_id: term.assigns.session_id)

    items =
      [%{value: {:new}, label: "new handoff draft", detail: "create a draft from the template"}] ++
        Enum.map(artifacts, fn artifact ->
          %{
            value: {:artifact, artifact},
            label: "#{artifact.id} · #{artifact.status}",
            detail:
              "#{artifact.title} · -> #{artifact.target_project || "any project"}" <>
                if(artifact.delivered_session_id,
                  do: " · delivered #{artifact.delivered_session_id}",
                  else: ""
                )
          }
        end)

    palette = %{
      new_nav_palette(:handoffs, "Handoff", :all)
      | items: items,
        all_items: items,
        header_lines: [
          "#{length(artifacts)} artifact(s) · source session #{term.assigns.session_id}"
        ]
    }

    term |> assign(palette: palette) |> focus_overlay()
  end

  defp handoff_palette_selected(term, {:new}) do
    case Control.handoff_create(term.assigns.session_id) do
      {:ok, artifact} ->
        show_handoff_preview(assign(term, palette: nil), artifact)

      {:error, reason} ->
        term
        |> assign(palette: nil)
        |> append_entry(%{role: :info, text: "· handoff draft failed: #{error_text(reason)}"})
        |> focus_composer()
    end
  end

  defp handoff_palette_selected(term, {:artifact, artifact}) do
    show_handoff_preview(assign(term, palette: nil), artifact)
  end

  defp show_handoff_preview(term, artifact) do
    lines =
      [
        "id: #{artifact.id}",
        "status: #{artifact.status}",
        "source: #{artifact.source_workspace || "-"} (#{artifact.source_project || "-"})",
        "source session: #{artifact.source_session_id}",
        "target project: #{artifact.target_project || "any"}",
        "delivered session: #{artifact.delivered_session_id || "-"}",
        "title: #{artifact.title}",
        ""
      ] ++ String.split(to_string(artifact.content), "\n")

    term
    |> assign(
      overlay_lines: lines,
      overlay_title_override: "handoff #{artifact.id} · #{artifact.status}",
      handoff_artifact: artifact,
      transition_prompt: nil,
      palette: nil
    )
    |> focus_overlay()
  end

  defp handoff_preview_key(term, key) when key in ["e", "E"] do
    artifact = term.assigns.handoff_artifact

    term
    |> assign(
      overlay_lines: nil,
      overlay_title_override: nil,
      handoff_artifact: nil,
      handoff_editing: artifact.id,
      composer: artifact.content,
      palette: nil,
      note: nil
    )
    |> focus_composer()
  end

  defp handoff_preview_key(term, key) when key in ["r", "R"] do
    artifact = term.assigns.handoff_artifact

    case Control.handoff_review(artifact.id) do
      {:ok, reviewed} ->
        show_handoff_preview(term, reviewed)

      {:error, reason} ->
        term
        |> close_overlay()
        |> append_entry(%{role: :info, text: "· handoff review failed: #{error_text(reason)}"})
        |> focus_composer()
    end
  end

  defp handoff_preview_key(term, key) when key in ["d", "D"] do
    artifact = term.assigns.handoff_artifact
    project = if is_binary(artifact.target_project), do: artifact.target_project, else: :all

    extra = %{
      handoff_id: artifact.id,
      handoff_artifact: artifact,
      handoff_title: artifact.title
    }

    open_nav_loading(term, :handoff_target, "Deliver handoff to workspace", project, extra)
  end

  defp save_handoff_edit(term, id, content) do
    term = assign(term, handoff_editing: nil, composer: "")

    case Control.handoff_update(id, content: content) do
      {:ok, artifact} ->
        show_handoff_preview(term, artifact)

      {:error, reason} ->
        term
        |> append_entry(%{role: :info, text: "· handoff update failed: #{error_text(reason)}"})
        |> focus_composer()
    end
  end

  defp start_handoff_delivery(term, handoff_id, entry) do
    parent = self()
    test_mode? = term.assigns.test_mode?
    resolver = workspace_context_resolver(term)

    term =
      term
      |> assign(palette: nil)
      |> focus_composer()

    run_ui_task(term, :handoff_deliver, fn ->
      result = perform_handoff_delivery(resolver, handoff_id, entry, test_mode?)
      send(parent, {:__handoff_delivered__, handoff_id, entry, result})
    end)
  end

  defp perform_handoff_delivery(resolver, handoff_id, entry, test_mode?) do
    with {:ok, resolved} <- resolver.(entry) do
      Control.handoff_deliver(handoff_id,
        workspace: resolved.workspace,
        sandboxes: resolved.sandboxes,
        runtime_env: Map.get(resolved, :env, %{}),
        resolve_env: false,
        test_mode: test_mode?,
        interactive: true
      )
    end
  end

  defp nav_palette_input(term, %{"key" => key} = event) do
    palette = term.assigns.palette

    cond do
      Map.get(palette, :loading?, false) and key != "Escape" ->
        term

      Map.get(palette, :op) != nil ->
        nav_palette_filter_input(term, palette, event)

      true ->
        cond do
          key == "Escape" ->
            close_overlay(term)

          key in ["ArrowUp", "ArrowDown", "Enter"] ->
            palette_key(term, key)

          key == "/" ->
            palette = %{palette | op: {:filter, ""}, filter: "", index: 0}
            assign(term, palette: palette)

          key == "n" and palette.kind == :workspaces ->
            case Enum.at(palette.items, Map.get(palette, :index, 0)) do
              %{value: %Workspace.Inventory.Entry{} = entry} ->
                start_new_session_in_workspace(term, entry)

              _ ->
                term
            end

          key == "c" and palette.kind == :projects ->
            case Enum.at(palette.items, Map.get(palette, :index, 0)) do
              %{value: project} when is_binary(project) ->
                open_workspace_create(term, preset_project: project)

              _ ->
                term
            end

          key == "c" and palette.kind == :workspaces ->
            project =
              case Enum.at(palette.items, Map.get(palette, :index, 0)) do
                %{value: %Workspace.Inventory.Entry{project: project}}
                when is_binary(project) and project != "" ->
                  project

                _ ->
                  palette.project
              end

            if is_binary(project) and project != "" do
              open_workspace_create(term, preset_project: project)
            else
              term
            end

          true ->
            term
        end
    end
  end

  defp nav_palette_filter_input(term, palette, %{"key" => key} = event) do
    case palette.op do
      {:filter, buf} ->
        cond do
          key == "Escape" ->
            palette = %{palette | op: nil, filter: "", items: palette.all_items, index: 0}
            assign(term, palette: palette)

          key == "Enter" ->
            assign(term, palette: %{palette | op: nil})

          backspace_key?(key) ->
            next = String.slice(buf, 0..-2//1)
            nav_apply_filter(term, palette, next)

          true ->
            case printable_input(event) do
              nil -> term
              text -> nav_apply_filter(term, palette, buf <> text)
            end
        end

      _ ->
        assign(term, palette: %{palette | op: nil})
    end
  end

  defp nav_palette_filter_input(term, _palette, _event), do: term

  defp nav_apply_filter(term, palette, buf) do
    items = filter_nav_items(palette.all_items, buf)
    palette = %{palette | op: {:filter, buf}, filter: buf, items: items, index: 0}
    assign(term, palette: palette)
  end

  defp session_palette_input(term, event) do
    palette = term.assigns.palette

    if palette.op != nil do
      session_palette_op_input(term, palette, event)
    else
      session_palette_command_input(term, palette, event)
    end
  end

  defp session_palette_command_input(term, palette, %{"key" => key} = event) do
    cond do
      key == "ArrowUp" ->
        idx = max(Map.get(palette, :index, 0) - 1, 0)
        assign(term, palette: %{palette | index: idx})

      key == "ArrowDown" ->
        last = max(length(palette.items) - 1, 0)
        idx = min(Map.get(palette, :index, 0) + 1, last)
        assign(term, palette: %{palette | index: idx})

      key == "Escape" ->
        if Map.get(term.assigns, :startup_picker?, false) do
          {:stop, term}
        else
          close_overlay(term)
        end

      key == "Enter" ->
        case Enum.at(palette.items, Map.get(palette, :index, 0)) do
          nil ->
            term

          %{value: value, available?: false} = item ->
            root = to_string(Map.get(item, :workspace_root) || "-")

            note =
              "· session #{value} is unavailable: missing workspace root (#{root}) — d deletes it"

            term
            |> assign(note: note)
            |> append_entry(%{role: :info, text: note})

          %{value: value} ->
            term = assign(term, palette: nil)
            palette_selected(term, :sessions, value)
        end

      key == "/" ->
        assign(term, palette: %{palette | op: {:filter, ""}, index: 0})

      key == "s" ->
        palette = %{palette | op: {:search, ""}, search: "", index: 0}
        reload_session_palette(assign(term, palette: palette), palette)

      key == "a" ->
        palette = %{palette | all?: not Map.get(palette, :all?, false), index: 0}
        reload_session_palette(assign(term, palette: palette), palette)

      key == "n" ->
        case Map.get(palette, :target_workspace) do
          %Workspace.Inventory.Entry{} = entry ->
            start_new_session_in_workspace(
              term,
              entry,
              Map.get(palette, :target_context)
            )

          _ ->
            term = term |> assign(palette: nil) |> focus_composer()
            start_new_session(term)
        end

      key == "q" ->
        {:stop, term}

      key == "e" and Map.get(event, "shiftKey") in [true, "true"] ->
        session_palette_export(term, palette, "json")

      key == "e" ->
        session_palette_export(term, palette, "md")

      key == "E" ->
        session_palette_export(term, palette, "json")

      key == "d" ->
        case selected_session(palette) do
          nil ->
            term

          s ->
            open_confirm(term,
              title: "Delete session?",
              message: "Delete session #{s.id}?",
              details: session_confirm_details(palette, [s.id]),
              confirm_label: "delete",
              action: {:session_delete, s.id}
            )
        end

      key == "D" ->
        active = term.assigns.session_id
        ids = palette.items |> Enum.map(& &1.value) |> Enum.reject(&(&1 == active))

        if ids == [] do
          term
        else
          open_confirm(term,
            title: "Delete sessions?",
            message: "Delete #{length(ids)} visible session(s)?",
            details: session_confirm_details(palette, ids),
            confirm_label: "delete all",
            action: {:sessions_delete_many, ids}
          )
        end

      key == "r" ->
        case selected_session(palette) do
          nil -> term
          s -> assign(term, palette: %{palette | op: {:rename, s.id, ""}})
        end

      key == "P" ->
        assign(term, palette: %{palette | op: {:prune, ""}})

      key == "S" ->
        assign(term, palette: %{palette | op: {:prune_size, ""}})

      true ->
        term
    end
  end

  defp session_palette_command_input(term, _palette, _event), do: term

  defp session_palette_op_input(term, palette, %{"key" => key} = event) do
    case palette.op do
      {:filter, buf} ->
        cond do
          key == "Escape" ->
            palette = %{palette | op: nil, filter: "", index: 0}
            reload_session_palette(assign(term, palette: palette), palette)

          key == "Enter" ->
            assign(term, palette: %{palette | op: nil})

          backspace_key?(key) ->
            next = String.slice(buf, 0..-2//1)

            palette = %{palette | op: {:filter, next}, filter: next, index: 0}
            reload_session_palette(assign(term, palette: palette), palette)

          true ->
            case printable_input(event) do
              nil ->
                term

              text ->
                next = buf <> text
                palette = %{palette | op: {:filter, next}, filter: next, index: 0}
                reload_session_palette(assign(term, palette: palette), palette)
            end
        end

      {:search, buf} ->
        cond do
          key == "Escape" ->
            palette = %{palette | op: nil, search: nil, index: 0}
            reload_session_palette(assign(term, palette: palette), palette)

          key == "Enter" ->
            assign(term, palette: %{palette | op: nil})

          backspace_key?(key) ->
            next = String.slice(buf, 0..-2//1)
            palette = %{palette | op: {:search, next}, search: next, index: 0}
            reload_session_palette(assign(term, palette: palette), palette)

          true ->
            case printable_input(event) do
              nil ->
                term

              text ->
                next = buf <> text
                palette = %{palette | op: {:search, next}, search: next, index: 0}
                reload_session_palette(assign(term, palette: palette), palette)
            end
        end

      {:rename, id, buf} ->
        cond do
          key == "Escape" ->
            assign(term, palette: %{palette | op: nil})

          key == "Enter" ->
            commit_session_rename(term, palette, id, buf)

          backspace_key?(key) ->
            assign(term, palette: %{palette | op: {:rename, id, String.slice(buf, 0..-2//1)}})

          true ->
            case printable_input(event) do
              nil -> term
              text -> assign(term, palette: %{palette | op: {:rename, id, buf <> text}})
            end
        end

      {:prune, buf} ->
        cond do
          key == "Escape" ->
            assign(term, palette: %{palette | op: nil})

          key == "Enter" ->
            finish_prune(term, palette, buf, :age)

          backspace_key?(key) ->
            assign(term, palette: %{palette | op: {:prune, String.slice(buf, 0..-2//1)}})

          digit_key?(key) ->
            assign(term, palette: %{palette | op: {:prune, buf <> key}})

          true ->
            term
        end

      {:prune_size, buf} ->
        cond do
          key == "Escape" ->
            assign(term, palette: %{palette | op: nil})

          key == "Enter" ->
            finish_prune(term, palette, buf, :size)

          backspace_key?(key) ->
            assign(term, palette: %{palette | op: {:prune_size, String.slice(buf, 0..-2//1)}})

          digit_key?(key) ->
            assign(term, palette: %{palette | op: {:prune_size, buf <> key}})

          true ->
            term
        end
    end
  end

  defp session_palette_op_input(term, _palette, _event), do: term

  defp selected_session(palette) do
    case Enum.at(palette.items, Map.get(palette, :index, 0)) do
      %{value: id} -> %{id: id}
      _ -> nil
    end
  end

  defp session_confirm_details(palette, ids) do
    items = Map.new(palette.items, &{&1.value, &1})

    lines =
      ids
      |> Enum.take(5)
      |> Enum.map(fn id ->
        case Map.get(items, id) do
          %{label: label, detail: detail} when is_binary(detail) and detail != "" ->
            "#{label}  ·  #{detail}"

          %{label: label} ->
            label

          _ ->
            to_string(id)
        end
      end)

    case length(ids) - 5 do
      more when more > 0 -> lines ++ ["… and #{more} more"]
      _ -> lines
    end
  end

  defp backspace_key?(key), do: key in ["Backspace", "\x7f", "\b", "Delete"]

  defp commit_session_rename(term, palette, id, buf) do
    new_id = String.trim(buf)

    cond do
      new_id == "" ->
        term
        |> assign(palette: %{palette | op: nil})
        |> append_entry(%{role: :info, text: "· rename failed: invalid name"})

      id == term.assigns.session_id ->
        term
        |> assign(palette: %{palette | op: nil})
        |> append_entry(%{role: :info, text: "· cannot rename the active session"})

      match?({:ok, _}, Session.state(id)) ->
        term
        |> assign(palette: %{palette | op: nil})
        |> append_entry(%{role: :info, text: "· cannot rename a running session"})

      true ->
        parent = self()

        term
        |> assign(palette: %{palette | op: nil})
        |> run_ui_task(:rename, fn ->
          result =
            cond do
              match?({:ok, _}, Session.state(id)) -> {:error, :running}
              true -> Store.rename(id, new_id)
            end

          send(parent, {:__session_renamed__, id, result})
        end)
    end
  end

  defp confirm_session_delete(term, palette, id) do
    if id == term.assigns.session_id do
      term
      |> assign(palette: %{palette | op: nil})
      |> append_entry(%{role: :info, text: "· cannot delete the active session"})
    else
      parent = self()
      palette = %{palette | op: nil, index: 0}

      term
      |> assign(palette: palette)
      |> run_ui_task(:delete, fn ->
        Session.stop(id)
        result = Store.delete(id)
        send(parent, {:__session_deleted__, id, result})
      end)
    end
  end

  defp reopen_session_palette(term) do
    root = term.assigns.workspace_root || File.cwd!()
    palette = new_session_palette(root, term.assigns.mode == :inline)

    term
    |> assign(palette: palette)
    |> reload_session_palette(palette)
    |> focus_overlay()
  end

  defp digit_key?(key) when is_binary(key) do
    String.length(key) == 1 and key in ~w(0 1 2 3 4 5 6 7 8 9)
  end

  defp digit_key?(_key), do: false

  defp prune_candidates(term, palette, days) do
    cutoff = DateTime.add(DateTime.utc_now(), -days * 86_400)

    palette
    |> session_palette_filtered()
    |> Enum.filter(&(DateTime.compare(Map.get(&1, :saved_at), cutoff) == :lt))
    |> Enum.map(& &1.id)
    |> Enum.reject(&(&1 == term.assigns.session_id))
  end

  defp size_prune_candidates(term, palette, max_bytes) do
    palette
    |> session_palette_filtered()
    |> Enum.filter(&(Map.get(&1, :size, 0) > max_bytes))
    |> Enum.sort_by(&Map.get(&1, :size, 0), :desc)
    |> Enum.map(& &1.id)
    |> Enum.reject(&(&1 == term.assigns.session_id))
  end

  defp finish_prune(term, palette, buf, kind) do
    parsed = Integer.parse(String.trim(buf))

    case {kind, parsed} do
      {:age, {days, ""}} when days > 0 ->
        ids = prune_candidates(term, palette, days)

        if ids == [] do
          term
          |> assign(palette: %{palette | op: nil})
          |> append_entry(%{role: :info, text: "· nothing older than #{days}d"})
        else
          term
          |> assign(palette: %{palette | op: nil})
          |> open_confirm(
            title: "Prune sessions?",
            message: "Delete #{length(ids)} session(s) older than #{days}d?",
            details: session_confirm_details(palette, ids),
            confirm_label: "prune",
            action: {:sessions_prune, ids, "older than #{days}d"}
          )
        end

      {:size, {mb, ""}} when mb > 0 ->
        max_bytes = mb * 1024 * 1024
        ids = size_prune_candidates(term, palette, max_bytes)

        if ids == [] do
          term
          |> assign(palette: %{palette | op: nil})
          |> append_entry(%{role: :info, text: "· nothing larger than #{mb} MB"})
        else
          term
          |> assign(palette: %{palette | op: nil})
          |> open_confirm(
            title: "Prune sessions?",
            message: "Delete #{length(ids)} session(s) larger than #{mb} MB?",
            details: session_confirm_details(palette, ids),
            confirm_label: "prune",
            action: {:sessions_prune, ids, "larger than #{mb} MB"}
          )
        end

      _ ->
        assign(term, palette: %{palette | op: nil})
    end
  end

  defp confirm_session_delete_many(term, palette, ids) do
    parent = self()
    active_id = term.assigns.session_id
    palette = %{palette | op: nil, index: 0}

    term
    |> assign(palette: palette)
    |> run_ui_task(:delete_many, fn ->
      {deleted, failed} = delete_sessions(ids, active_id)
      send(parent, {:__sessions_deleted__, deleted, failed})
    end)
  end

  defp confirm_session_prune(term, palette, ids, _why) do
    parent = self()
    active_id = term.assigns.session_id
    palette = %{palette | op: nil, index: 0}

    term
    |> assign(palette: palette)
    |> run_ui_task(:prune, fn ->
      {deleted, failed} = delete_sessions(ids, active_id)
      send(parent, {:__sessions_pruned__, deleted, failed})
    end)
  end

  defp delete_sessions(ids, active_id) do
    ids
    |> Enum.reject(&(&1 == active_id))
    |> Enum.reduce({0, 0}, fn id, {deleted, failed} ->
      Session.stop(id)

      try do
        :ok = Store.delete(id)
        {deleted + 1, failed}
      rescue
        _error -> {deleted, failed + 1}
      catch
        _kind, _reason -> {deleted, failed + 1}
      end
    end)
  end

  defp session_palette_export(term, palette, format) do
    case selected_session(palette) do
      nil ->
        term

      %{id: id} ->
        parent = self()
        palette = Map.put(palette, :op, nil)

        term
        |> assign(palette: palette)
        |> run_ui_task({:export, id}, fn ->
          root = session_palette_root(id, palette)
          result = write_export(id, format, root)
          send(parent, {:__export_done__, id, result})
        end)
    end
  end

  defp session_palette_root(id, palette) do
    sessions =
      if Map.get(palette, :all?, false),
        do: Store.list(),
        else: Store.list_in(Map.get(palette, :workspace))

    case Enum.find(sessions, &(&1.id == id)) do
      %{workspace_root: root} when is_binary(root) and root != "" -> root
      _ -> nil
    end
  end

  defp palette_key(term, "ArrowUp") do
    idx = max(Map.get(term.assigns.palette, :index, 0) - 1, 0)
    assign(term, palette: Map.put(term.assigns.palette, :index, idx))
  end

  defp palette_key(term, "ArrowDown") do
    palette = term.assigns.palette
    last = max(length(palette.items) - 1, 0)
    idx = min(Map.get(palette, :index, 0) + 1, last)
    assign(term, palette: Map.put(palette, :index, idx))
  end

  defp palette_key(term, "Escape"), do: close_overlay(term)

  defp palette_key(term, "Enter") do
    palette = term.assigns.palette

    case Enum.at(palette.items, Map.get(palette, :index, 0)) do
      nil ->
        close_overlay(term)

      %{value: value} ->
        term = assign(term, palette: nil, palette_selection_context: palette)
        palette_selected(term, palette.kind, value)
    end
  end

  defp palette_key(term, _key), do: term

  defp palette_selected(term, :agents, name), do: set_agent(term, name)

  defp palette_selected(term, :model_providers, provider),
    do: open_model_palette_for_provider(term, provider)

  defp palette_selected(term, :models, model), do: set_model(term, model)
  defp palette_selected(term, :sessions, id), do: switch_session(term, id)
  defp palette_selected(term, :projects, project), do: open_workspace_palette(term, project)

  defp palette_selected(term, :workspaces, %Workspace.Inventory.Entry{root: root} = entry)
       when is_binary(root) and root != "" do
    open_workspace_sessions(term, entry)
  end

  defp palette_selected(term, :workspaces, %Workspace.Inventory.Entry{} = entry),
    do: missing_workspace_root(term, entry)

  defp palette_selected(
         term,
         :transfer,
         %Workspace.Inventory.Entry{root: root} = entry
       )
       when is_binary(root) and root != "" do
    palette = term.assigns.palette_selection_context || %{operation: :fork}
    start_transfer(term, palette.operation, entry, :refuse)
  end

  defp palette_selected(term, :transfer, %Workspace.Inventory.Entry{} = entry),
    do: missing_workspace_root(term, entry)

  defp palette_selected(term, :handoff_target, %Workspace.Inventory.Entry{root: root} = entry)
       when is_binary(root) and root != "" do
    palette = term.assigns.palette_selection_context
    start_handoff_delivery(term, palette.handoff_id, entry)
  end

  defp palette_selected(term, :handoff_target, %Workspace.Inventory.Entry{} = entry),
    do: missing_workspace_root(term, entry)

  defp palette_selected(term, :handoffs, value), do: handoff_palette_selected(term, value)

  defp palette_selected(term, :subagents, {:tab, id}), do: open_subagent_tab(term, id)
  defp palette_selected(term, _kind, _value), do: focus_composer(term)

  defp open_subagent_tab(term, nil) do
    tabs = Tabs.open(term.assigns.tabs, nil)

    term
    |> assign(tabs: tabs)
    |> append_entry(%{role: :info, text: "· view: primary"})
    |> focus_composer()
  end

  defp open_subagent_tab(term, id) do
    tabs = Tabs.open(term.assigns.tabs, id)

    term
    |> assign(tabs: tabs)
    |> append_active_child_transcript()
    |> append_entry(%{role: :info, text: "· view: #{subagent_label(tabs, id)}"})
    |> focus_composer()
  end

  defp append_child_growth_if_active(term, child_id) do
    if term.assigns.tabs.active == child_id do
      append_active_child_transcript(term)
    else
      term
    end
  end

  defp append_active_child_transcript(%{assigns: %{mode: :inline}} = term) do
    if is_pid(Map.get(term, :server)) do
      case Tabs.active_child(term.assigns.tabs) do
        nil ->
          term

        {id, child} ->
          entries = Enum.map(child.transcript, &child_entry/1)
          emitted = Map.get(term.assigns.child_emitted, id, 0)
          fresh = Enum.drop(entries, emitted)

          term =
            Enum.reduce(fresh, term, fn entry, acc ->
              Breeze.View.append_scrollback(acc, Transcript.format_for_scrollback(entry))
            end)

          assign(term,
            child_emitted: Map.put(term.assigns.child_emitted, id, emitted + length(fresh))
          )
      end
    else
      term
    end
  end

  defp append_active_child_transcript(term), do: term

  defp active_child_panel_entries(tabs) do
    case Tabs.active_child(tabs) do
      {_id, child} ->
        child
        |> Display.child_entries()
        |> Enum.map(&child_entry/1)

      nil ->
        []
    end
  end

  # A child transcript entry is a Display entry; Transcript owns the shape.
  defp child_entry(entry), do: Transcript.from_display(entry)

  defp subagent_label(tabs, id) do
    case Map.get(tabs.subagents, id) do
      nil -> id
      child -> "#{child.agent} · #{child.model}#{if child.finished?, do: " (finished)", else: ""}"
    end
  end

  defp active_view_label(assigns) do
    case Tabs.active_child(assigns.tabs) do
      nil -> "primary"
      {_id, child} -> child.agent || "subagent"
    end
  end

  defp set_agent(term, name) do
    case Session.set_agent(term.assigns.session_id, name) do
      {:ok, state} ->
        term
        |> assign(
          agent: agent_name(Map.get(state, :agent)),
          active_agent: agent_name(Map.get(state, :agent)),
          palette: nil
        )
        |> append_entry(%{role: :info, text: "· agent → #{name}"})
        |> focus_composer()

      {:error, reason} ->
        term
        |> assign(palette: nil)
        |> append_entry(%{role: :info, text: "· agent switch failed: #{inspect(reason)}"})
        |> focus_composer()
    end
  end

  defp set_model(term, model) do
    case Session.set_model(term.assigns.session_id, model) do
      :ok ->
        term
        |> assign(model: model, palette: nil)
        |> append_entry(%{role: :info, text: "· model → #{model}"})
        |> focus_composer()

      {:error, reason} ->
        term
        |> assign(palette: nil)
        |> append_entry(%{role: :info, text: "· model switch failed: #{inspect(reason)}"})
        |> focus_composer()
    end
  end

  defp export_session(term, format) do
    id = term.assigns.session_id
    root = term.assigns.workspace_root
    parent = self()

    term
    |> run_ui_task({:export, id}, fn ->
      result = write_export(id, format, root)
      send(parent, {:__export_done__, id, result})
    end)
    |> focus_composer()
  end

  defp write_export(id, format, workspace_root) do
    fmt = if format in ["json", :json], do: :json, else: :markdown

    with {:ok, data} <- Export.data(id) do
      {ext, body} =
        case fmt do
          :json -> {"json", Export.to_json(data) <> "\n"}
          :markdown -> {"md", Export.to_markdown(data)}
        end

      dir =
        if is_binary(workspace_root) and File.dir?(workspace_root),
          do: workspace_root,
          else: Config.state_dir()

      path = Path.join(dir, "#{id}.#{ext}")

      case File.write(path, body) do
        :ok -> {:ok, path}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp start_new_session(%{assigns: %{startup_picker?: true}} = term) do
    parent = self()
    opts = Map.get(term.assigns, :picker_opts) || []
    test_mode? = term.assigns.test_mode?

    term
    |> assign(palette: nil)
    |> run_ui_task(:new_session, fn ->
      result = start_session_result(Keyword.delete(opts, :session_id), test_mode?)
      send(parent, {:__new_session_started__, result})
    end)
  end

  defp start_new_session(term) do
    parent = self()

    current_id = term.assigns.session_id
    workspace_root = term.assigns.workspace_root
    model = term.assigns.model
    agent = term.assigns.agent
    test_mode? = term.assigns.test_mode?

    run_ui_task(term, :new_session, fn ->
      result =
        start_new_session_result(current_id, workspace_root, model, agent, test_mode?)

      send(parent, {:__new_session_started__, result})
    end)
  end

  defp start_new_session_in_workspace(term, entry, resolved_context \\ nil)

  defp start_new_session_in_workspace(
         term,
         %Workspace.Inventory.Entry{root: root} = entry,
         resolved_context
       )
       when is_binary(root) and root != "" do
    parent = self()
    test_mode? = term.assigns.test_mode?
    model = term.assigns.model
    agent = term.assigns.agent
    resolver = workspace_context_resolver(term)

    term
    |> assign(palette: nil)
    |> focus_composer()
    |> run_ui_task(:new_session, fn ->
      result =
        start_session_in_workspace(
          resolver,
          entry,
          model,
          agent,
          test_mode?,
          resolved_context
        )

      send(parent, {:__new_session_started__, result})
    end)
  end

  defp start_new_session_in_workspace(term, %Workspace.Inventory.Entry{} = entry, _resolved),
    do: missing_workspace_root(term, entry)

  defp missing_workspace_root(term, %Workspace.Inventory.Entry{} = entry) do
    label = entry.name || entry.root || "workspace"

    term
    |> assign(palette: nil)
    |> append_entry(%{role: :info, text: "· workspace #{label} has no root path"})
    |> focus_composer()
  end

  defp start_session_in_workspace(
         resolver,
         entry,
         model,
         agent,
         test_mode?,
         resolved_context
       ) do
    with {:ok, resolved} <- resolve_session_context(resolver, entry, resolved_context) do
      opts =
        [
          agent: agent,
          interactive: true,
          test_mode: test_mode?
        ]
        |> then(fn opts ->
          if is_binary(model), do: Keyword.put(opts, :model, model), else: opts
        end)

      case Control.create_session(resolved, opts) do
        {:ok, state} -> {:ok, state}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp resolve_session_context(
         _resolver,
         _entry,
         %{workspace: %Workspace{}, sandboxes: [_ | _]} = resolved
       ),
       do: {:ok, resolved}

  defp resolve_session_context(resolver, entry, _resolved_context), do: resolver.(entry)

  defp start_new_session_result(current_id, workspace_root, model_fallback, agent, test_mode?) do
    case Session.state(current_id) do
      {:ok, state} ->
        workspace =
          State.workspace(state) ||
            Workspace.from_root(workspace_root || File.cwd!())

        sandboxes = State.sandboxes(state)
        model = model_fallback || Map.get(state, :model)
        new_id = Session.new_id()

        session_opts = [
          id: new_id,
          workspace: workspace,
          sandboxes: sandboxes,
          runtime_env: CodingAgent.Core.Workspace.Environment.runtime_env(state.id),
          model: model,
          agent: agent,
          interactive: true,
          test_mode: test_mode?
        ]

        case Session.Supervisor.start_session(session_opts) do
          {:ok, _pid} ->
            case Session.state(new_id) do
              {:ok, new_state} -> {:ok, new_state}
              {:error, _reason} -> {:error, :state_failed}
            end

          {:error, reason} ->
            {:error, reason}
        end

      {:error, _reason} ->
        {:error, :current_state_unavailable}
    end
  end

  defp switch_session(term, id) do
    if id == term.assigns.session_id do
      focus_composer(term)
    else
      parent = self()
      test_mode? = term.assigns.test_mode?

      term
      |> run_ui_task(:switch_session, fn ->
        result = ensure_live_session(id, test_mode?)
        send(parent, {:__session_switched__, id, result})
      end)
      |> append_entry(%{role: :info, text: "· loading session #{id}…"})
      |> focus_composer()
    end
  end

  defp ensure_live_session(id, test_mode?) do
    Control.attach(id, interactive: true, test_mode: test_mode?)
  end

  defp switch_to_session(term, state, note) do
    old_id = term.assigns.session_id

    if is_binary(old_id) and old_id != "" and old_id != state.id do
      Session.unsubscribe(old_id)
      unsubscribe_child_tabs(term.assigns.tabs)
    end

    Session.subscribe(state.id)
    term = term |> cancel_spin_timer() |> cancel_stream_render()

    term =
      assign(term, %{
        session_id: state.id,
        tabs: Tabs.new(),
        child_emitted: %{},
        title: Map.get(state, :title) || workspace_name(state),
        workspace: workspace_name(state),
        workspace_root: workspace_root(state),
        workspace_kind: workspace_kind(state),
        workspace_project: workspace_project(state),
        workspace_topic: workspace_topic(state),
        sandbox_label: active_sandbox_label(state),
        sandboxes: sandbox_summaries(state),
        model: Map.get(state, :model),
        agent: agent_name(Map.get(state, :agent)),
        active_agent: agent_name(Map.get(state, :agent)),
        status: Map.get(state, :status, :idle),
        stream: "",
        reasoning: "",
        active_tool: nil,
        todos: Map.get(state, :todos, []),
        usage: Usage.from_map(Map.get(state, :usage)),
        timing: Timing.restore(Map.get(state, :timing)),
        session_effort: Map.get(state, :reasoning_effort),
        compaction_window: Map.get(state, :context_window, 0),
        compaction_soft: Map.get(state, :compaction_soft_limit, 0),
        compaction_hard: Map.get(state, :compaction_hard_limit, 0),
        context_window_source: Map.get(state, :context_window_source),
        trailer_bytes: 0,
        provider_down?: false,
        pending: Map.get(state, :pending_tool_calls, []),
        budget_prompt: budget_prompt(state),
        doom_prompt: doom_prompt(state),
        question_prompt: question_prompt(state),
        question_state: initial_question_state(question_prompt(state)),
        palette: nil,
        file_popup: nil,
        command_popup: nil,
        overlay_lines: nil,
        overlay_title_override: nil,
        overlay_copy: nil,
        menu_pending?: false,
        menu_timer: nil,
        menu_popup: nil,
        note: nil,
        transition_prompt: nil,
        handoff_artifact: nil,
        handoff_editing: nil,
        review: nil,
        confirm: nil,
        history: recall_from_state(state),
        history_index: nil,
        history_draft: nil,
        startup_picker?: false,
        picker_opts: nil,
        last_activity_at: nil,
        tool_started_at: nil,
        spin_frame: 0,
        spin_timer: nil,
        stream_render_timer: nil,
        entry_cache_refresh_timer: nil,
        composer: ""
      })

    term = seed_history_after_switch(term, state.id)

    term =
      if is_binary(note) and note != "" do
        append_entry(term, %{role: :info, text: note})
      else
        term
      end
      |> focus_composer()
      |> ensure_spin_timer()

    maybe_check_provider_health(term)
  end

  defp unsubscribe_child_tabs(%Tabs{subagents: subs}) do
    Enum.each(Map.keys(subs), &Session.unsubscribe/1)
  end

  defp seed_history_after_switch(%{assigns: %{mode: :panel}} = term, session_id) do
    entries =
      session_id
      |> Store.display()
      |> Enum.map(&seed_display_entry(&1, term))
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&cache_entry_markdown(&1, term))

    assign(term, entries: entries)
  end

  defp seed_history_after_switch(%{assigns: %{mode: :inline}} = term, session_id) do
    if is_pid(Map.get(term, :server)) do
      Enum.reduce(Store.display(session_id), term, fn row, acc ->
        case seed_display_entry(row, term) do
          nil -> acc
          entry -> Breeze.View.append_scrollback(acc, Transcript.format_for_scrollback(entry))
        end
      end)
    else
      term
    end
  end

  defp clear_transient_overlays(term) do
    if term.assigns.file_popup != nil, do: cancel_file_fetch(term.assigns.file_popup)
    term = cancel_menu_timer(term)

    assign(term,
      file_popup: nil,
      command_popup: nil,
      palette: nil,
      review: nil,
      confirm: nil,
      menu_pending?: false,
      menu_popup: nil,
      note: nil,
      overlay_lines: nil,
      overlay_scroll: 0,
      overlay_title_override: nil,
      overlay_copy: nil,
      transition_prompt: nil
    )
  end

  defp close_overlay(term) do
    term = cancel_menu_timer(term)

    term
    |> assign(
      palette: nil,
      review: nil,
      confirm: nil,
      command_popup: nil,
      menu_pending?: false,
      menu_popup: nil,
      note: nil,
      overlay_lines: nil,
      overlay_scroll: 0,
      overlay_title_override: nil,
      overlay_copy: nil,
      transition_prompt: nil,
      handoff_artifact: nil
    )
    |> focus_composer()
  end

  defp scroll_text_overlay(term, key) do
    total = length(term.assigns.overlay_lines || [])
    visible = text_overlay_visible_rows(term.assigns)
    scroll = Map.get(term.assigns, :overlay_scroll, 0) || 0

    next =
      case key do
        "ArrowUp" -> scroll - 1
        "ArrowDown" -> scroll + 1
        "PageUp" -> scroll - visible
        "PageDown" -> scroll + visible
        "Home" -> 0
        "End" -> total
      end

    # The renderer clamps to the real body height for the current terminal;
    # keeping this bound loose avoids under-scrolling when the input
    # assign's terminal size differs from the rendered frame.
    assign(term, overlay_scroll: next |> max(0) |> min(max(total, 1)))
  end

  defp text_overlay_visible_rows(assigns) do
    case Map.get(assigns, :mode) do
      :panel ->
        hint_rows =
          if fit_overlay_text(overlay_hint(assigns), assigns) == "", do: 0, else: 1

        footer_rows = length(overlay_footer_rows(assigns))

        max(
          panel_transcript_height(assigns) - 5 - hint_rows - footer_rows,
          1
        )

      _ ->
        max(7 - length(overlay_footer_rows(assigns)), 1)
    end
  end

  defp toggle_tool_output(term) do
    expanded? = not Map.get(term.assigns, :tool_output_expanded?, false)

    note =
      if expanded?,
        do: "· tool output: expanded",
        else: "· tool output: compact (use /tools or Ctrl-T to expand)"

    term
    |> assign(tool_output_expanded?: expanded?, note: note)
    |> refresh_entry_caches()
    |> focus_composer()
  end

  defp keymap_input(term, event) do
    action = ComposerImplicit.resolve_action(event, term.assigns.keymap)

    if action in [
         :toggle_tool_output,
         :switch_agent,
         :history_prev,
         :history_next,
         :scroll_up,
         :scroll_down,
         :scroll_line_up,
         :scroll_line_down,
         :scroll_top,
         :scroll_bottom,
         :interrupt,
         :abort,
         :menu
       ] do
      run_key_action(term, action)
    else
      {:noreply, composer_fallback_input(term, action, event)}
    end
  end

  # Defensive fallback: when the composer implicit is not the focused
  # Breeze implicit (for example a modal was cleared but Breeze still
  # routed input through the view), printable/editing keys would otherwise
  # be consumed by `keymap_input` and vanish. Apply the first key to the
  # composer and restore composer focus so the implicit takes over again
  # on the next render. Modal overlays keep owning their own keys.
  defp composer_fallback_input(term, action, event) do
    cond do
      term.assigns.overlay_lines != nil or term.assigns.handoff_artifact != nil or
          term.assigns.review != nil ->
        term

      action == :insert_newline ->
        term
        |> put_composer_value(term.assigns.composer <> "\n")
        |> focus_composer()

      action == :backspace ->
        value =
          term.assigns.composer
          |> String.graphemes()
          |> Enum.drop(-1)
          |> Enum.join()

        term
        |> put_composer_value(value)
        |> focus_composer()

      true ->
        case printable_input(event) do
          nil ->
            term

          text ->
            term
            |> put_composer_value(term.assigns.composer <> text)
            |> restore_composer_focus()
        end
    end
  end

  defp put_composer_value(term, value) do
    case handle_event("composer_changed", %{value: value}, term) do
      {:noreply, next} -> next
    end
  end

  defp restore_composer_focus(term) do
    if term.assigns.command_popup != nil or term.assigns.file_popup != nil,
      do: term,
      else: focus_composer(term)
  end

  defp run_key_action(term, :toggle_tool_output), do: {:noreply, toggle_last_tool(term)}

  defp run_key_action(term, :switch_agent), do: {:noreply, cycle_agent(term)}
  defp run_key_action(term, :history_prev), do: {:noreply, history_step(term, +1)}
  defp run_key_action(term, :history_next), do: {:noreply, history_step(term, -1)}
  defp run_key_action(term, :scroll_up), do: {:noreply, scroll_transcript(term, :up)}
  defp run_key_action(term, :scroll_down), do: {:noreply, scroll_transcript(term, :down)}

  defp run_key_action(term, :scroll_line_up),
    do: {:noreply, scroll_transcript(term, :line_up)}

  defp run_key_action(term, :scroll_line_down),
    do: {:noreply, scroll_transcript(term, :line_down)}

  defp run_key_action(term, :scroll_top), do: {:noreply, scroll_transcript(term, :top)}
  defp run_key_action(term, :scroll_bottom), do: {:noreply, scroll_transcript(term, :bottom)}
  defp run_key_action(term, :interrupt), do: interrupt(term)
  defp run_key_action(term, :abort), do: {:stop, term}
  defp run_key_action(term, :menu), do: menu_prefix(term)
  defp run_key_action(term, _action), do: {:noreply, term}

  defp toggle_last_tool(term) do
    entries = active_entries(term.assigns)

    case entries |> Enum.reverse() |> Enum.find(&(Map.get(&1, :role) == :tool)) do
      %{id: id} = _entry when is_binary(id) ->
        tabs = term.assigns.tabs
        open = if Tabs.open_tool_id(tabs) == id, do: nil, else: id

        note =
          if open,
            do: "· tool output: expanded",
            else: "· tool output: compact (Ctrl-T or /tools to expand)"

        term
        |> assign(tabs: Tabs.put_open(tabs, open), note: note)
        |> refresh_entry_caches()
        |> focus_composer()

      _ ->
        toggle_tool_output(term)
    end
  end

  defp active_entries(assigns) do
    if Tabs.active_id(assigns.tabs) != nil do
      active_child_panel_entries(assigns.tabs)
    else
      assigns.entries
    end
  end

  # -- ctrl-x menu ------------------------------------------------------------

  defp menu_prefix(term) do
    cond do
      Map.get(term.assigns, :menu_pending?, false) ->
        {:noreply, close_menu_popup(term)}

      menu_blocked?(term) ->
        {:noreply, term}

      true ->
        term =
          term
          |> arm_timer(:menu_timer, &{:__menu_timeout__, &1}, @menu_timeout, :restart)
          |> assign(
            menu_pending?: true,
            menu_popup: nil,
            note: "menu: press a letter… (or wait for the list)"
          )
          |> focus_menu_capture()

        {:noreply, term}
    end
  end

  defp menu_blocked?(term) do
    term.assigns.file_popup != nil or term.assigns.command_popup != nil or
      term.assigns.palette != nil or term.assigns.question_prompt != nil or
      pause_dialog?(term) or term.assigns.overlay_lines != nil or
      term.assigns.review != nil or term.assigns.menu_popup != nil
  end

  defp menu_pending_input(term, %{"key" => key}) do
    term = clear_menu_pending(term)

    if key == "Escape" do
      {:noreply, term}
    else
      with letter when is_binary(letter) <- menu_letter(key),
           %{} = item <- Menu.resolve(Menu.main_menu(term.assigns.command_keys), letter) do
        run_menu_item(term, item)
      else
        _ -> {:noreply, term}
      end
    end
  end

  defp menu_pending_input(term, _event), do: {:noreply, clear_menu_pending(term)}

  defp menu_popup_input(term, %{"key" => key}) do
    popup = term.assigns.menu_popup
    index = Map.get(popup, :index, 0)
    last = max(length(popup.items) - 1, 0)

    cond do
      key == "Escape" ->
        {:noreply, close_menu_popup(term)}

      key == "ArrowUp" ->
        {:noreply, assign(term, menu_popup: %{popup | index: max(index - 1, 0)})}

      key == "ArrowDown" ->
        {:noreply, assign(term, menu_popup: %{popup | index: min(index + 1, last)})}

      key == "Enter" ->
        case Enum.at(popup.items, index) do
          nil -> {:noreply, close_menu_popup(term)}
          item -> run_menu_item(term, item)
        end

      true ->
        case menu_letter(key) do
          nil ->
            {:noreply, term}

          letter ->
            case Menu.resolve(popup, letter) do
              nil -> {:noreply, term}
              item -> run_menu_item(term, item)
            end
        end
    end
  end

  defp menu_popup_input(term, _event), do: {:noreply, term}

  defp menu_letter(key) when is_binary(key) do
    if String.length(key) == 1 and Regex.match?(~r/^[A-Za-z]$/, key) do
      String.downcase(key)
    end
  end

  defp menu_letter(_key), do: nil

  defp menu_popup(command_keys) do
    menu = Menu.main_menu(command_keys)
    title = String.trim(menu.title) <> " · esc=cancel"
    %{id: menu.id, title: title, items: menu.items, index: 0}
  end

  defp run_menu_item(term, item) do
    term = clear_menu_pending(term)

    case run_command(term, %{action: item.action}, []) do
      {:stop, term} -> {:stop, term}
      term -> {:noreply, term}
    end
  end

  defp clear_menu_pending(term) do
    term
    |> cancel_menu_timer()
    |> assign(
      menu_pending?: false,
      menu_timer: nil,
      menu_popup: nil,
      note: nil
    )
    |> focus_composer()
  end

  defp close_menu_popup(term) do
    term
    |> clear_menu_pending()
  end

  defp cycle_agent(term) do
    names =
      term
      |> primary_agents()
      |> Enum.map(& &1.name)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case names do
      [] ->
        term
        |> append_entry(%{role: :info, text: "· no primary agents to switch"})
        |> focus_composer()

      _ ->
        current = term.assigns.agent
        idx = Enum.find_index(names, &(&1 == current))

        next =
          cond do
            is_nil(idx) -> hd(names)
            idx == length(names) - 1 -> hd(names)
            true -> Enum.at(names, idx + 1)
          end

        set_agent(term, next)
    end
  end

  defp history_step(%{assigns: %{history: []}} = term, _dir), do: term

  defp history_step(term, dir) do
    history = term.assigns.history
    n = length(history)
    idx = if term.assigns.history_index == nil, do: -1, else: term.assigns.history_index
    idx = min(max(idx + dir, -1), n - 1)

    cond do
      idx == -1 ->
        draft = Map.get(term.assigns, :history_draft) || ""

        term
        |> assign(composer: draft, history_index: nil)
        |> focus_composer()

      term.assigns.history_index == nil ->
        draft = term.assigns.composer
        value = Enum.at(history, idx)

        term
        |> assign(composer: value, history_index: idx, history_draft: draft)
        |> focus_composer()

      true ->
        value = Enum.at(history, idx)

        term
        |> assign(composer: value, history_index: idx)
        |> focus_composer()
    end
  end

  # While the tail is pinned (offset 0) new output follows automatically. When
  # the reader has scrolled up, grow the tail-relative offset by the number of
  # lines appended at the bottom so the visible content stays anchored instead
  # of sliding upward under the reader.
  defp scrolled?(assigns), do: Tabs.scroll_offset(assigns.tabs) > 0

  defp preserve_primary_tail_scroll?(term) do
    Tabs.active_id(term.assigns.tabs) == nil and scrolled?(term.assigns)
  end

  defp adjust_primary_stream_scroll(term, nil), do: term

  defp adjust_primary_stream_scroll(term, old_height) do
    adjust_active_scroll(term, primary_stream_height(term) - old_height)
  end

  defp adjust_active_scroll(term, 0), do: term

  defp adjust_active_scroll(term, delta) when is_integer(delta) do
    offset = Tabs.scroll_offset(term.assigns.tabs)
    next = max(offset + delta, 0)

    if next == offset do
      term
    else
      assign(term, tabs: Tabs.put_scroll(term.assigns.tabs, next))
    end
  end

  defp primary_stream_height(term) do
    entries_height(term, primary_stream_entries(term.assigns))
  end

  defp child_stream_height(term, tabs) do
    entries_height(term, active_child_stream_entries(tabs))
  end

  defp entries_height(term, entries) do
    width = current_markdown_width(term)

    Enum.reduce(entries, 0, fn entry, acc ->
      acc + Transcript.height(entry, width)
    end)
  end

  defp scroll_transcript(%{assigns: %{mode: :inline}} = term, _action), do: term

  defp scroll_transcript(term, action) do
    assigns = term.assigns
    entries = raw_panel_entries(assigns)
    height = transcript_height_for_term(term)
    width = current_markdown_width(term)
    offset = Tabs.scroll_offset(assigns.tabs)

    # Clamp the current offset first (content can shrink under a scrolled
    # view, e.g. a tool collapsing) so scroll-down never walks through a
    # stale offset.
    current =
      case offset do
        0 -> 0
        _ -> elem(Transcript.viewport(entries, height, offset, width), 0)
      end

    page = Scroll.page_step(height, Map.get(assigns, :scroll_step, Scroll.default()))

    target =
      case action do
        :top -> 1_000_000_000
        :bottom -> 0
        :up -> current + page
        :down -> current - page
        :line_up -> current + 1
        :line_down -> current - 1
        delta when is_integer(delta) -> current + delta
      end

    {clamped, _selected} = Transcript.viewport(entries, height, max(target, 0), width)
    term = assign(term, tabs: Tabs.put_scroll(assigns.tabs, clamped))
    refresh_entry_caches(term)
  end

  defp transcript_height_for_term(term) do
    assigns = term.assigns

    {screen_width, screen_height} =
      case Map.get(term, :terminal) do
        %{size: %{width: width, height: height}}
        when is_integer(width) and is_integer(height) ->
          {width, height}

        _ ->
          {
            get_in(assigns, [:breeze, :terminal, :width]) || 80,
            get_in(assigns, [:breeze, :terminal, :height]) || 24
          }
      end

    %{sidebar?: sidebar_visible?, content: content_width} =
      Sidebar.layout_widths(screen_width, Map.get(assigns, :sidebar_visible?, true))

    tab_rows = if (Tabs.tab_line(assigns.tabs) || "") == "", do: 0, else: 1
    deck_height = deck_height_for(assigns, content_width, tab_rows)
    header_visible? = assigns.mode == :panel and not sidebar_visible?
    header_height = if header_visible?, do: 1, else: 0
    max(screen_height - header_height - deck_height, 1)
  end

  defp interrupt(term) do
    if term.assigns.status in [:running, :interrupting] do
      now = System.monotonic_time(:millisecond)

      armed? =
        Map.get(term.assigns, :stop_confirm?, false) and
          now - Map.get(term.assigns, :stop_armed_at, 0) <= @stop_confirm_window

      if armed? do
        Session.interrupt(term.assigns.session_id)
        Tabs.interrupt_running(term.assigns.tabs)

        term =
          term
          |> assign(status: :interrupting, stop_confirm?: false, quit_confirm?: false)
          |> ensure_spin_timer()
          |> append_entry(%{role: :info, text: "· interrupting…"})

        {:noreply, term}
      else
        {:noreply, assign(term, stop_confirm?: true, stop_armed_at: now)}
      end
    else
      now = System.monotonic_time(:millisecond)

      armed? =
        Map.get(term.assigns, :quit_confirm?, false) and
          now - Map.get(term.assigns, :quit_armed_at, 0) <= @quit_confirm_window

      if armed? do
        {:stop, assign(term, quit_confirm?: false)}
      else
        {:noreply, assign(term, quit_confirm?: true, quit_armed_at: now)}
      end
    end
  end

  # -- @ file picker (ADR 032) -------------------------------------------------

  defp file_trigger(value) do
    case Regex.run(~r/(?:^|\s)@([^\s@]*)$/u, value) do
      [full, query] ->
        base = String.slice(value, 0, String.length(value) - String.length(full))

        base =
          if String.starts_with?(full, [" ", "\n", "\t"]),
            do: base <> String.first(full),
            else: base

        {:ok, base, query}

      _ ->
        :none
    end
  end

  defp open_file_popup(term, base, query, original) do
    ref = make_ref()
    parent = self()
    scope = file_scope(term)

    task =
      Task.Supervisor.async_nolink(term.assigns.task_supervisor, fn ->
        send(parent, {:__file_list__, ref, ListFiles.list(scope)})
      end)

    popup = %{
      loading: true,
      prepared: [],
      query: query,
      matches: [],
      index: 0,
      ref: ref,
      pid: task.pid,
      base: base,
      original: original
    }

    term
    |> track_ui_task(task, {:file_list, ref})
    |> assign(file_popup: popup, composer: base)
    |> focus_overlay()
  end

  defp file_scope(term) do
    case current_state(term) do
      nil -> %{root: term.assigns.workspace_root || File.cwd!()}
      state -> ToolRunner.session_scope(state)
    end
  rescue
    _ -> %{root: term.assigns.workspace_root || File.cwd!()}
  end

  defp file_popup_key(term, %{"key" => "Escape"}) do
    cancel_file_fetch(term.assigns.file_popup)
    term |> assign(file_popup: nil) |> focus_composer()
  end

  defp file_popup_key(term, _event) when term.assigns.file_popup.loading do
    term
  end

  defp file_popup_key(term, %{"key" => "Enter"}) do
    popup = term.assigns.file_popup

    case Enum.at(popup.matches, popup.index) do
      nil ->
        cancel_file_fetch(popup)
        term |> assign(file_popup: nil) |> focus_composer()

      path ->
        cancel_file_fetch(popup)

        term
        |> assign(file_popup: nil, composer: popup.base <> "@" <> path <> " ")
        |> focus_composer()
    end
  end

  defp file_popup_key(term, %{"key" => "ArrowUp"}) do
    popup = term.assigns.file_popup
    idx = max(popup.index - 1, 0)
    assign(term, file_popup: %{popup | index: idx})
  end

  defp file_popup_key(term, %{"key" => "ArrowDown"}) do
    popup = term.assigns.file_popup
    last = max(length(popup.matches) - 1, 0)
    idx = min(popup.index + 1, last)
    assign(term, file_popup: %{popup | index: idx})
  end

  defp file_popup_key(term, %{"key" => "Backspace"}) do
    popup = term.assigns.file_popup
    query = String.slice(popup.query, 0..-2//1)
    update_file_query(term, popup, query)
  end

  defp file_popup_key(term, event) do
    case printable_input(event) do
      nil ->
        term

      text ->
        popup = term.assigns.file_popup
        update_file_query(term, popup, popup.query <> text)
    end
  end

  defp update_file_query(term, popup, query) do
    matches = ListFiles.filter_prepared(popup.prepared, query)
    assign(term, file_popup: %{popup | query: query, matches: matches, index: 0})
  end

  defp cancel_file_fetch(%{pid: pid}) when is_pid(pid), do: Process.exit(pid, :kill)
  defp cancel_file_fetch(_popup), do: :ok

  # The member sandbox STRUCTS (not the display summaries): /sandbox asks
  # them for their identity, their config layers and their grant.
  defp session_sandboxes(term) do
    case current_state(term) do
      nil -> []
      state -> State.sandboxes(state)
    end
  end

  defp current_state(term) do
    case Session.state(term.assigns.session_id) do
      {:ok, state} -> state
      _ -> nil
    end
  end

  defp primary_agents(term) do
    state = current_state(term)

    case Config.agents(
           state && State.workspace(state),
           state && State.sandbox(state)
         ) do
      {:ok, definitions} -> Enum.filter(definitions, &Agent.selectable?/1)
      _ -> []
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

      true ->
        term
    end
  end

  defp decide_pending(term, decision) when decision in [:yes, :always, :no] do
    pending = term.assigns.pending

    # `a` approves AND records the machine-local grant for the repository
    # (the session does the recording, because it resolves the target); a
    # round may mix network and non-network calls, and the session grants
    # only for the calls that ask.
    choice =
      case decision do
        :yes -> :approve
        :always -> :approve_always
        :no -> :reject
      end

    decisions =
      Enum.map(pending, fn call ->
        {id, _name, _args} = ToolCall.normalize(call)
        %{id: id, decision: choice}
      end)

    if term.assigns.test_mode? do
      term |> assign(pending: [], status: :running) |> ensure_spin_timer() |> focus_composer()
    else
      parent = self()
      session_id = term.assigns.session_id

      term
      |> run_ui_task(:decide, fn ->
        result = Session.decide(session_id, decisions)
        send(parent, {:__decided__, result})
      end)
      |> assign(pending: [], status: :running)
      |> ensure_spin_timer()
      |> focus_composer()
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

    term =
      if term.assigns.test_mode? do
        term
      else
        parent = self()

        run_ui_task(term, :budget, fn ->
          result =
            case Session.budget_decision(session_id, choice) do
              {:ok, session_state} -> {:ok, session_state.status}
              {:error, reason} -> {:error, reason}
            end

          send(parent, {:__budget_decided__, result})
        end)
      end

    term
    |> assign(budget_prompt: nil, status: :running)
    |> ensure_spin_timer()
    |> focus_composer()
  end

  defp budget_decision(term, _decision), do: term

  defp doom_decision(term, decision) when decision in [:yes, :no] do
    choice = if decision == :yes, do: :continue, else: :reject
    session_id = term.assigns.session_id

    term =
      if term.assigns.test_mode? do
        term
      else
        parent = self()

        run_ui_task(term, :doom, fn ->
          result =
            case Session.doom_decision(session_id, choice) do
              {:ok, session_state} -> {:ok, session_state.status}
              {:error, reason} -> {:error, reason}
            end

          send(parent, {:__doom_decided__, result})
        end)
      end

    term |> assign(doom_prompt: nil, status: :running) |> ensure_spin_timer() |> focus_composer()
  end

  defp doom_decision(term, _decision), do: term

  # Question wizard (ADR 027):
  # digits toggle options (0 starts a custom answer), printable text builds
  # a custom answer, Enter confirms, Esc answers the current and all
  # remaining questions as unanswered. Single-select starts with the first
  # option selected; multi-select starts empty.
  defp question_input(term, event) do
    key = Map.get(event, "key")

    cond do
      key == "Enter" ->
        question_confirm(term)

      key == "Escape" ->
        question_cancel(term)

      backspace_key?(key) ->
        question_backspace(term)

      key in ["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"] ->
        term

      true ->
        case printable_input(event) do
          nil -> term
          text -> question_text_input(term, text)
        end
    end
  end

  defp initial_question_state(nil), do: nil

  defp initial_question_state(questions) when is_list(questions) do
    %{
      index: 0,
      selected: default_question_selection(Enum.at(questions, 0)),
      answers: [],
      custom: nil,
      cursor: nil
    }
  end

  defp default_question_selection(%{"multiple" => multiple, "options" => [_ | _]})
       when multiple in [nil, false],
       do: [0]

  defp default_question_selection(_), do: []

  @question_custom_max_lines 4

  # The same wrap arithmetic the composer uses, so an answer with newlines
  # grows the field instead of being cropped at one row.
  defp question_custom_lines(assigns, width) do
    assigns
    |> question_custom_value()
    |> composer_line_count(max(width - 2, 8))
    |> max(1)
    |> min(@question_custom_max_lines)
  end

  # The textarea's value. `nil` means "the list has the answer, not the
  # field", which is the same thing as the empty string to a text field.
  defp question_custom_value(assigns) do
    case Map.get(assigns, :question_state) do
      %{custom: custom} when is_binary(custom) -> custom
      _ -> ""
    end
  end

  # The field is OPEN when the answer is a string (`custom`), not merely when
  # it has text: `custom: ""` is the freshly opened field with the cursor in
  # it, `custom: nil` is the list owning the answer.
  defp question_custom_open?(assigns) do
    match?(%{question_prompt: prompt} when not is_nil(prompt), assigns) and
      match?(%{custom: custom} when is_binary(custom), Map.get(assigns, :question_state))
  end

  defp question_state(term) do
    term.assigns.question_state || initial_question_state(term.assigns.question_prompt) ||
      %{index: 0, selected: [], answers: [], custom: nil, cursor: nil}
  end

  defp question_text_input(term, text) do
    qstate = question_state(term)

    case {qstate.custom, text} do
      {nil, digit} when digit in ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"] ->
        question_toggle(term, qstate, digit)

      # Once the answer is the field's, the field also holds the cursor: the
      # view only opens it, it never appends to it (that would be a second
      # editor, and the cursor would sit somewhere the text does not end).
      _ ->
        if qstate.custom != nil do
          term
          |> assign(question_state: %{qstate | custom: qstate.custom <> text})
          |> focus_question_custom()
        else
          term
          |> assign(question_state: %{qstate | custom: text, selected: []})
          |> focus_question_custom()
        end
    end
  end

  defp question_toggle(term, qstate, digit) do
    questions = term.assigns.question_prompt || []
    question = Enum.at(questions, qstate.index) || %{}
    options = Map.get(question, "options") || []
    n = length(options)
    idx = String.to_integer(digit)

    cond do
      idx == 0 ->
        term
        |> assign(question_state: %{qstate | custom: "", selected: [], cursor: nil})
        |> focus_question_custom()

      idx >= 1 and idx <= n ->
        multiple? = Map.get(question, "multiple") in [true, "true"]
        j = idx - 1

        selected =
          if multiple? do
            if j in qstate.selected,
              do: List.delete(qstate.selected, j),
              else: qstate.selected ++ [j]
          else
            [j]
          end

        assign(term, question_state: %{qstate | selected: selected, custom: nil})

      true ->
        term
    end
  end

  defp question_backspace(term) do
    qstate = question_state(term)

    cond do
      qstate.custom == nil and qstate.selected != [] ->
        term
        |> assign(question_state: %{qstate | custom: "", selected: []})
        |> focus_question_custom()

      qstate.custom == nil ->
        term

      qstate.custom == "" ->
        term
        |> assign(question_state: %{qstate | custom: nil, cursor: nil})
        |> focus_overlay()

      # The open field owns editing (Breeze's textarea does it), so Backspace
      # arriving here means the field is not focused. Put the cursor back in
      # it instead of deleting text with a second, invisible implementation.
      true ->
        focus_question_custom(term)
    end
  end

  defp question_confirm(term) do
    questions = term.assigns.question_prompt || []
    qstate = question_state(term)
    question = Enum.at(questions, qstate.index) || %{}
    options = Map.get(question, "options") || []

    labels =
      cond do
        qstate.custom != nil and qstate.custom != "" ->
          [qstate.custom]

        qstate.selected != [] ->
          Enum.map(qstate.selected, fn j -> label_of(Enum.at(options, j)) end)

        true ->
          []
      end

    answers = qstate.answers ++ [labels]
    next = qstate.index + 1

    if next >= length(questions) do
      question_send(term, answers)
    else
      term
      |> assign(
        question_state: %{
          index: next,
          selected: default_question_selection(Enum.at(questions, next)),
          answers: answers,
          custom: nil,
          cursor: nil
        }
      )
      |> focus_overlay()
    end
  end

  defp question_cancel(term) do
    questions = term.assigns.question_prompt || []
    qstate = question_state(term)
    remaining = max(length(questions) - qstate.index, 0)
    answers = qstate.answers ++ List.duplicate([], remaining)
    question_send(term, answers)
  end

  defp question_send(term, answers) do
    session_id = term.assigns.session_id
    parent = self()

    term =
      if term.assigns.test_mode? do
        term
      else
        run_ui_task(term, :question, fn ->
          result =
            case Session.answer_question(session_id, answers) do
              {:ok, session_state} -> {:ok, session_state.status}
              {:error, reason} -> {:error, reason}
            end

          send(parent, {:__question_answered__, result})
        end)
      end

    term
    |> assign(question_prompt: nil, question_state: nil, status: :running)
    |> ensure_spin_timer()
    |> focus_composer()
  end

  defp label_of(nil), do: ""

  defp label_of(option) when is_map(option),
    do: Map.get(option, "label") || Map.get(option, :label) || ""

  defp label_of(_option), do: ""

  # The composer implicit decides the same question for the composer buffer;
  # both go through KeyEvent so a terminal that reports "true" instead of true
  # cannot be handled correctly in one place and wrongly in the other.
  defp printable_input(event), do: KeyEvent.printable_input(event)

  defp ui_task_failed(term, :run, reason),
    do: fail_async(term, "could not start the turn", reason)

  defp ui_task_failed(term, :decide, reason),
    do: fail_async(term, "decision failed", reason)

  defp ui_task_failed(term, :budget, reason),
    do: fail_async(term, "budget answer failed", reason)

  defp ui_task_failed(term, :doom, reason),
    do: fail_async(term, "doom answer failed", reason)

  defp ui_task_failed(term, :question, reason),
    do: fail_async(term, "answer failed", reason)

  defp ui_task_failed(term, {:workspace_projects, token, request}, reason),
    do: workspace_projects_failed(term, token, request, reason)

  defp ui_task_failed(term, {:workspace_sources, token, request}, reason),
    do: workspace_sources_failed(term, token, request, reason)

  defp ui_task_failed(term, {:workspace_preview, token, request}, reason),
    do: workspace_preview_failed(term, token, request, reason)

  defp ui_task_failed(term, {:workspace_create, token, request}, reason),
    do: workspace_create_failed(term, token, request, reason)

  defp ui_task_failed(term, {:review_load, token}, reason),
    do: apply_review_result(term, token, {:error, reason})

  defp ui_task_failed(term, {:review_undo, token, sandbox}, reason),
    do: apply_review_undo_result(term, token, sandbox, {{:error, reason}, :skip})

  defp ui_task_failed(term, :inventory, reason) do
    warning = "workspace inventory failed: #{error_text(reason)}"
    term = assign(term, inventory_entries: [], inventory_warning: warning)

    case term.assigns.palette do
      %{kind: kind} = palette when kind in [:projects, :workspaces, :transfer, :handoff_target] ->
        assign(term, palette: populate_nav_palette(palette, [], warning))

      _ ->
        term
    end
  end

  defp ui_task_failed(term, {:file_list, token}, reason) do
    case term.assigns.file_popup do
      %{ref: ^token} = popup ->
        term
        |> assign(file_popup: nil, composer: popup.original)
        |> append_entry(%{role: :info, text: "· " <> error_text(reason)})
        |> focus_composer()

      _ ->
        term
    end
  end

  defp ui_task_failed(term, kind, reason) do
    label =
      case kind do
        {:export, _id} -> "export"
        {:transfer, op} -> Atom.to_string(op)
        other when is_atom(other) -> Atom.to_string(other)
        _ -> "operation"
      end

    term
    |> touch()
    |> append_entry(%{role: :info, text: "· #{label} failed: #{error_text(reason)}"})
    |> focus_composer()
  end

  defp fail_async(term, label, reason) do
    term =
      term
      |> touch()
      |> append_entry(%{role: :info, text: "· #{label}: #{error_text(reason)}"})

    case Session.state(term.assigns.session_id) do
      {:ok, state} ->
        term
        |> sync_from_state(state)
        |> focus_for_dialogs()

      {:error, _} ->
        status = if term.assigns.status == :running, do: :error, else: term.assigns.status
        assign(term, status: status, active_tool: nil)
    end
  end

  defp resync_dialogs(term) do
    case Session.state(term.assigns.session_id) do
      {:ok, state} ->
        term
        |> sync_from_state(state)
        |> focus_for_dialogs()

      {:error, _} ->
        assign(term, status: :idle, pending: [])
    end
  end

  defp sync_from_state(term, state) do
    questions = question_prompt(state)

    question_state =
      if questions != nil and questions == term.assigns.question_prompt do
        term.assigns.question_state || initial_question_state(questions)
      else
        initial_question_state(questions)
      end

    status = Map.get(state, :status, term.assigns.status)

    assign(term,
      status: status,
      active_tool: if(status == :running, do: term.assigns.active_tool, else: nil),
      pending: Map.get(state, :pending_tool_calls, []),
      budget_prompt: budget_prompt(state),
      doom_prompt: doom_prompt(state),
      question_prompt: questions,
      question_state: question_state,
      todos: Map.get(state, :todos, term.assigns.todos)
    )
  end

  defp focus_for_dialogs(term) do
    cond do
      Map.get(term.assigns, :menu_pending?, false) ->
        focus_menu_capture(term)

      # An open free-text answer keeps the focus: the overlay is still the
      # dialog, but the cursor belongs to the field the human is typing into,
      # and a state sync must not yank it away mid-word.
      question_custom_open?(term.assigns) ->
        focus_question_custom(term)

      term.assigns.pending != [] or term.assigns.budget_prompt != nil or
        term.assigns.doom_prompt != nil or term.assigns.question_prompt != nil or
        term.assigns.palette != nil or term.assigns.file_popup != nil or
        Map.get(term.assigns, :command_popup) != nil or
        Map.get(term.assigns, :menu_popup) != nil or term.assigns.overlay_lines != nil or
          Map.get(term.assigns, :review) != nil ->
        focus_overlay(term)

      true ->
        focus_composer(term)
    end
  end

  # -- Display / helpers -------------------------------------------------------

  defp flush_stream(term, final_text \\ nil) do
    term = cancel_stream_render(term)
    old_stream_height = if preserve_primary_tail_scroll?(term), do: primary_stream_height(term)
    reasoning = term.assigns.reasoning
    stream = String.trim(term.assigns.stream)

    term =
      case Display.persist_reasoning(reasoning) do
        {:reasoning, shown} -> append_entry(term, %{role: :reasoning, text: shown})
        nil -> term
      end

    text =
      cond do
        is_binary(final_text) and String.trim(final_text) != "" -> final_text
        stream != "" -> stream
        true -> ""
      end

    term =
      if String.trim(text) != "" do
        append_entry(term, %{
          role: :assistant,
          text: text,
          agent: Map.get(term.assigns, :active_agent) || term.assigns.agent
        })
      else
        term
      end

    term = assign(term, stream: "", reasoning: "")

    if is_integer(old_stream_height) do
      adjust_active_scroll(term, -old_stream_height)
    else
      term
    end
  end

  defp recall_from_state(state) do
    case Map.get(state || %{}, :context) do
      nil ->
        []

      context ->
        context
        |> ReqLLM.Context.to_list()
        |> Enum.flat_map(fn
          %ReqLLM.Message{role: :user, content: parts} = msg ->
            text = context_text(parts)

            if String.contains?(text, "Conversation summary") or msg.name == "tool" do
              []
            else
              [text]
            end

          _ ->
            []
        end)
        |> Enum.reverse()
    end
  end

  defp context_text(parts) when is_list(parts) do
    Enum.map_join(parts, "", fn
      %ReqLLM.Message.ContentPart{text: text} when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp context_text(text) when is_binary(text), do: text
  defp context_text(_other), do: ""

  defp append_entry(%{assigns: %{mode: :inline}} = term, entry) do
    if is_pid(Map.get(term, :server)) do
      Breeze.View.append_scrollback(term, Transcript.format_for_scrollback(entry))
    else
      term
    end
  end

  defp append_entry(%{assigns: %{mode: :panel}} = term, entry) do
    entry =
      entry
      |> ensure_entry_id()
      |> cache_entry_markdown(term)

    delta =
      if preserve_primary_tail_scroll?(term) do
        Transcript.height(
          panel_entry_for_height(entry, term.assigns),
          current_markdown_width(term)
        )
      else
        0
      end

    term =
      update_in_assigns(
        term,
        &Map.update(&1, :entries, [entry], fn entries -> entries ++ [entry] end)
      )

    adjust_active_scroll(term, delta)
  end

  defp ensure_entry_id(%{id: id} = entry) when is_binary(id), do: entry

  defp ensure_entry_id(entry),
    do: Map.put(entry, :id, "entry-#{System.unique_integer([:positive])}")

  defp seed_display_entry(row, term) do
    row
    |> Transcript.from_display()
    |> normalize_display_reasoning()
    |> seed_tool_entry(term.assigns.tool_output_expanded?)
  end

  defp normalize_display_reasoning(%{role: :reasoning} = entry) do
    case Display.persist_reasoning(entry.text) do
      {:reasoning, shown} -> Map.put(entry, :text, shown)
      nil -> nil
    end
  end

  defp normalize_display_reasoning(entry), do: entry

  defp seed_tool_entry(%{role: :tool, text: text} = entry, expanded?) do
    entry |> Map.put(:content, text) |> Map.put(:text, tool_text(text, expanded?))
  end

  defp seed_tool_entry(entry, _expanded?), do: entry

  # Markdown parsing is the expensive part of a panel render (measured
  # ~80ms for a 61-entry transcript). Cache the spans on the entry at the
  # width they were rendered for, so stream frames only parse the live
  # entry; a resize/sidebar toggle refreshes the cache for the new width.
  defp cache_entry_markdown(
         %{role: role, text: text} = entry,
         term
       )
       when role in [:assistant, :reasoning, :summary] and is_binary(text) do
    width = current_markdown_width(term)

    case Map.get(entry, :markdown_cache) do
      %{width: ^width, spans: _spans} ->
        entry

      _ ->
        Map.put(entry, :markdown_cache, %{
          width: width,
          spans: Transcript.render_markdown(text, width, role)
        })
    end
  end

  defp cache_entry_markdown(entry, _term), do: entry

  # Only the entries in the current window are re-parsed on a width change;
  # the rest of the history stays lazily cached and is refreshed when it
  # enters the window (scroll/sidebar/resize). Same-width refreshes are a
  # no-op, so repeated SIGWINCH / resize storms cannot re-parse the history.
  defp refresh_entry_caches(%{assigns: %{mode: :inline}} = term), do: term

  defp refresh_entry_caches(%{assigns: assigns} = term) do
    height = transcript_height_for_term(term)
    width = current_markdown_width(term)
    entries = raw_panel_entries(assigns)

    {clamped, selected} =
      Transcript.viewport(entries, height, Tabs.scroll_offset(assigns.tabs), width)

    visible_ids =
      selected
      |> Enum.map(fn {entry, _top, _h} -> Map.get(entry, :id) end)
      |> MapSet.new()

    entries =
      assigns
      |> Map.get(:entries, [])
      |> Enum.map(fn entry ->
        if MapSet.member?(visible_ids, Map.get(entry, :id)) do
          cache_entry_markdown(entry, term)
        else
          entry
        end
      end)

    assign(term,
      transcript_height: height,
      entries: entries,
      tabs: Tabs.put_scroll(assigns.tabs, clamped)
    )
  end

  defp current_markdown_width(term) do
    assigns = Map.get(term, :assigns, term)

    screen_width =
      case Map.get(term, :terminal) do
        %{size: %{width: width}} when is_integer(width) -> width
        _ -> get_in(assigns, [:breeze, :terminal, :width]) || 80
      end

    %{content: content_width} =
      Sidebar.layout_widths(screen_width, Map.get(assigns, :sidebar_visible?, true))

    max(content_width - 2, 10)
  end

  defp focus_composer(term), do: Breeze.View.focus(term, "composer")
  defp focus_overlay(term), do: Breeze.View.focus(term, "overlay")

  # The free-text answer is a real textarea (Breeze.Implicit.Textarea, the same
  # editing implementation the composer uses), so choosing "0" moves the focus
  # into it; without that the field is visible but every key press is the
  # overlay's, which is what made the answer unreachable.
  defp focus_question_custom(term), do: Breeze.View.focus(term, "question_custom")
  defp focus_menu_capture(term), do: Breeze.View.focus(term, "menu_capture")

  defp touch(term) do
    term
    |> clear_note()
    |> assign(last_activity_at: now_ms())
  end

  defp clear_note(%{assigns: %{menu_pending?: true}} = term), do: term
  defp clear_note(term), do: assign(term, note: nil)
  defp now_ms, do: System.monotonic_time(:millisecond)

  defp busy_status?(status), do: status in [:running, :streaming, :interrupting]

  # The status line draws a spinner whenever the session is busy OR a tool is
  # running (`status_label/1` says "running <tool>" for both). The TIMER must
  # follow the same predicate — it used to hang off `busy_status?/1` alone,
  # so any path that reached a non-busy status while `active_tool` was set (a
  # tab switch, an attach to a session whose turn was already in flight)
  # painted one frozen glyph and never animated it.
  defp spinning?(assigns) do
    busy_status?(Map.get(assigns, :status)) or is_binary(Map.get(assigns, :active_tool))
  end

  # One-shot timers. Four of them (the menu timeout, the spinner, the
  # coalesced stream render and the entry-cache refresh) keep a `{ref, timer}`
  # in an assign and differ only in the message, the delay and whether a timer
  # that is already armed is left alone (`:once`) or replaced (`:restart`).
  # The `ref` in the message is what makes a cancelled or superseded timer
  # harmless: its handler only matches its own ref.
  defp cancel_timer(term, key) do
    case Map.get(term.assigns, key) do
      {_ref, timer} when is_reference(timer) -> Process.cancel_timer(timer)
      _ -> :ok
    end

    assign(term, [{key, nil}])
  end

  defp arm_timer(term, key, message, delay, :once) do
    if Map.get(term.assigns, key) == nil and not test_mode?(term) do
      assign(term, [{key, new_timer(message, delay)}])
    else
      term
    end
  end

  defp arm_timer(term, key, message, delay, :restart) do
    term
    |> cancel_timer(key)
    |> assign([{key, new_timer(message, delay)}])
  end

  defp new_timer(message, delay) do
    ref = make_ref()
    {ref, Process.send_after(self(), message.(ref), delay)}
  end

  defp test_mode?(term), do: Map.get(term.assigns, :test_mode?, false)

  defp cancel_menu_timer(term), do: cancel_timer(term, :menu_timer)
  defp cancel_spin_timer(term), do: cancel_timer(term, :spin_timer)
  defp cancel_stream_render(term), do: cancel_timer(term, :stream_render_timer)

  defp ensure_spin_timer(term) do
    if spinning?(term.assigns),
      do: arm_timer(term, :spin_timer, &{:__spin_tick__, &1}, @spin_ms, :once),
      else: term
  end

  defp schedule_stream_render(term) do
    arm_timer(term, :stream_render_timer, &{:__stream_render__, &1}, @stream_render_ms, :once)
  end

  defp schedule_entry_cache_refresh(term) do
    arm_timer(
      term,
      :entry_cache_refresh_timer,
      &{:__refresh_entry_caches__, &1},
      @stream_render_ms,
      :restart
    )
  end

  defp maybe_check_provider_health(term) do
    if Map.get(term.assigns, :health_check?, false) and
         is_binary(term.assigns.session_id) and term.assigns.session_id != "" do
      model = term.assigns.model
      key = {term.assigns.session_id, model}
      checked = Map.get(term.assigns, :health_checked, MapSet.new())

      if is_binary(model) and model != "" and not MapSet.member?(checked, key) do
        runner = Map.get(term.assigns, :health_runner) || (&ProviderHealth.check/2)
        session_id = term.assigns.session_id

        term
        |> assign(health_checked: MapSet.put(checked, key))
        |> run_ui_task(:provider_health, fn -> runner.(model, session_id) end)
      else
        term
      end
    else
      term
    end
  end

  defp update_in_assigns(%{assigns: assigns} = term, fun) do
    %{term | assigns: fun.(assigns)}
  end

  defp initial_focus(assigns) do
    cond do
      Map.get(assigns, :menu_pending?, false) ->
        "menu_capture"

      assigns.pending != [] or assigns.budget_prompt != nil or assigns.doom_prompt != nil or
        assigns.question_prompt != nil or assigns.palette != nil or assigns.file_popup != nil or
        Map.get(assigns, :command_popup) != nil or Map.get(assigns, :overlay_lines) != nil or
        Map.get(assigns, :menu_popup) != nil or Map.get(assigns, :review) != nil ->
        "overlay"

      true ->
        "composer"
    end
  end

  defp composer_setup_text(assigns) do
    base = "#{assigns.agent || "agent"} · model #{assigns.model || "?"}"

    labels =
      assigns
      |> Map.get(:sandboxes, [])
      |> Enum.map(&(&1[:repo] || &1[:id]))
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()

    text =
      case labels do
        [] -> base
        list -> base <> " · " <> Enum.join(list, ", ")
      end

    handoff_editing = Map.get(assigns, :handoff_editing)

    cond do
      is_binary(handoff_editing) ->
        "editing handoff #{handoff_editing} — Ctrl+Enter saves · " <> text

      Map.get(assigns, :question_prompt) != nil ->
        "question active above — type/choose an answer · Enter confirms · Esc dismisses · " <>
          text

      Map.get(assigns, :pending) not in [nil, []] or
        Map.get(assigns, :budget_prompt) != nil or Map.get(assigns, :doom_prompt) != nil ->
        keys =
          if network_request?(Map.get(assigns, :pending, [])),
            do: "decision pending above — y yes · a always · n/Esc no · ",
            else: "decision pending above — y yes · n/Esc no · "

        keys <> text

      true ->
        text
    end
  end

  defp workspace_overlay_lines(term) do
    id = term.assigns.session_id

    case Control.session_detail(id) do
      {:ok, detail} ->
        summary = detail.summary
        bindings = detail.bindings
        current = Enum.find(bindings, & &1.current?) || List.first(bindings)

        header =
          if Map.get(term.assigns, :workspace_kind) == :directory do
            [
              "context: plain directory (no Gitspace manifest)",
              "cwd: #{summary.workspace_root || term.assigns.workspace_root || "-"}",
              "session: #{summary.id}",
              "bindings: #{length(bindings)} (#{if current, do: current.binding_id, else: "-"})",
              "review: /review  (diffs · checkpoints · per-sandbox undo)"
            ]
          else
            [
              "workspace: #{summary.workspace_name || term.assigns.workspace || "-"}",
              "project: #{summary.project || "-"}",
              "root: #{summary.workspace_root || "-"}",
              "session: #{summary.id}",
              "bindings: #{length(bindings)} (#{if current, do: current.binding_id, else: "-"})",
              "review: /review  (diffs · checkpoints · per-sandbox undo)"
            ]
          end

        sandbox_lines =
          case current do
            nil ->
              ["sandboxes: -"]

            binding ->
              ["sandboxes: #{length(binding.sandboxes)}"] ++
                Enum.map(binding.sandboxes, fn sandbox ->
                  live =
                    Enum.find(
                      term.assigns.sandboxes,
                      &(&1[:id] == sandbox.sandbox_id or &1[:repo] == sandbox.repo)
                    )

                  policy = if live, do: " · #{live[:policy_short]}", else: ""
                  branch = if is_binary(sandbox.branch), do: " @#{sandbox.branch}", else: ""
                  role = if is_binary(sandbox.ownership), do: " · #{sandbox.ownership}", else: ""

                  "  · #{sandbox.repo || sandbox.sandbox_id}#{branch}#{role}#{policy}" <>
                    " · checkpoints #{sandbox.checkpoint_count}"
                end)
          end

        header ++ [""] ++ sandbox_lines

      _ ->
        sandbox_lines =
          term.assigns.sandboxes
          |> Enum.map(fn sandbox ->
            "  · #{sandbox[:repo] || sandbox[:id]} · #{sandbox[:policy_short] || "-"}"
          end)

        directory? = Map.get(term.assigns, :workspace_kind) == :directory

        context_lines =
          if directory? do
            [
              "context: plain directory (no Gitspace manifest)",
              "cwd: #{term.assigns.workspace_root || "-"}"
            ]
          else
            [
              "workspace: #{term.assigns.workspace || "-"}",
              "root: #{term.assigns.workspace_root || "-"}"
            ]
          end

        context_lines ++
          [
            "session: #{term.assigns.session_id}"
          ] ++ sandbox_lines
    end
  end

  defp sidebar_lines(assigns, width, screen_height, deck_height) do
    panel =
      Sidebar.new(
        workspace: assigns.workspace,
        workspace_kind: Map.get(assigns, :workspace_kind),
        workspace_project: Map.get(assigns, :workspace_project),
        workspace_topic: Map.get(assigns, :workspace_topic),
        workspace_root: Map.get(assigns, :workspace_root),
        sandbox: assigns.sandbox_label,
        sandboxes: Map.get(assigns, :sandboxes, []),
        session_id: assigns.session_id,
        running_agent: assigns.active_agent,
        next_agent: assigns.agent,
        busy?: assigns.status in [:running, :streaming],
        model: assigns.model,
        effort: Map.get(assigns, :session_effort),
        usage: Usage.from_map(Map.get(assigns, :usage)),
        window: Map.get(assigns, :compaction_window, 0),
        soft: Map.get(assigns, :compaction_soft, 0),
        hard: Map.get(assigns, :compaction_hard, 0),
        window_source: Map.get(assigns, :context_window_source),
        timing: Map.get(assigns, :timing) || Timing.new(),
        todos: Map.get(assigns, :todos, []),
        subagents: assigns.tabs.subagents,
        active_tab: Tabs.active_id(assigns.tabs),
        provider_down?: Map.get(assigns, :provider_down?, false),
        width: width
      )

    if assigns.mode == :inline do
      panel |> Sidebar.styled_lines() |> Enum.take(deck_height)
    else
      panel
      |> Sidebar.panel_styled_lines(max(screen_height, 1))
      |> Enum.take(screen_height)
    end
  end

  defp header_text(assigns) do
    context =
      [assigns.title, assigns.workspace]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map(&to_string/1)
      |> Enum.uniq()
      |> Enum.join(" · ")

    agent_model =
      [assigns.agent, assigns.model]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" / ")

    [context, agent_model]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" · ")
  end

  defp footer_keybindings(assigns) do
    existing = get_in(assigns, [:breeze, :keybindings]) || []

    [%{key: "CTRL-T", label: "Tools"} | existing]
  end

  defp debug_text(assigns) do
    tabs = assigns.tabs
    focus = get_in(assigns, [:breeze, :focused]) || "-"
    size = get_in(assigns, [:breeze, :terminal])

    size_text =
      case size do
        %{width: w, height: h} -> "#{w}x#{h}"
        _ -> "-"
      end

    "debug · mode=#{assigns.mode} · #{size_text}" <>
      " · session=#{String.slice(to_string(assigns.session_id), 0, 12)}" <>
      " · entries=#{length(assigns.entries)} · pending=#{length(assigns.pending)}" <>
      " · tabs=#{map_size(tabs.subagents)} · stream=#{byte_size(to_string(assigns.stream))}" <>
      " · focus=#{focus}"
  end

  defp status_text(assigns) do
    status = status_label(assigns)

    elapsed =
      case elapsed_seconds(assigns) do
        seconds when is_integer(seconds) and seconds > 0 -> " · #{seconds}s"
        _ -> ""
      end

    todo = if assigns.todos not in [nil, []], do: " · #{length(assigns.todos)} todos", else: ""
    view = if Tabs.empty?(assigns.tabs), do: "", else: " · view #{active_view_label(assigns)}"

    scroll =
      case Map.get(assigns, :transcript_scroll_offset, 0) do
        offset when is_integer(offset) and offset > 0 -> " · ↑ #{offset} lines (alt-end=tail)"
        _ -> ""
      end

    confirm =
      cond do
        Map.get(assigns, :quit_confirm?, false) -> " · Esc again to quit"
        Map.get(assigns, :stop_confirm?, false) -> " · Esc again to stop"
        true -> ""
      end

    provider =
      if Map.get(assigns, :provider_down?, false) and assigns.status != :error,
        do: " · ✖ provider unavailable",
        else: ""

    "#{status}#{elapsed}#{provider} · #{assigns.active_agent || assigns.agent} · #{assigns.model}" <>
      "#{todo}#{view}#{scroll}#{confirm}"
  end

  defp status_label(assigns) do
    spinner = spinner_frame(assigns)

    cond do
      busy_status?(assigns.status) ->
        label =
          cond do
            assigns.status == :interrupting -> "stopping…"
            is_binary(assigns.active_tool) -> "running #{assigns.active_tool}"
            true -> "thinking"
          end

        "#{spinner} #{label}"

      is_binary(assigns.active_tool) ->
        "#{spinner} running #{assigns.active_tool}"

      assigns.status == :idle ->
        "○ idle"

      assigns.status == :error and Map.get(assigns, :provider_down?, false) ->
        "✖ provider unavailable"

      assigns.status == :error ->
        "✖ error"

      assigns.status == :interrupted ->
        label =
          cond do
            Map.get(assigns, :budget_prompt) != nil -> "tool budget reached (y/n)"
            Map.get(assigns, :doom_prompt) != nil -> "repeated call (y/n)"
            Map.get(assigns, :question_prompt) != nil -> "the agent asked a question"
            assigns.pending != [] -> "approval needed (y/n)"
            Map.get(assigns, :provider_down?, false) -> "provider unavailable"
            true -> "waiting"
          end

        "⏸ #{label}"

      true ->
        "○ #{assigns.status}"
    end
  end

  defp spinner_frame(assigns) do
    Enum.at(@spinner_frames, rem(Map.get(assigns, :spin_frame, 0), length(@spinner_frames)))
  end

  defp elapsed_seconds(assigns) do
    if spinning?(assigns) do
      now = now_ms()

      cond do
        is_binary(assigns.active_tool) and is_integer(Map.get(assigns, :tool_started_at)) ->
          div(max(now - assigns.tool_started_at, 0), 1000)

        is_integer(Map.get(assigns, :last_activity_at)) ->
          div(max(now - assigns.last_activity_at, 0), 1000)

        true ->
          nil
      end
    end
  end

  defp raw_panel_entries(assigns) do
    entries =
      if Tabs.active_id(assigns.tabs) != nil do
        active_child_panel_entries(assigns.tabs) ++ active_child_stream_entries(assigns.tabs)
      else
        assigns.entries ++ primary_stream_entries(assigns)
      end

    global_expanded? = Map.get(assigns, :tool_output_expanded?, false)
    open_id = Tabs.open_tool_id(assigns.tabs)

    Enum.map(entries, &normalize_panel_entry(&1, global_expanded?, open_id))
  end

  defp panel_entry_for_height(entry, assigns) do
    normalize_panel_entry(
      entry,
      Map.get(assigns, :tool_output_expanded?, false),
      Tabs.open_tool_id(assigns.tabs)
    )
  end

  defp normalize_panel_entry(
         %{role: :tool, content: content} = entry,
         global_expanded?,
         open_id
       )
       when is_binary(content) do
    expanded? = global_expanded? or (is_binary(open_id) and Map.get(entry, :id) == open_id)
    Map.put(entry, :text, tool_text(content, expanded?))
  end

  defp normalize_panel_entry(entry, _global_expanded?, _open_id), do: entry

  defp active_child_stream_entries(tabs) do
    case Tabs.active_child(tabs) do
      {_id, %{stream: stream}} when is_list(stream) ->
        stream
        |> Display.streaming_entries()
        |> Enum.flat_map(&stream_entry/1)

      _ ->
        []
    end
  end

  defp primary_stream_entries(assigns) do
    reasoning = assigns.reasoning |> to_string()
    stream = assigns.stream |> to_string() |> String.trim()

    reasoning_entries =
      case Display.persist_reasoning(reasoning) do
        {:reasoning, shown} -> [%{role: :reasoning, text: shown, id: "__stream-reasoning"}]
        nil -> []
      end

    reasoning_entries
    |> maybe_append_stream_entry(
      :assistant,
      stream,
      Map.get(assigns, :active_agent) || assigns.agent
    )
  end

  defp stream_entry({:reasoning, text}) do
    case Display.persist_reasoning(text) do
      {:reasoning, shown} -> [%{role: :reasoning, text: shown, id: "__child-stream-reasoning"}]
      nil -> []
    end
  end

  defp stream_entry({role, text}),
    do: [%{role: role, text: text, id: "__child-stream-#{role}"}]

  defp maybe_append_stream_entry(entries, _role, "", _agent), do: entries

  defp maybe_append_stream_entry(entries, role, text, nil),
    do: entries ++ [%{role: role, text: text, id: "__stream-#{role}"}]

  defp maybe_append_stream_entry(entries, role, text, agent),
    do: entries ++ [%{role: role, text: text, id: "__stream-#{role}", agent: agent}]

  defp tool_text(content, true), do: Display.cap_lines(content)

  defp tool_text(content, false) do
    case Display.preview(content) do
      {text, 0} -> text
      {text, held_back} -> text <> "\n… #{held_back} more lines (/tools or Ctrl-T to expand)"
    end
  end

  defp note_text(assigns) do
    case Map.get(assigns, :note) do
      nil -> ""
      text -> to_string(text)
    end
  end

  defp stream_preview(assigns) do
    if assigns.mode == :inline do
      case Tabs.active_child(assigns.tabs) do
        {_id, %{stream: [_ | _] = stream}} ->
          stream
          |> Display.streaming_entries()
          |> Enum.map_join(" ", fn {_role, text} -> text end)
          |> preview_text()

        _ ->
          text = if assigns.stream != "", do: assigns.stream, else: assigns.reasoning
          preview_text(text)
      end
    else
      # Panel mode renders the live reasoning/answer as markdown entries
      # in the transcript; the one-line deck row is not a reading surface.
      ""
    end
  end

  defp preview_text(text) do
    text
    |> to_string()
    |> String.replace("\n", " ")
    |> String.slice(-120, 120)
    |> String.trim()
  end

  defp overlay(assigns) do
    cond do
      assigns.file_popup != nil -> :files
      Map.get(assigns, :command_popup) != nil -> :commands
      assigns.palette != nil -> :palette
      Map.get(assigns, :menu_popup) != nil -> :menu
      assigns.pending != [] -> :approval
      assigns.budget_prompt != nil -> :budget
      assigns.doom_prompt != nil -> :doom
      assigns.question_prompt != nil -> :question
      Map.get(assigns, :review) != nil -> :review
      Map.get(assigns, :overlay_lines) != nil -> :text_overlay
      true -> nil
    end
  end

  defp overlay_class(:menu),
    do: "width-full border-rounded border-warning padding-left-1 padding-right-1"

  defp overlay_class(_overlay),
    do:
      "width-full border-rounded border-warning padding-left-1 padding-right-1 padding-top-1 padding-bottom-1"

  defp overlay_title(%{overlay: :files, file_popup: popup}), do: "Files  @#{popup.query}"
  defp overlay_title(%{overlay: :commands, command_popup: popup}), do: "Commands  /#{popup.query}"

  defp overlay_title(%{overlay: :palette, palette: %{kind: :workspace_create} = palette}),
    do: workspace_create_title(palette)

  defp overlay_title(%{overlay: :palette, palette: palette}), do: palette.title
  defp overlay_title(%{overlay: :menu, menu_popup: popup}), do: popup.title

  defp overlay_title(%{overlay: :review, review: review}), do: review_title(review)

  defp overlay_title(%{overlay: :text_overlay, overlay_title_override: title}),
    do: title || "info"

  defp overlay_title(%{overlay: :approval}), do: "Approval required"

  defp overlay_title(%{overlay: :budget, budget_prompt: budget}),
    do: "Turn budget reached (#{budget} rounds)"

  defp overlay_title(%{overlay: :doom, doom_prompt: tool}), do: "Repeated call detected: #{tool}"
  defp overlay_title(%{overlay: :question}), do: "Question from the agent"
  defp overlay_title(_), do: nil

  defp overlay_lines(%{overlay: :files, file_popup: %{loading: true}}), do: ["loading…"]

  defp overlay_lines(%{overlay: :files, file_popup: popup} = assigns) do
    case popup.matches do
      [] ->
        ["(no matches)"]

      matches ->
        visible = overlay_list_rows(assigns, 0)
        start = list_window_start(popup.index, length(matches), visible)

        matches
        |> Enum.with_index()
        |> Enum.slice(start, visible)
        |> Enum.map(fn {path, i} ->
          selected? = i == popup.index

          Dialog.line([
            Dialog.span(
              if(selected?, do: "› ", else: "  "),
              if(selected?, do: "text-accent bold", else: "text-muted")
            ),
            Dialog.span(path, if(selected?, do: "bold text-primary", else: "text-primary"))
          ])
        end)
    end
  end

  defp overlay_lines(%{overlay: :commands, command_popup: popup} = assigns) do
    items = popup.matches
    index = Map.get(popup, :index, 0)

    if items == [] do
      ["(no matching command)"]
    else
      visible = overlay_list_rows(assigns, 0)
      start = list_window_start(index, length(items), visible)

      items
      |> Enum.with_index()
      |> Enum.slice(start, visible)
      |> Enum.map(fn {command, i} ->
        selected? = i == index

        Dialog.line([
          Dialog.span(
            if(selected?, do: "› ", else: "  "),
            if(selected?, do: "text-accent bold", else: "text-muted")
          ),
          Dialog.span(
            command.usage,
            if(selected?, do: "bold text-accent", else: "text-accent")
          ),
          Dialog.span("  —  ", "text-muted"),
          Dialog.span(command.summary, "text-muted")
        ])
      end)
    end
  end

  defp overlay_lines(
         %{overlay: :palette, palette: %{kind: :workspace_create} = palette} = assigns
       ) do
    workspace_create_lines(palette, assigns)
  end

  defp overlay_lines(%{overlay: :palette, palette: %{kind: :sessions} = palette} = assigns) do
    session_palette_lines(palette, assigns)
  end

  defp overlay_lines(%{overlay: :review, review: review} = assigns) do
    cond do
      review == nil ->
        []

      is_nil(review.snapshot) and Map.get(review, :loading?, false) ->
        ["loading review…"]

      is_nil(review.snapshot) and review.error != nil ->
        review_error_lines(review.error)

      is_nil(review.snapshot) ->
        ["(no review data)"]

      true ->
        lines = review.lines
        total = length(lines)
        visible = review_visible_lines(assigns)
        start = review.scroll |> max(0) |> min(max(total - visible, 0))
        window = Enum.slice(lines, start, visible)
        [review_status_line(review, start, length(window), total) | window]
    end
  end

  defp overlay_lines(%{overlay: :palette, palette: palette} = assigns) do
    items = palette.items
    index = Map.get(palette, :index, 0)
    prompt = palette_prompt(palette)

    header =
      case prompt do
        nil ->
          palette
          |> Map.get(:header_lines, [])
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Dialog.normalize_lines()
          |> then(fn lines ->
            if lines == [], do: [], else: lines ++ [Dialog.blank(), Dialog.blank()]
          end)

        prompt ->
          [Dialog.line([Dialog.span(prompt, "text-accent bold")])]
      end

    available = overlay_list_rows(assigns, length(header))
    compact? = Map.get(assigns, :mode) == :inline
    header ++ palette_item_lines(items, index, available, compact?)
  end

  defp overlay_lines(%{overlay: :menu, menu_popup: popup} = assigns) do
    items = Map.get(popup, :items, [])
    index = Map.get(popup, :index, 0)
    visible = menu_visible_lines(assigns)

    if items == [] do
      ["(no commands)"]
    else
      start = list_window_start(index, length(items), visible)

      items
      |> Enum.with_index()
      |> Enum.slice(start, visible)
      |> Enum.map(fn {item, i} ->
        marker = if i == index, do: "›", else: " "
        key = item |> Map.get(:key, "") |> to_string() |> String.pad_trailing(2)
        "#{marker} #{key}  #{Map.get(item, :label, "")}"
      end)
    end
  end

  defp overlay_lines(%{overlay: :approval, pending: pending} = assigns) do
    total = length(pending)
    sandboxes = Map.get(assigns, :sandboxes, [])

    pending
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {call, index} ->
      {id, name, args} = ToolCall.normalize(call)
      args_lines = approval_arg_lines(args)
      target_lines = approval_target_lines(args, sandboxes)
      why = Escalation.reason(args)

      why_lines =
        if why do
          [
            Dialog.line([
              Dialog.span("  why: ", "text-warning"),
              Dialog.span(why, "text-warning")
            ])
          ]
        else
          []
        end

      [
        Dialog.line([
          Dialog.span("#{index}/#{total}", "bold text-warning"),
          Dialog.span("  #{name} ", "bold text-primary"),
          Dialog.span("(#{id})", "text-muted")
        ])
      ] ++ target_lines ++ args_lines ++ why_lines
    end)
    |> Enum.intersperse(Dialog.blank())
  end

  defp overlay_lines(%{overlay: :budget}) do
    [Dialog.line([Dialog.span("Continue with a fresh tool-round budget or wrap up?", "text")])]
  end

  defp overlay_lines(%{overlay: :doom, doom_prompt: tool}) do
    [
      Dialog.line([
        Dialog.span("The model repeated ", "text-warning"),
        Dialog.span(to_string(tool), "bold text-error"),
        Dialog.span(" three rounds in a row.", "text-warning")
      ])
    ]
  end

  # The overlay is the one place the agent's own words are shown, so it is
  # the one place where the width has to be respected literally: every row
  # here is wrapped to the dialog's width instead of being cut at its right
  # edge, and the question text goes through the SAME markdown renderer as
  # the transcript (`Dialog.markdown_lines/2` around `Breeze.Markdown`). The
  # `question` tool's schema has promised markdown since it was written; the
  # overlay used to print the raw string, so `**bold**` reached the human
  # with its asterisks.
  defp overlay_lines(%{overlay: :question, question_prompt: questions} = assigns) do
    # `assigns`, not the term: `question_state/1` reads `term.assigns`, and
    # calling it here would ask this map for its own `:assigns` key.
    qstate =
      Map.get(assigns, :question_state) || initial_question_state(questions) ||
        %{index: 0, selected: [], answers: [], custom: nil, cursor: nil}

    width = min(overlay_text_width(assigns), @question_text_width)
    question = Enum.at(questions, qstate.index) || %{}
    options = Map.get(question, "options") || []
    multiple? = Map.get(question, "multiple") in [true, "true"]

    progress =
      if length(questions) > 1,
        do: "Question #{qstate.index + 1}/#{length(questions)}: ",
        else: ""

    mode = if multiple?, do: " (multi-select)", else: ""

    question_lines =
      (progress <> to_string(Map.get(question, "question", "")) <> mode)
      |> Dialog.markdown_lines(width)
      |> Enum.map(fn line -> Map.put(line, :class, "text") end)

    question_lines =
      case question_lines do
        [first | rest] ->
          [
            Map.put(
              first,
              :spans,
              Enum.map(first.spans, &Map.put(&1, :class, "bold text-primary"))
            )
          ] ++
            rest

        [] ->
          [Dialog.line([Dialog.span(progress <> mode, "bold text-primary")])]
      end

    option_lines =
      options
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {opt, i} ->
        selected? = (i - 1) in qstate.selected
        mark = if selected?, do: "●", else: "○"
        desc = Map.get(opt, "description") || ""

        [
          Dialog.line(
            [
              Dialog.span("#{i}. ", "text-accent bold"),
              Dialog.span(mark <> " ", if(selected?, do: "text-success", else: "text-muted")),
              Dialog.span(
                to_string(Map.get(opt, "label")),
                if(selected?, do: "bold text-success", else: "text")
              )
            ] ++ if(desc == "", do: [], else: [Dialog.span(" — #{desc}", "text-muted")])
          )
        ]
        |> Dialog.wrap_lines(width, indent: 3)
      end)

    custom_mark = if qstate.custom != nil, do: "●", else: "○"

    # The answer itself is a real textarea under this row (see the template),
    # so the overlay owns the label and Breeze's textarea implicit owns the
    # editing: one editor in the product, not two.
    custom_line =
      Dialog.line([
        Dialog.span("0. ", "text-accent bold"),
        Dialog.span(custom_mark <> " ", "text-muted"),
        Dialog.span("your own answer", "text-muted")
      ])

    question_lines ++ [Dialog.blank()] ++ option_lines ++ [custom_line]
  end

  defp overlay_lines(_), do: []

  defp approval_arg_lines(args) do
    items =
      cond do
        is_map(args) -> Map.to_list(args)
        is_nil(args) -> []
        true -> args
      end

    if is_list(items) do
      items
      |> Enum.reject(fn {key, _value} -> to_string(key) == "reason" end)
      |> Enum.flat_map(fn {key, value} -> approval_arg_line(key, value) end)
    else
      [Dialog.line([Dialog.span("  #{inspect(args)}", "text-muted")])]
    end
  end

  # A `command` value is laid out by `CommandText`: the layers of
  # `cd` / `env` / the real command each get their own line, so the part that
  # matters cannot be cut off at the right edge. Every other value stays one
  # truncated line.
  defp approval_arg_line(key, value) do
    label = to_string(key)
    text = approval_value_text(value)

    rendered =
      if String.contains?(text, " ") and byte_size(text) > 40,
        do: CommandText.lines(text),
        else: [String.slice(text, 0, 160)]

    rendered
    |> Enum.with_index()
    |> Enum.map(fn {line, index} ->
      prefix = if index == 0, do: "  #{label}: ", else: "  "

      Dialog.line([
        Dialog.span(prefix, "text-primary"),
        Dialog.span(line, "text")
      ])
    end)
  end

  defp approval_value_text(value) when is_binary(value) do
    if String.contains?(value, "\n"), do: inspect(value), else: value
  end

  defp approval_value_text(value) when is_number(value) or is_atom(value),
    do: to_string(value)

  defp approval_value_text(value), do: inspect(value)

  defp approval_target_lines(args, sandboxes) when is_list(sandboxes) do
    repo =
      cond do
        is_map(args) -> Map.get(args, "repo") || Map.get(args, :repo)
        is_list(args) -> Keyword.get(args, :repo)
        true -> nil
      end

    case repo do
      nil ->
        []

      repo when is_binary(repo) ->
        case Enum.find(sandboxes, fn sandbox ->
               sandbox[:repo] == repo or sandbox[:id] == repo or sandbox[:path] == repo
             end) do
          nil ->
            [
              Dialog.line([
                Dialog.span("  target: ", "text-primary"),
                Dialog.span("#{repo} (unknown sandbox)", "text-warning")
              ])
            ]

          sandbox ->
            label = sandbox[:repo] || sandbox[:id] || repo
            policy = sandbox[:policy_short] || sandbox[:policy] || "unknown"
            branch = if is_binary(sandbox[:branch]), do: " @#{sandbox[:branch]}", else: ""

            [
              Dialog.line([
                Dialog.span("  target: ", "text-primary"),
                Dialog.span("#{label}#{branch}", "bold text-warning"),
                Dialog.span(" · #{policy}", "text-muted")
              ])
            ]
        end

      other ->
        [Dialog.line([Dialog.span("  target: #{inspect(other)}", "text-warning")])]
    end
  end

  defp approval_target_lines(_args, _sandboxes), do: []

  defp palette_item_lines([], _index, _available, _compact?) do
    [Dialog.line([Dialog.span("(no entries)", "text-muted")])]
  end

  defp palette_item_lines(items, index, available, compact?) do
    multi? =
      not compact? and Enum.any?(items, fn item -> Map.get(item, :detail) not in [nil, ""] end)

    available = max(available, 1)
    visible = if multi?, do: max(div(available, 2), 1), else: available
    start = list_window_start(index, length(items), visible)

    items
    |> Enum.with_index()
    |> Enum.slice(start, visible)
    |> Enum.flat_map(fn {item, i} ->
      selected? = i == index

      label_line =
        Dialog.line([
          Dialog.span(
            if(selected?, do: "› ", else: "  "),
            if(selected?, do: "text-accent bold", else: "text-muted")
          ),
          Dialog.span(
            to_string(Map.get(item, :label, "")),
            if(selected?, do: "bold text-primary", else: "text-primary")
          )
        ])

      detail = Map.get(item, :detail)

      if compact? or detail in [nil, ""] do
        [label_line]
      else
        [label_line, Dialog.line([Dialog.span("    " <> to_string(detail), "text-muted")])]
      end
    end)
  end

  defp list_window_start(index, count, visible) do
    centered = index - div(visible, 2)
    centered |> max(0) |> min(max(count - visible, 0))
  end

  defp menu_visible_lines(assigns) do
    case Map.get(assigns, :mode) do
      :panel -> max(panel_transcript_height(assigns) - 5, 1)
      _ -> 5
    end
  end

  defp overlay_list_rows(assigns, reserved) do
    footer_rows = length(overlay_footer_rows(assigns))

    case Map.get(assigns, :mode) do
      :panel -> max(panel_transcript_height(assigns) - 6 - reserved - footer_rows, 1)
      _ -> max(7 - reserved - footer_rows, 1)
    end
  end

  defp overlay_footer_rows(assigns) do
    width = overlay_text_width(assigns)

    assigns
    |> overlay_footer()
    |> Dialog.footer_lines(width)
    |> Enum.map(&Dialog.fit_line(&1, width))
  end

  defp overlay_footer(%{overlay: :palette, palette: %{kind: :sessions} = palette} = assigns) do
    footer_for_mode(assigns, session_picker_keybindings(palette))
  end

  defp overlay_footer(
         %{overlay: :palette, palette: %{kind: :workspace_create} = palette} = assigns
       ) do
    footer_for_mode(assigns, workspace_create_keybindings(palette))
  end

  defp overlay_footer(%{overlay: :palette, palette: %{op: {:filter, _}, kind: kind}} = assigns)
       when kind in [:projects, :workspaces, :transfer, :handoffs, :handoff_target] do
    footer_for_mode(assigns, [
      %{key: "type", label: "filter text"},
      %{key: "Enter", label: "apply"},
      %{key: "Esc", label: "clear"}
    ])
  end

  defp overlay_footer(%{overlay: :palette, palette: %{kind: :projects}} = assigns) do
    footer_for_mode(assigns, [
      %{key: "↑/↓", label: "select"},
      %{key: "Enter", label: "workspaces"},
      %{key: "c", label: "create workspace"},
      %{key: "/", label: "filter"},
      %{key: "Esc", label: "close"}
    ])
  end

  defp overlay_footer(%{overlay: :palette, palette: %{kind: :workspaces}} = assigns) do
    footer_for_mode(assigns, [
      %{key: "↑/↓", label: "select"},
      %{key: "Enter", label: "sessions"},
      %{key: "n", label: "new session"},
      %{key: "c", label: "create"},
      %{key: "/", label: "filter"},
      %{key: "Esc", label: "close"}
    ])
  end

  defp overlay_footer(
         %{overlay: :palette, palette: %{kind: :transfer, operation: operation}} = assigns
       ) do
    footer_for_mode(assigns, [
      %{key: "↑/↓", label: "select target"},
      %{key: "Enter", label: Atom.to_string(operation)},
      %{key: "/", label: "filter"},
      %{key: "Esc", label: "close"}
    ])
  end

  defp overlay_footer(%{overlay: :palette, palette: %{kind: :handoffs}} = assigns) do
    footer_for_mode(assigns, [
      %{key: "↑/↓", label: "select"},
      %{key: "Enter", label: "open"},
      %{key: "/", label: "filter"},
      %{key: "Esc", label: "close"}
    ])
  end

  defp overlay_footer(%{overlay: :palette, palette: %{kind: :handoff_target}} = assigns) do
    footer_for_mode(assigns, [
      %{key: "↑/↓", label: "select target"},
      %{key: "Enter", label: "deliver"},
      %{key: "/", label: "filter"},
      %{key: "Esc", label: "close"}
    ])
  end

  defp overlay_footer(%{overlay: :files} = assigns) do
    footer_for_mode(assigns, [
      %{key: "type", label: "filter"},
      %{key: "↑/↓", label: "select"},
      %{key: "Enter", label: "insert"},
      %{key: "Esc", label: "close"}
    ])
  end

  defp overlay_footer(%{overlay: :commands} = assigns) do
    footer_for_mode(assigns, [
      %{key: "type", label: "filter"},
      %{key: "↑/↓", label: "select"},
      %{key: "Enter", label: "run"},
      %{key: "Esc", label: "restore text"}
    ])
  end

  defp overlay_footer(%{overlay: :palette, palette: %{kind: kind}} = assigns)
       when kind in [:agents, :models, :model_providers, :subagents] do
    footer_for_mode(assigns, [
      %{key: "type", label: "filter"},
      %{key: "↑/↓", label: "select"},
      %{key: "Enter", label: "choose"},
      %{key: "Esc", label: "close"}
    ])
  end

  defp overlay_footer(%{overlay: :approval} = assigns) do
    always =
      if network_request?(Map.get(assigns, :pending, [])),
        do: [%{key: "a", label: "always for this repository"}],
        else: []

    footer_for_mode(
      assigns,
      [%{key: "y", label: "approve"}] ++
        always ++
        [
          %{key: "e", label: "edit"},
          %{key: "n", label: "reject"},
          %{key: "Esc", label: "reject"}
        ]
    )
  end

  defp overlay_footer(%{overlay: :budget} = assigns) do
    footer_for_mode(assigns, [%{key: "y", label: "continue"}, %{key: "n", label: "stop"}])
  end

  defp overlay_footer(%{overlay: :doom} = assigns) do
    footer_for_mode(assigns, [
      %{key: "y", label: "continue"},
      %{key: "n", label: "reject"}
    ])
  end

  defp overlay_footer(%{overlay: :question} = assigns) do
    footer_for_mode(assigns, [
      %{key: "0-9", label: "toggle"},
      %{key: "type", label: "custom"},
      %{key: "Enter", label: "confirm"},
      %{key: "Esc", label: "skip all"}
    ])
  end

  defp overlay_footer(%{overlay: :text_overlay, overlay_title_override: "stats" <> _} = assigns) do
    footer_for_mode(assigns, [%{key: "y", label: "copy"}, %{key: "Esc", label: "close"}])
  end

  defp overlay_footer(
         %{overlay: :text_overlay, overlay_title_override: "dirty working tree"} = assigns
       ) do
    footer_for_mode(assigns, [
      %{key: "y", label: "continue"},
      %{key: "Esc", label: "cancel"}
    ])
  end

  defp overlay_footer(%{overlay: :text_overlay, overlay_title_override: "handoff" <> _} = assigns) do
    footer_for_mode(assigns, [
      %{key: "e", label: "edit"},
      %{key: "r", label: "review"},
      %{key: "d", label: "deliver"},
      %{key: "Esc", label: "close"}
    ])
  end

  defp overlay_footer(%{overlay: :text_overlay} = assigns) do
    footer_for_mode(assigns, [
      %{key: "↑↓/Pg", label: "scroll"},
      %{key: "Esc", label: "close"}
    ])
  end

  defp overlay_footer(%{overlay: :review, review: review} = assigns) do
    keybindings =
      cond do
        Map.get(review, :undoing?) != nil ->
          []

        match?(%Review.Sandbox{}, review.confirm_undo) ->
          [
            %{key: "y", label: "undo #{review.confirm_undo.label}"},
            %{key: "n/Esc", label: "cancel"}
          ]

        Map.get(review, :loading?, false) and is_nil(review.snapshot) ->
          [%{key: "Esc", label: "cancel"}]

        true ->
          [
            %{key: "[ ]", label: "sandbox"},
            %{key: "↑↓/Pg", label: "scroll"},
            %{key: "u", label: "undo"},
            %{key: "r", label: "reload"},
            %{key: "Esc", label: "close"}
          ]
      end

    footer_for_mode(assigns, keybindings)
  end

  defp overlay_footer(_assigns), do: []

  defp footer_for_mode(%{mode: :inline}, _keybindings), do: []
  defp footer_for_mode(_assigns, keybindings), do: keybindings

  defp panel_transcript_height(assigns) do
    screen_height = get_in(assigns, [:breeze, :terminal, :height]) || 24
    screen_width = get_in(assigns, [:breeze, :terminal, :width]) || 80

    %{sidebar?: sidebar_visible?, content: content_width} =
      Sidebar.layout_widths(screen_width, Map.get(assigns, :sidebar_visible?, true))

    tab_rows = if (Tabs.tab_line(assigns.tabs) || "") == "", do: 0, else: 1
    deck_height = deck_height_for(assigns, content_width, tab_rows)
    header_height = if sidebar_visible?, do: 0, else: 1
    max(screen_height - header_height - deck_height, 1)
  end

  defp deck_height_for(assigns, content_width, tab_rows) do
    base = if Map.get(assigns, :debug_visible?, false), do: 9, else: 8
    base + (composer_height(assigns, content_width, tab_rows) - 4)
  end

  defp composer_height(assigns, content_width, tab_rows) do
    text_width = max(content_width - 6, 8)
    needed = composer_line_count(Map.get(assigns, :composer, ""), text_width)
    min_lines = @composer_base_height - @composer_chrome
    max_lines = @composer_max_height - @composer_chrome - tab_rows
    lines = needed |> max(min_lines) |> min(max_lines)
    lines + @composer_chrome + tab_rows
  end

  defp composer_line_count(value, width) do
    value
    |> to_string()
    |> String.split("\n")
    |> Enum.reduce(0, fn line, acc ->
      line_width = BackBreeze.Utils.string_length(line)
      acc + max(div(line_width + width - 1, width), 1)
    end)
  end

  defp fit_overlay_text(text, assigns) do
    text = if is_nil(text), do: "", else: to_string(text)
    width = overlay_text_width(assigns)

    if BackBreeze.Utils.string_length(text) <= width do
      text
    else
      ellipsis =
        text
        |> BackBreeze.String.truncate(max(width - 1, 0))

      ellipsis <> "…"
    end
  end

  defp overlay_text_width(assigns) do
    screen_width = get_in(assigns, [:breeze, :terminal, :width]) || 80

    %{content: main_width} =
      Sidebar.layout_widths(screen_width, Map.get(assigns, :sidebar_visible?, true))

    case Map.get(assigns, :mode) do
      :panel -> max(main_width - 4, 8)
      _ -> max(main_width - 6, 8)
    end
  end

  defp palette_prompt(%{op: {:filter, buf}}), do: "filter: #{buf}"
  defp palette_prompt(%{op: {:search, buf}}), do: "search content: #{buf}"
  defp palette_prompt(%{op: {:rename, id, buf}}), do: "rename #{id} → #{buf}"

  defp palette_prompt(%{op: {:prune, buf}}),
    do: "prune older than N days: #{buf}"

  defp palette_prompt(%{op: {:prune_size, buf}}),
    do: "prune larger than N MB: #{buf}"

  defp palette_prompt(_), do: nil

  defp overlay_hint(%{overlay: :commands}), do: ""
  defp overlay_hint(%{overlay: :files}), do: ""
  defp overlay_hint(%{overlay: :palette, palette: %{kind: :sessions}}), do: ""
  defp overlay_hint(%{overlay: :palette}), do: ""
  defp overlay_hint(%{overlay: :menu}), do: ""

  defp overlay_hint(%{overlay: :review, review: %{undoing?: id}}) when is_binary(id),
    do: "undoing…"

  defp overlay_hint(%{overlay: :review, review: %{confirm_undo: %Review.Sandbox{label: label}}}),
    do: "undo last checkpoint for #{label}?"

  defp overlay_hint(%{overlay: :review, review: %{loading?: true, snapshot: nil}}),
    do: "loading review…"

  defp overlay_hint(%{overlay: :review, review: %{loading?: true}}),
    do: "refreshing review…"

  defp overlay_hint(%{overlay: :review}), do: ""

  defp overlay_hint(%{overlay: :text_overlay}), do: ""
  defp overlay_hint(%{overlay: :approval}), do: ""
  defp overlay_hint(%{overlay: :budget}), do: ""
  defp overlay_hint(%{overlay: :doom}), do: ""
  defp overlay_hint(%{overlay: :question}), do: ""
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

  defp workspace_kind(state) do
    case CodingAgent.Core.Session.State.workspace(state) do
      %Workspace{project: project, topic: topic, gitspace?: gitspace?}
      when is_binary(project) or is_binary(topic) or gitspace? == true ->
        :gitspace

      _ ->
        :directory
    end
  end

  defp workspace_project(state) do
    case CodingAgent.Core.Session.State.workspace(state) do
      %Workspace{project: project} -> project
      _ -> nil
    end
  end

  defp workspace_topic(state) do
    case CodingAgent.Core.Session.State.workspace(state) do
      %Workspace{topic: topic} -> topic
      _ -> nil
    end
  end

  defp active_sandbox_label(state) do
    case CodingAgent.Core.Session.State.sandbox(state) do
      nil -> nil
      sandbox -> CodingAgent.Core.Workspace.Sandbox.label(sandbox)
    end
  end

  defp sandbox_summaries(state) do
    state
    |> CodingAgent.Core.Session.State.sandboxes()
    |> Enum.map(&CodingAgent.Core.Workspace.Sandbox.summary/1)
  end

  defp error_text({:missing_workspace_root, name}),
    do: "workspace #{name || "?"} has no root path"

  defp error_text({:workspace_context_unavailable, %{} = info}) do
    "workspace #{info[:name] || "?"} has #{info[:expected_sandboxes]} member sandbox(es) " <>
      "but only #{info[:found_sandboxes]} could be resolved: the installed Gitspace CLI " <>
      "does not provide `workspace manifest`, and there is no indexed session with this " <>
      "workspace's sandboxes yet"
  end

  defp error_text(reason) when is_binary(reason), do: reason
  defp error_text(reason), do: inspect(reason)

  # -- Session start/attach ----------------------------------------------------

  defp picker_start_root(opts, test_mode?) do
    force? = Keyword.get(opts, :picker, false) in [true, "true"]

    if opts[:resume_id] == nil and opts[:session_id] == nil and
         opts[:initial_prompt] in [nil, ""] and (force? or not test_mode?) do
      workspace = Keyword.get(opts, :workspace) || Workspace.from_root(File.cwd!())
      root = Workspace.root(workspace) || File.cwd!()

      case Store.list_in(workspace) do
        [_ | _] -> {:ok, workspace, root}
        _ -> :none
      end
    else
      :none
    end
  end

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
         {:ok, runtime_env} <- Session.env_for_resume(state),
         {:ok, _pid} <-
           Session.resume(state,
             interactive: true,
             test_mode: test_mode?,
             runtime_env: runtime_env
           ),
         {:ok, live} <- Session.state(full_id) do
      {full_id, live}
    else
      {:error, reason} -> fail_session_start("could not resume #{resume_id}: #{inspect(reason)}")
      _ -> fail_session_start("could not resume #{resume_id}")
    end
  end

  defp start_fresh(opts, test_mode?) do
    case start_session_result(opts, test_mode?) do
      {:ok, state} -> {state.id, state}
      {:error, reason} -> fail_session_start("could not start session: #{inspect(reason)}")
    end
  end

  defp start_session_result(opts, test_mode?) do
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
        runtime_env: Keyword.get(opts, :runtime_env, %{}),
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
        case Session.state(id) do
          {:ok, state} -> {:ok, state}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fail_session_start(message), do: raise(ArgumentError, message)
end
