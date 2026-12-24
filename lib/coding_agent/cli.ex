# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.CLI do
  @moduledoc """
  The one entry point behind `mix tui` in a checkout and the OTP release.

  `mix tui` starts the application with `Mix.Task.run("app.start", [])` and
  calls `run/2` with its arguments. A release starts the application through
  `CodingAgent.Application.start/2`, which calls `run/2` with the plain
  arguments (`config/runtime.exs` sets `:run_cli` for `:prod` only). Both
  then do the same work:

    * select the mode: TUI (default) or headless service (`service`
      subcommand or `CODING_AGENT_MODE=service`, phase 02 step 3);
    * **TUI:** reset a terminal a predecessor may have left dirty, move the
      logger off stdout — it paints over the terminal UI, select the store,
      check that a model is configured, start the Breeze-native TUI and wait
      for it;
    * **service:** select the store and run `CodingAgent.Service.run/2` (node
      transport + runtime file + session rehydration, no terminal, logger
      stays on the VM/journald stream).

  `reset_terminal/0` is public because a hard halt must not happen while
  the terminal is still owned by the TUI.
  """

  @doc """
  Run the TUI or service and take the VM down when it stops.

  `:halt` is injectable for tests (`halt.(code)`); production passes
  `&System.halt/1`. `:service_runner` is the test seam for the service mode
  entry point (default `&CodingAgent.Service.run/2`).
  """
  @spec run([String.t()], keyword()) :: any()
  def run(argv, opts \\ []) do
    # The release start script hands Elixir `--no-halt -- <our args>`;
    # plain arguments arrive here including both markers. Strip the release
    # prefix before OptionParser sees a literal `--` (which would end its
    # option parsing), while leaving explicit user arguments untouched.
    argv = strip_release_markers(argv)
    halt = Keyword.get(opts, :halt, &System.halt/1)

    if argv in [["help"], ["--help"], ["-h"]] do
      IO.puts(help_text())
      halt.(0)
    else
      case mode(argv) do
        {:service, argv} ->
          run_service(argv, halt, opts)

        {:tui, argv} ->
          run_tui(argv, halt)
      end
    end
  end

  @doc "The CLI usage text shown by `--help` / `help`."
  @spec help_text() :: String.t()
  def help_text do
    """
    Usage:
      coding_agent [OPTIONS] [PROMPT]
      coding_agent service [OPTIONS]
      mix tui [OPTIONS] [PROMPT]
      mix tui service [OPTIONS]

    Starts the Breeze TUI by default (embedded sessions). The `service`
    subcommand runs the headless session service instead.

    Options:
      -h, --help                    show this help and exit
      -r, --resume <id>             resume a persisted session (prefix allowed)
          --agent <name>            start with this primary agent
          --store <name|path>       select the session store
          --workspace-manifest <p>  use this gitspace workspace manifest JSON
          --inline                  use inline scrollback instead of panel mode
          --breeze                  accepted no-op (Breeze is the only UI)
          --runtime-file <path>     service mode: node runtime file override

    Environment:
      AGENT_STORE, CODING_AGENT_MODE=service,
      CODING_AGENT_WORKSPACE_MANIFEST, GITSPACE_* context.

    In the TUI: Ctrl+Enter or Shift+Enter sends, Enter adds a newline.
    PageUp/PageDown scroll the panel transcript; F10 quits; Esc twice
    quits when idle.
    """
  end

  @doc false
  @spec mode([String.t()], String.t() | nil) ::
          {:service | :tui, [String.t()]}
  def mode(argv, env_mode \\ System.get_env("CODING_AGENT_MODE")) do
    case argv do
      ["service" | rest] ->
        {:service, rest}

      _ ->
        if String.downcase(to_string(env_mode || "")) == "service",
          do: {:service, argv},
          else: {:tui, argv}
    end
  end

  defp parse_options(argv) do
    case OptionParser.parse(argv,
           strict: [
             help: :boolean,
             resume: :string,
             agent: :string,
             store: :string,
             workspace_manifest: :string,
             # service-mode runtime file override (tests / custom installs)
             runtime_file: :string,
             # opt into the inline-scrollback renderer instead of the fixed panel
             inline: :boolean,
             # accepted no-op from the opt-in migration period
             breeze: :boolean
           ],
           aliases: [r: :resume, h: :help]
         ) do
      {parsed, args, []} -> {:ok, parsed, args}
      {_parsed, _args, invalid} -> {:error, invalid}
    end
  end

  defp invalid_option_error(invalid) do
    rendered =
      Enum.map_join(invalid, ", ", fn
        {switch, nil} -> switch
        {switch, value} -> "#{switch} #{value}"
      end)

    "coding_agent: unknown or invalid option(s): #{rendered}\n\n" <> help_text()
  end

  defp run_service(argv, halt, opts) do
    case parse_options(argv) do
      {:error, invalid} ->
        IO.puts(:stderr, invalid_option_error(invalid))
        halt.(2)

      {:ok, parsed, _args} ->
        if Keyword.get(parsed, :help, false) do
          IO.puts(help_text())
          halt.(0)
        else
          # Pin the store before the service rehydrates sessions.
          CodingAgent.Core.Config.select_store!(parsed[:store])

          service_opts =
            [store: parsed[:store], runtime_path: parsed[:runtime_file]]
            |> Enum.reject(fn {_key, value} -> is_nil(value) end)

          runner = Keyword.get(opts, :service_runner, &CodingAgent.Service.run/2)
          runner.(service_opts, halt)
        end
    end
  end

  defp run_tui(argv, halt) do
    case parse_options(argv) do
      {:error, invalid} ->
        IO.puts(:stderr, invalid_option_error(invalid))
        halt.(2)

      {:ok, parsed, args} ->
        if Keyword.get(parsed, :help, false) do
          IO.puts(help_text())
          halt.(0)
        else
          reset_terminal()
          install_log_handler()
          run_tui_with_options(parsed, args, halt)
        end
    end
  end

  defp run_tui_with_options(parsed, args, halt) do
    # Pin the store before the TUI mounts: the picker, the log path and
    # every session read `Store.path/0` (the flag, else AGENT_STORE/config).
    CodingAgent.Core.Config.select_store!(parsed[:store])

    prompt =
      case args do
        [p] -> p
        _ -> nil
      end

    case resolve_workspace(parsed) do
      {:error, reason} ->
        IO.puts(:stderr, format_workspace_error(reason))
        halt.(1)

      {:ok, context} ->
        snapshot =
          CodingAgent.Core.Config.snapshot(
            context.workspace,
            List.first(context.sandboxes)
          )

        if CodingAgent.Core.Config.model(snapshot) == nil do
          IO.puts(:stderr, CodingAgent.Core.Config.no_model_message())
          halt.(1)
        else
          # `--breeze` / CODING_AGENT_UI=breeze are accepted as no-ops from
          # the opt-in migration period: Breeze is the only UI now.
          run_breeze(
            [
              initial_prompt: prompt,
              workspace: context.workspace,
              sandboxes: context.sandboxes,
              runtime_env: Map.get(context, :env, %{}),
              model: CodingAgent.Core.Config.model(snapshot),
              agent: parsed[:agent] || "build",
              mode: if(parsed[:inline], do: :inline, else: :panel)
            ]
            |> maybe_resume(parsed[:resume]),
            halt
          )
        end
    end
  end

  defp strip_release_markers(["--no-halt", "--" | rest]), do: rest
  defp strip_release_markers(["--no-halt" | rest]), do: rest
  defp strip_release_markers(argv), do: argv

  @doc false
  @spec resolve_workspace(keyword()) ::
          {:ok, CodingAgent.Core.Workspace.Resolver.resolved()} | {:error, term()}
  def resolve_workspace(parsed) do
    opts =
      case parsed[:workspace_manifest] do
        nil -> [cwd: File.cwd!()]
        path -> [cwd: File.cwd!(), manifest_path: path]
      end

    CodingAgent.Core.Workspace.Resolver.resolve(opts)
  end

  defp format_workspace_error(%{message: message} = error) do
    hint =
      case Map.get(error, :hint) do
        text when is_binary(text) and text != "" -> "\n#{text}"
        _ -> ""
      end

    "workspace context error (#{Map.get(error, :code)}): #{message}#{hint}"
  end

  defp format_workspace_error(reason), do: "workspace context error: #{inspect(reason)}"

  # Console logging paints OVER the alternate screen: every warning
  # corrupts the diff-rendered frame (found live: req_llm transport retries
  # dumped raw logs over the transcript, status line and input box). The TUI
  # owns the screen while it runs — logs go to a file instead.
  defp install_log_handler do
    log_path = log_path()
    :logger.remove_handler(:default)

    :logger.add_handler(:coding_agent_tui, __MODULE__.Handler, %{
      config: %{file: log_path, type: :raw}
    })

    IO.puts("logs: #{log_path}")
  end

  # Leave whatever state a crashed predecessor left behind, then clear.
  # Ordered: disable the input modes first, then leave the alternate
  # screen (which restores the original screen content and cursor), then
  # clear it as a belt-and-braces for a terminal that ignored one of the
  # sequences. Written to the controlling tty (`/dev/tty`) so it lands
  # even when stdout is redirected; best-effort — a terminal that is
  # already clean just sees harmless no-ops.
  #
  #   ?1000l ?1002l ?1003l ?1006l  disable mouse reporting (all modes)
  #   ?1004l                      disable focus reporting
  #   ?2004l                      disable bracketed paste
  #   ?1049l                      leave alternate screen
  #   ?25h                        show the cursor
  #   ESC[2J ESC[H                clear screen, home
  @doc """
  Reset a terminal that a crashed predecessor left in the alternate screen,
  raw mode and mouse capture. Best effort; safe when there is no tty.
  """
  @spec reset_terminal() :: :ok
  def reset_terminal do
    case File.open("/dev/tty", [:write, :raw]) do
      {:ok, tty} ->
        IO.binwrite(
          tty,
          "\e[?1000l\e[?1002l\e[?1003l\e[?1006l\e[?1004l\e[?2004l\e[?1049l\e[?25h\e[2J\e[H"
        )

        File.close(tty)

      {:error, _} ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp maybe_resume(opts, nil), do: opts
  defp maybe_resume(opts, id), do: Keyword.put(opts, :resume_id, id)

  @doc false
  @spec breeze_server_options(keyword(), (map(), term() -> {:stop, term()})) :: keyword()
  def breeze_server_options(start_opts, quit) do
    start_opts = Keyword.put_new(start_opts, :mode, :panel)
    inline? = Keyword.get(start_opts, :mode) == :inline

    screen_opts =
      if inline?,
        do: [screen: :inline, inline_height: :auto],
        else: [screen: :fullscreen]

    [
      view: CodingAgent.UI.BreezeTui,
      start_opts: start_opts,
      global_keybindings: [{"F10", "Quit", quit}],
      mouse: false,
      # Breeze draws its own composer cursor; keeping the terminal cursor
      # visible leaves a second, stale cursor at the inline origin.
      hide_cursor: true
    ] ++ screen_opts
  end

  defp run_breeze(opts, halt) do
    quit = fn _event, term -> {:stop, term} end

    result =
      Breeze.Server.run(breeze_server_options(opts, quit))

    case result do
      :ok ->
        halt.(0)

      {:error, reason} ->
        IO.puts(:stderr, "TUI failed: #{inspect(reason)}")
        halt.(1)
    end
  end

  defp log_path do
    dir = CodingAgent.Core.Config.state_dir()
    File.mkdir_p!(dir)
    Path.join(dir, "tui.log")
  end

  # Minimal :logger file handler (OTP logger, not the deprecated
  # Logger backends): one line per event, no truncation games.
  defmodule Handler do
    @moduledoc false

    # `msg` is NEVER a bare binary: OTP hands a handler one of
    # `{:string, chardata}`, `{format, args}` or `{:report, term}`. The old
    # `is_binary/1` guard matched none of them, so every event went through
    # `~p` — and `~p` renders a binary as text only while every byte is
    # printable-latin1. A single UTF-8 continuation byte (128..191) flips it
    # to a comma-separated byte list: the context warning's em dash
    # (226,128,148) turned one line into nineteen. Dispatch on the shapes
    # that exist and render text as text.
    #
    # Two promises this keeps. One PHYSICAL line per event: `~p` also wraps
    # at a fixed column, and a message may carry newlines of its own — both
    # are escaped. And it never raises: OTP REMOVES a raising handler
    # (`removed_failing_handler`), after which the TUI logs nowhere at all.
    def log(event, %{config: %{file: file}}) do
      File.write(file, [ts(), " [", level(event[:level]), "] ", message(event[:msg]), "\n"], [
        :append
      ])

      :ok
    rescue
      e ->
        File.write(
          file,
          "#{ts()} [error] tui log handler failed: #{Exception.message(e)}\n",
          [:append]
        )

        :ok
    end

    defp message(msg) do
      case msg do
        {:string, text} -> text(text)
        {format, args} when is_list(args) -> text(:io_lib.format(format, args))
        other -> inspect(other, limit: :infinity, printable_limit: :infinity)
      end
    rescue
      # a malformed format string must not cost the event
      _ -> inspect(msg, limit: :infinity, printable_limit: :infinity)
    end

    # chardata — a binary, a charlist or arbitrarily nested — to one UTF-8
    # binary. `characters_to_binary/1` returns the part it could convert for
    # invalid UTF-8; render that remainder as a byte string rather than
    # dropping the event.
    defp text(chardata) do
      case :unicode.characters_to_binary(chardata) do
        bin when is_binary(bin) -> one_line(bin)
        {_error, _converted, rest} -> inspect(rest)
      end
    end

    defp one_line(bin) do
      bin
      |> :binary.replace("\r", "\\r", [:global])
      |> :binary.replace("\n", "\\n", [:global])
    end

    defp level(level), do: to_string(level)

    defp ts, do: Calendar.strftime(NaiveDateTime.local_now(), "%H:%M:%S")
  end
end
