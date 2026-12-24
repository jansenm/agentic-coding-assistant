# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Session.Scratch do
  @moduledoc """
  The per-session scratch directory (ADR 022): the host directory that the
  sandbox binds over `/tmp`, so `/tmp` is persistent **within a session**
  but still gone after a reboot.

  The path rule lives here, once:

    * single-sandbox compatibility: ``<tmp>/coding-agent/<session-id>/``
      (including a legacy sandbox id ``"local"``);
    * multi-sandbox: ``<tmp>/coding-agent/<session-id>/<sandbox-id>/`` for
      EVERY sandbox, including one named ``"local"``, so a member scratch
      directory is never the parent of its siblings;
    * later bindings (after Move): a sibling namespace
      ``<tmp>/coding-agent/.bindings/<session-id>/<binding-id>/<sandbox-id>/``
      so old and new bindings never nest inside each other. The leading dot
      keeps the namespace outside the session-id grammar (session ids start
      with an alphanumeric), so a session literally named ``bindings`` can
      never own or delete every binding scratch tree.

  Segment values are validated: empty/relative/separator-bearing ids are
  rejected instead of being joined into a path. Elixir's
  ``System.tmp_dir!/0`` already honours a set ``$TMPDIR`` and falls back
  to ``/tmp``, exactly the ADR's rule, so we do not re-read the
  environment.

  The directory is created lazily by ``Bwrap.wrap/2`` on the first
  confined call and removed by the session lifecycle verbs
  (``Store.delete/1``, ``Store.prune``, ``Store.rename/2``) — never by an
  OS timer. A session resumed after a reboot finds it empty, which is
  precisely ``/tmp`` semantics.
  """

  @app "coding-agent"
  @bindings_namespace ".bindings"

  @doc "The parent directory of all session scratch dirs (`<tmp>/coding-agent`)."
  @spec base_dir() :: String.t()
  def base_dir, do: Path.join(System.tmp_dir!(), @app)

  @doc "The legacy single-sandbox scratch directory for a session id."
  @spec path(String.t()) :: String.t()
  def path(id) when is_binary(id) do
    Path.join(base_dir(), validate_segment!(id, "session id"))
  end

  @doc """
  The scratch directory for one session and member sandbox.

  A non-nil sandbox id always gets its own `<base>/<session-id>/<sandbox-id>`
  directory; pass `legacy: true` only for a true single-sandbox session with
  sandbox id `"local"` to keep the historical `<base>/<session-id>` path.
  """
  @spec path(String.t(), String.t() | nil, keyword()) :: String.t()
  def path(id, sandbox_id, opts \\ [])

  def path(id, nil, _opts), do: path(id)

  def path(id, sandbox_id, opts) when is_binary(id) and is_binary(sandbox_id) do
    session_id = validate_segment!(id, "session id")

    if sandbox_id == "local" and Keyword.get(opts, :legacy, false) do
      Path.join(base_dir(), session_id)
    else
      sandbox = validate_segment!(sandbox_id, "sandbox id")
      Path.join([base_dir(), session_id, sandbox])
    end
  end

  @doc """
  The scratch directory for one session + binding + sandbox.

  The first binding keeps the historical single-sandbox/per-sandbox layout
  (compatibility); every later binding (a Move) gets a sibling namespace
  under `<base>/.bindings/<session-id>/<binding-id>/<sandbox-id>` so it is
  never nested inside the legacy `<base>/<session-id>` scratch tree (a
  single-sandbox first binding uses exactly that directory). The leading
  dot keeps the top-level namespace out of the valid session-id grammar.
  """
  @spec for_binding(
          String.t(),
          String.t() | nil,
          String.t() | nil,
          keyword()
        ) :: String.t()
  def for_binding(id, binding_id, sandbox_id, opts \\ []) when is_binary(id) do
    cond do
      Keyword.get(opts, :first_binding, true) ->
        path(id, sandbox_id, legacy: Keyword.get(opts, :single_sandbox, false))

      is_binary(binding_id) ->
        binding_path(id, binding_id, sandbox_id || "local")

      true ->
        path(id, sandbox_id, legacy: Keyword.get(opts, :single_sandbox, false))
    end
  end

  @doc "The per-binding scratch directory used after a Move (or a later binding)."
  @spec binding_path(String.t(), String.t(), String.t()) :: String.t()
  def binding_path(id, binding_id, sandbox_id)
      when is_binary(id) and is_binary(binding_id) and is_binary(sandbox_id) do
    Path.join([
      base_dir(),
      @bindings_namespace,
      validate_segment!(id, "session id"),
      validate_segment!(binding_id, "binding id"),
      validate_segment!(sandbox_id, "sandbox id")
    ])
  end

  @doc "The parent directory of all binding-scoped scratch for one session."
  @spec bindings_root(String.t()) :: String.t()
  def bindings_root(id) when is_binary(id) do
    Path.join([base_dir(), @bindings_namespace, validate_segment!(id, "session id")])
  end

  @doc "Removes a session's legacy and binding-scoped scratch trees (best effort)."
  @spec remove_session(String.t()) :: :ok
  def remove_session(id) when is_binary(id) do
    remove(path(id))
    remove(bindings_root(id))
    :ok
  end

  @doc "Moves both the legacy and binding-scoped scratch trees on rename."
  @spec move_session(String.t(), String.t()) :: :ok
  def move_session(old_id, new_id) when is_binary(old_id) and is_binary(new_id) do
    move(path(old_id), path(new_id))
    move(bindings_root(old_id), bindings_root(new_id))
    :ok
  end

  @doc """
  The scratch directory implied by a tool scope, or `nil` when the sandbox
  carries no session id (the no-op default and bare test scopes) — in which
  case the sandbox keeps its ephemeral tmpfs `/tmp`.

  The legacy path is used only when the scope carries one sandbox (or no
  sandbox list at all); a multi-sandbox scope always gets per-sandbox
  directories. One rule for the three profile builders (`Shell`, `Git`,
  `Tools`).
  """
  @spec from_scope(map()) :: String.t() | nil
  def from_scope(%{session_id: id} = scope) when is_binary(id) and id != "" do
    sandboxes = Map.get(scope, :sandboxes)
    legacy? = not (is_list(sandboxes) and length(sandboxes) > 1)

    path(id, Map.get(scope, :sandbox_id), legacy: legacy?)
  end

  def from_scope(_scope), do: nil

  @doc """
  Creates the scratch directory (mode 0700) if it does not exist.
  Idempotent — safe to call on every confined invocation.
  """
  @spec ensure(String.t()) :: {:ok, String.t()} | {:error, term()}
  def ensure(dir) when is_binary(dir) do
    with :ok <- File.mkdir_p(dir) do
      # best effort: privacy within /tmp is nice but a chmod failure on an
      # exotic filesystem must not fail the tool call
      _ = File.chmod(dir, 0o700)
      {:ok, dir}
    end
  end

  @doc "Removes a session's scratch directory (best effort)."
  @spec remove(String.t()) :: :ok
  def remove(dir) when is_binary(dir) do
    _ = File.rm_rf(dir)
    :ok
  end

  @doc """
  Moves a session's scratch directory when the session is renamed. A
  missing source is fine (scratch is created lazily, so most sessions
  have none).
  """
  @spec move(String.t(), String.t()) :: :ok
  def move(old_dir, new_dir) when is_binary(old_dir) and is_binary(new_dir) do
    case File.rename(old_dir, new_dir) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, _reason} -> :ok
    end
  end

  @doc "Whether a value is a safe single path segment (id validation helper)."
  @spec valid_segment?(term()) :: boolean()
  def valid_segment?(value) when is_binary(value) do
    value not in ["", ".", "..", @bindings_namespace] and
      not String.contains?(value, ["/", "\\", <<0>>])
  end

  def valid_segment?(_value), do: false

  defp validate_segment!(value, label) do
    cond do
      not is_binary(value) or value in ["", ".", "..", @bindings_namespace] ->
        raise ArgumentError,
              "#{label} must be a non-empty, non-relative path segment: #{inspect(value)}"

      String.contains?(value, ["/", "\\", <<0>>]) ->
        raise ArgumentError,
              "#{label} must not contain path separators: #{inspect(value)}"

      true ->
        value
    end
  end
end
