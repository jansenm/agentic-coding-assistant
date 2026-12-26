# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.UI.Commands do
  @moduledoc """
  The user-visible command surface as DATA (ADR 034).

  One record per command, and ONE source for three consumers:

    * the `/` palette in the composer (filter + run),
    * the ``ctrl-x`` menu (`CodingAgent.UI.Menu` projects the records
      that declare a fast-path ``key``),
    * the ``/help`` popup and the reference page
      (``docs/source/reference/commands.rst``, checked by a drift test).

  A record is a plain map, no TUI state:

    * ``name``     — typed after ``/`` (lowercase, one word),
    * ``summary``  — what it does,
    * ``usage``    — how to invoke it, arguments included,
    * ``action``   — the TUI action atom ``run_menu_action/2`` resolves,
    * ``key``      — the ``ctrl-x`` fast-path letter, or ``nil``,
    * ``arg``      — ``:none`` | ``:optional`` | ``:required`` (a trailing
      token; the command opens its popup when the argument is absent and
      the action supports one),
    * ``category`` — the group shown by ``/help``.

  The registry is pure; it does not know about sessions, the store or
  providers. It answers "what can the human type" and "what action does
  it mean"; the TUI owns what the action DOES.
  """

  alias CodingAgent.UI.Breeze.Dialog

  @typedoc "How a command takes a trailing argument."
  @type arg_mode :: :none | :optional | :required

  @typedoc "One command record."
  @type t :: %{
          name: String.t(),
          summary: String.t(),
          usage: String.t(),
          action: atom(),
          key: String.t() | nil,
          arg: arg_mode(),
          category: String.t()
        }

  @category_order [
    "Sessions",
    "Workspaces",
    "Context & review",
    "Models & agents",
    "Tools & interface",
    "General"
  ]

  @usage_width 18

  @doc """
  Every command, in presentation order, with optional ctrl-x shortcut
  overrides applied (`command name => single letter | ""`).
  """
  @spec all(map()) :: [t()]
  def all(overrides \\ %{}) do
    {commands, _warnings} = apply_key_overrides(overrides)
    commands
  end

  defp default_commands do
    [
      cmd("help", "show all commands", "/help", :help, key: "h", category: "General"),
      cmd("new", "start a fresh session", "/new", :new_session, key: "n", category: "Sessions"),
      cmd(
        "sessions",
        "switch session",
        "/sessions",
        :switch_session,
        key: "s",
        category: "Sessions"
      ),
      cmd(
        "projects",
        "browse Gitspace projects and workspaces",
        "/projects",
        :show_projects,
        category: "Workspaces"
      ),
      cmd(
        "workspaces",
        "browse Gitspace workspaces and their sessions",
        "/workspaces",
        :show_workspaces,
        key: "w",
        category: "Workspaces"
      ),
      cmd(
        "where",
        "show current workspace context and sandboxes",
        "/where",
        :show_workspace,
        category: "Workspaces"
      ),
      cmd(
        "sandbox",
        "show each sandbox's network policy, the repository's request and " <>
          "the recorded grant (`/sandbox revoke [repo]` takes a grant back)",
        "/sandbox [revoke]",
        :show_sandbox,
        arg: :optional,
        category: "Workspaces"
      ),
      cmd(
        "about",
        "application, paths and environment information",
        "/about",
        :show_about,
        category: "Tools & interface"
      ),
      cmd(
        "workspace-new",
        "create a Gitspace workspace",
        "/workspace-new",
        :create_workspace,
        category: "Workspaces"
      ),
      cmd(
        "model",
        "switch model",
        "/model [name]",
        :switch_model,
        key: "m",
        arg: :optional,
        category: "Models & agents"
      ),
      cmd(
        "agent",
        "switch agent",
        "/agent [name]",
        :switch_agent,
        arg: :optional,
        category: "Models & agents"
      ),
      cmd(
        "export",
        "export this session",
        "/export [md|json]",
        :export,
        arg: :optional,
        category: "Sessions"
      ),
      cmd(
        "fork",
        "fork session into another workspace",
        "/fork",
        :fork_session,
        category: "Workspaces"
      ),
      cmd(
        "move",
        "move session to another workspace",
        "/move",
        :move_session,
        category: "Workspaces"
      ),
      cmd(
        "handoff",
        "handoff artifacts and cross-project transfer",
        "/handoff",
        :handoff,
        category: "Workspaces"
      ),
      cmd(
        "review",
        "review diffs and checkpoints per sandbox",
        "/review",
        :show_review,
        category: "Context & review"
      ),
      cmd(
        "undo",
        "restore files to the last checkpoint (one sandbox or all)",
        "/undo [repo]",
        :undo,
        arg: :optional,
        category: "Context & review"
      ),
      cmd(
        "compact",
        "summarize older context now",
        "/compact",
        :compact,
        key: "c",
        category: "Context & review"
      ),
      cmd(
        "stats",
        "where this session's time and money went",
        "/stats",
        :show_stats,
        category: "Context & review"
      ),
      cmd(
        "catalog",
        "refresh the model catalog",
        "/catalog",
        :refresh_catalog,
        category: "Models & agents"
      ),
      cmd(
        "subagents",
        "subagents",
        "/subagents",
        :subagents,
        key: "a",
        category: "Tools & interface"
      ),
      cmd(
        "tools",
        "toggle tool output",
        "/tools",
        :toggle_tool_output,
        key: "t",
        category: "Tools & interface"
      ),
      cmd(
        "sidebar",
        "toggle sidebar",
        "/sidebar",
        :toggle_sidebar,
        key: "p",
        category: "Tools & interface"
      ),
      cmd(
        "debug",
        "toggle debug line",
        "/debug",
        :toggle_debug,
        category: "Tools & interface"
      ),
      cmd(
        "keymaps",
        "show keymaps",
        "/keymaps",
        :show_keymaps,
        key: "k",
        category: "Tools & interface"
      ),
      cmd("quit", "quit", "/quit", :quit, category: "General")
    ]
  end

  @doc """
  Reads `ui.toml [commands]` shortcut overrides.

  Returns `{overrides, warnings}` where `overrides` maps a command name to a
  single lowercase letter or `nil` (empty string removes the shortcut).
  Invalid entries are ignored with a warning.
  """
  @spec load_overrides() :: {%{optional(String.t()) => String.t() | nil}, [String.t()]}
  def load_overrides do
    raw =
      case CodingAgent.Core.UserConfig.load_safe(nil) do
        {:ok, cfg} -> Map.get(cfg.ui, "commands", %{})
        {:error, _reason} -> %{}
      end

    if is_map(raw) do
      validate_overrides(raw, default_commands())
    else
      {%{}, ["ui.toml [commands] must be a table"]}
    end
  end

  @doc """
  Applies shortcut overrides to the registry and returns `{commands, warnings}`.

  Assigning/changing a key is rejected when it collides with another
  command's effective key; remove or reassign the other command in the same
  config first. Empty string removes a shortcut.
  """
  @spec apply_key_overrides(map()) :: {[t()], [String.t()]}
  def apply_key_overrides(overrides) when is_map(overrides) do
    commands = default_commands()
    {explicit, warnings} = validate_overrides(overrides, commands)

    # A key claimed by one explicit assignment conflicts if another command
    # keeps the same key implicitly from its default.
    {accepted, warnings} =
      Enum.reduce(commands, {%{}, warnings}, fn command, {accepted, warns} ->
        case Map.fetch(explicit, command.name) do
          {:ok, nil} ->
            {Map.put(accepted, command.name, nil), warns}

          {:ok, key} when is_binary(key) ->
            cond do
              Enum.any?(accepted, fn {_name, other} -> other == key end) ->
                {accepted,
                 warns ++ ["shortcut #{inspect(key)} for #{command.name} is duplicated; ignored"]}

              other_default_owner(commands, explicit, accepted, command.name, key) != nil ->
                owner = other_default_owner(commands, explicit, accepted, command.name, key)

                {accepted,
                 warns ++
                   [
                     "shortcut #{inspect(key)} for #{command.name} conflicts with #{owner}; ignored"
                   ]}

              true ->
                {Map.put(accepted, command.name, key), warns}
            end

          :error ->
            {accepted, warns}
        end
      end)

    effective =
      Enum.map(commands, fn command ->
        key =
          cond do
            Map.has_key?(accepted, command.name) -> Map.get(accepted, command.name)
            true -> command.key
          end

        %{command | key: key}
      end)

    {effective, warnings}
  end

  defp validate_overrides(raw, commands) do
    known = MapSet.new(commands, & &1.name)

    Enum.reduce(raw, {%{}, []}, fn {raw_name, raw_value}, {acc, warnings} ->
      name = to_string(raw_name)

      cond do
        not MapSet.member?(known, name) ->
          {acc, warnings ++ ["unknown command #{inspect(name)} in [commands]"]}

        is_nil(raw_value) ->
          {Map.put(acc, name, nil), warnings}

        is_binary(raw_value) ->
          value = String.trim(raw_value)

          cond do
            value == "" ->
              {Map.put(acc, name, nil), warnings}

            Regex.match?(~r/^[A-Za-z]$/, value) ->
              {Map.put(acc, name, String.downcase(value)), warnings}

            true ->
              {acc,
               warnings ++ ["invalid shortcut #{inspect(raw_value)} for command #{name}; ignored"]}
          end

        true ->
          {acc,
           warnings ++ ["invalid shortcut #{inspect(raw_value)} for command #{name}; ignored"]}
      end
    end)
  end

  defp other_default_owner(commands, explicit, accepted, name, key) do
    Enum.find_value(commands, fn other ->
      cond do
        other.name == name ->
          nil

        Map.has_key?(accepted, other.name) ->
          nil

        Map.has_key?(explicit, other.name) and Map.get(explicit, other.name) != key ->
          nil

        other.key == key ->
          other.name

        true ->
          nil
      end
    end)
  end

  defp cmd(name, summary, usage, action, opts) do
    %{
      name: name,
      summary: summary,
      usage: usage,
      action: action,
      key: Keyword.get(opts, :key),
      arg: Keyword.get(opts, :arg, :none),
      category: Keyword.get(opts, :category, "General")
    }
  end

  @doc "The command named `name`, or nil."
  @spec resolve(String.t()) :: t() | nil
  def resolve(name) when is_binary(name), do: Enum.find(all(), &(&1.name == name))

  @doc """
  Commands whose name or summary contains `query` (case-insensitive),
  sorted alphabetically by name for the `/` palette. The empty query lists
  everything. Only the first token is matched by NAME, so ``/model qw``
  still offers ``model`` (the rest is its argument).
  """
  @spec filter(String.t(), map()) :: [t()]
  def filter(query, overrides \\ %{}) do
    q = query |> String.trim() |> String.downcase()
    name_token = q |> String.split(" ", parts: 2) |> hd()

    all(overrides)
    |> Enum.filter(fn c ->
      q == "" or String.starts_with?(c.name, name_token) or String.contains?(c.summary, q)
    end)
    |> Enum.sort_by(& &1.name)
  end

  @doc """
  Parses a composer input as a command invocation.

  Returns ``{:command, record, args}`` when the trimmed input starts with
  ``/`` and names a known command (``args`` is the rest, split on
  whitespace), else ``:text``. A lone ``/`` or an unknown name is
  ``:text`` — the input stays a normal message rather than vanishing.
  """
  @spec parse(String.t()) :: {:command, t(), [String.t()]} | :text
  def parse(input) when is_binary(input) do
    trimmed = String.trim(input)

    with "/" <> rest <- trimmed,
         [name | args] <- String.split(rest, ~r/\s+/, trim: true),
         %{} = record <- resolve(name) do
      {:command, record, args}
    else
      _ -> :text
    end
  end

  @doc """
  The command rows shown in the ``ctrl-x`` menu: every registry record,
  alphabetically by name. Records with a fast-path ``key`` stay reachable
  by letter; unkeyed records are navigable with arrows/Enter.
  """
  @spec menu_commands(map()) :: [t()]
  def menu_commands(overrides \\ %{}), do: Enum.sort_by(all(overrides), & &1.name)

  @doc """
  Commands grouped for ``/help``: registry order by category, sorted
  alphabetically inside each group.
  """
  @spec categorized(map()) :: [{String.t(), [t()]}]
  def categorized(overrides \\ %{}) do
    grouped = Enum.group_by(all(overrides), & &1.category)

    @category_order
    |> Enum.map(fn category ->
      commands = grouped |> Map.get(category, []) |> Enum.sort_by(& &1.name)
      {category, commands}
    end)
    |> Enum.reject(fn {_category, commands} -> commands == [] end)
  end

  @doc "The styled lines for ``/help``, grouped by category."
  @spec help_lines(map()) :: [Dialog.line()]
  def help_lines(overrides \\ %{}) do
    categorized(overrides)
    |> Enum.with_index()
    |> Enum.flat_map(fn {{category, commands}, index} ->
      spacer = if index == 0, do: [], else: [Dialog.blank()]
      heading = Dialog.line([Dialog.span(category, "bold text-accent")])

      rows =
        Enum.map(commands, fn command ->
          key =
            if is_binary(command.key),
              do: Dialog.span("  ctrl-x #{command.key}", "text-muted"),
              else: Dialog.span("", nil)

          Dialog.line([
            Dialog.span("  ", nil),
            Dialog.span(String.pad_trailing(command.usage, @usage_width), "text-primary"),
            Dialog.span("  ", nil),
            Dialog.span(command.summary, "text"),
            key
          ])
        end)

      spacer ++ [heading | rows]
    end)
  end
end
