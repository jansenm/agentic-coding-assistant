# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.Sandbox.Identity do
  @moduledoc """
  The id the confined child runs as, and the `/etc/passwd` that explains it.

  A bubblewrap user namespace maps exactly one id — the caller's — so every
  other owner in the filesystem has no mapping at all and the kernel reports
  it as the overflow id, 65534. Measured in a child created with plain
  `--unshare-all`:

      $ stat -c '%u:%g %a %n' /etc/shadow /usr/bin/ssh /home/mjansen/.ssh/config
      65534:65534 640 /etc/shadow
      65534:65534 755 /usr/bin/ssh
      1000:1000   644 /home/mjansen/.ssh/config

  That number is not cosmetic. A program that asks "is this root's, or
  mine?" gets the same answer for *both*, and OpenSSH settles the question
  by refusing the file: `Bad owner or permissions on
  /usr/etc/ssh/ssh_config.d/50-suse.conf`, rc 255, before the network. Every
  `git push` over `git@…` dies on it.

  Mapping host root from inside is not possible — it needs `CAP_SETUID`
  over uid 0 in the parent namespace, and `/etc/subuid` only lends ids from
  100000 up — and an idmapped mount needs `CAP_SYS_ADMIN` (`mount: … must be
  superuser` even with `--cap-add CAP_SYS_ADMIN`). What *is* possible is to
  move the child TO the number the files already display: with `getuid()`
  equal to the overflow id, `st_uid == getuid()` holds for every host-owned
  file, which is exactly the test ssh makes.

  ## Nothing is widened by this

  Access is decided by the kernel from the *real* kuid, not from the id the
  child is shown. Measured with `--uid 65534`:

      cat /etc/shadow                     → Permission denied
      cat ~/.cache/mine600   (own, 0600) → mine
      grep CapEff /proc/self/status      → 0000000000000000
      chown 0 .                          → Read-only file system
      echo x > .uidtest; ls -ln .uidtest → 1000:1000 on the host

  A file written inside the sandbox still belongs to the caller, so a commit
  is still the caller's, and the host's `sudo`/setuid tools stay unusable
  (they need to become root, and root was never mapped).

  ## What it costs

  Inside the sandbox the owner *number* stops carrying information: host
  root and the caller are both 65534, so `ls -l` can no longer say "this is
  mine" and "this is root's" apart. For reading that is the point. For
  anything that uses ownership as an input — `git`'s `safe.directory` check
  is the one this module knows of — it is wrong, and it is wrong in the safe
  direction: git sees every repository as owned by someone else and lets it
  pass, where today it sees the caller's own checkout as owned by the
  overflow id and would refuse it if it ever stopped trusting `$HOME`.

  ## Why the passwd rewrite

  `getpwuid(65534)` is `nobody`, whose home is `/var/lib/nobody`. Anything
  that resolves `~` from the passwd database rather than from `$HOME` — ssh
  among them — then looks in the wrong place, and the uid change alone is
  not enough: measured, `git ls-remote` reports `Host key verification
  failed`, because `~/.ssh/known_hosts` resolved to `/var/lib/nobody/.ssh/`.
  So the child also gets a `/etc/passwd` whose overflow entry names the
  caller's home: the host's file byte for byte, with that one line's home
  field replaced.

  `prepare/1` writes it under the harness's own state directory, which the
  sandbox sees READ-ONLY (the whole filesystem is `--ro-bind / /`), and
  rewrites it only when the content changed. When `/etc/passwd` cannot be
  read or `HOME` is unset it returns `:none` and the caller keeps the older
  behaviour — one id mapped, ssh broken — rather than a child that resolves
  `~` to nobody's home.
  """

  @typedoc """
  What the child needs to run as the overflow id: the id, and the passwd
  file to bind over `/etc/passwd`.
  """
  @type t :: {:overflow, pos_integer(), pos_integer(), String.t()}

  # The value the kernel reports for an owner with no mapping
  # (`/proc/sys/kernel/overflowuid`). Read here rather than queried: the
  # child's own uid_map is one width-one range, so this is what any other
  # owner displays, and a host that changed it would change it for both.
  @uid 65534
  @gid 65534

  @passwd "/etc/passwd"
  @dir "sandbox"
  @passwd_file "passwd"

  @doc "The overflow id, as the sandbox shows it."
  @spec uid() :: pos_integer()
  def uid, do: @uid

  @doc "The overflow group id, as the sandbox shows it."
  @spec gid() :: pos_integer()
  def gid, do: @gid

  @doc """
  Prepares the child identity, or `:none` when it cannot be prepared.

  `state_dir` defaults to `Config.state_dir/0`; it is a parameter so a test
  writes its file somewhere it owns.
  """
  @spec prepare(String.t() | nil) :: t() | :none
  def prepare(state_dir \\ nil) do
    with home when is_binary(home) and home != "" <- System.get_env("HOME"),
         {:ok, passwd} <- File.read(@passwd),
         {:ok, path} <-
           write(state_dir || CodingAgent.Core.Config.state_dir(), render(passwd, home)) do
      {:overflow, @uid, @gid, path}
    else
      _ -> :none
    end
  end

  @doc """
  The passwd text for a child running as the overflow id: `passwd` with the
  overflow entry's home set to `home`.

  An entry appears if the host has none (a host that renamed the overflow
  user still needs `getpwuid` to answer with a home).
  """
  @spec render(String.t(), String.t()) :: String.t()
  def render(passwd, home) when is_binary(passwd) and is_binary(home) do
    lines = String.split(passwd, "\n", trim: false)

    {lines, found?} =
      Enum.map_reduce(lines, false, fn line, found? ->
        if overflow?(line) do
          {set_home(line, home), true}
        else
          {line, found?}
        end
      end)

    lines = if found?, do: lines, else: lines ++ [entry(home)]
    Enum.join(lines, "\n")
  end

  defp overflow?(line) do
    case String.split(line, ":") do
      [_name, _password, uid, _gid | _rest] -> uid == Integer.to_string(@uid)
      _ -> false
    end
  end

  defp set_home(line, home) do
    fields = String.split(line, ":")

    fields
    |> List.replace_at(5, home)
    |> Enum.join(":")
  end

  defp entry(home) do
    "nobody:x:#{@uid}:#{@gid}:Kernel Overflow User:#{home}:/usr/sbin/nologin"
  end

  # Written only when it differs: every sandboxed call asks for it, and a
  # rewrite per call would be a write per tool call for a file that changes
  # when HOME does.
  defp write(state_dir, content) do
    dir = Path.join(state_dir, @dir)
    path = Path.join(dir, @passwd_file)

    with :ok <- File.mkdir_p(dir),
         :ok <- ensure(path, content) do
      {:ok, path}
    end
  end

  defp ensure(path, content) do
    case File.read(path) do
      {:ok, ^content} ->
        :ok

      _ ->
        with :ok <- File.write(path, content) do
          File.chmod(path, 0o644)
        end
    end
  end
end
