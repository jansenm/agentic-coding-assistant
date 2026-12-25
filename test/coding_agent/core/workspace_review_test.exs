# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

defmodule CodingAgent.Core.WorkspaceReviewTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Core.{Control, Workspace}
  alias CodingAgent.Core.Session.{State, Store}
  alias CodingAgent.Core.Workspace.Review
  alias CodingAgent.Core.Workspace.Sandbox, as: MemberSandbox

  setup do
    root =
      System.tmp_dir!()
      |> Path.join("workspace-review-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp init_repo!(dir) do
    File.mkdir_p!(dir)
    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["config", "user.email", "t@example.com"])
    git!(dir, ["config", "user.name", "T"])
    dir
  end

  defp commit!(dir, files, message) do
    Enum.each(files, fn {name, content} ->
      path = Path.join(dir, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end)

    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-qm", message])
  end

  defp sandbox(dir, id, opts \\ []) do
    MemberSandbox.from_root(
      dir,
      Keyword.merge(
        [
          id: id,
          repo: id,
          member: id,
          name: id,
          branch: "feature/#{id}",
          ownership: "owned"
        ],
        opts
      )
    )
  end

  defp state_for(root, sandboxes, id \\ nil) do
    workspace =
      Workspace.new(
        name: "review@topic",
        project: "review",
        topic: "topic",
        root: root
      )

    State.new(
      id: id || "review-#{System.unique_integer([:positive])}",
      context: ReqLLM.Context.new(),
      workspace: workspace,
      sandboxes: sandboxes,
      model: "openai:gpt-4o",
      status: :idle
    )
  end

  test "collects grouped status, diff and checkpoints per sandbox", %{root: root} do
    alpha_root = init_repo!(Path.join(root, "alpha"))
    commit!(alpha_root, %{"a.txt" => "one\n", "b.txt" => "keep\n"}, "init")
    commit!(alpha_root, %{"old.txt" => "old\n"}, "add old")

    # unstaged modification, staged modification, untracked file and rename
    File.write!(Path.join(alpha_root, "a.txt"), "one\ntwo\n")
    File.write!(Path.join(alpha_root, "b.txt"), "keep\nchanged\n")
    git!(alpha_root, ["add", "b.txt"])
    File.write!(Path.join(alpha_root, "new.txt"), "untracked\n")
    git!(alpha_root, ["mv", "old.txt", "renamed.txt"])

    beta_root = init_repo!(Path.join(root, "beta"))
    commit!(beta_root, %{"file.txt" => "beta\n"}, "init")

    cp = fn at -> %{ref: "refs/coding-agent/checkpoints/x/y/#{at}", commit: "c", at: at} end

    alpha = sandbox(alpha_root, "alpha", checkpoints: [cp.(1_000)])
    beta = sandbox(beta_root, "beta", checkpoints: [cp.(1_000), cp.(2_000)])
    state = state_for(root, [alpha, beta])

    review = Review.snapshot(state)

    assert %Review.Snapshot{
             workspace_name: "review@topic",
             project: "review",
             workspace_root: ^root
           } = review

    assert [alpha_review, beta_review] = review.sandboxes

    assert alpha_review.label == "alpha"
    assert alpha_review.branch == "feature/alpha"
    assert alpha_review.ownership == "owned"
    assert alpha_review.read_only == false
    assert alpha_review.checkpoint_count == 1
    assert alpha_review.last_checkpoint_at == 1_000
    assert alpha_review.error == nil

    changes = Map.new(alpha_review.changes, &{&1.path, &1})
    assert changes["a.txt"].status == "M"
    assert changes["a.txt"].unstaged?
    assert changes["b.txt"].status == "M"
    assert changes["b.txt"].staged?
    assert changes["new.txt"].status == "??"
    assert changes["new.txt"].untracked?
    assert changes["renamed.txt"].status == "R"
    assert changes["renamed.txt"].old_path == "old.txt"
    assert alpha_review.changed_files == 4

    assert alpha_review.diff =~ "diff --git a/a.txt b/a.txt"
    assert alpha_review.diff =~ "+two"
    assert alpha_review.diff =~ "+changed"
    assert alpha_review.insertions == 2
    assert alpha_review.deletions == 0
    refute alpha_review.diff_truncated?

    assert beta_review.label == "beta"
    assert beta_review.changes == []
    assert beta_review.changed_files == 0
    assert beta_review.diff == ""
    assert beta_review.checkpoint_count == 2
    assert beta_review.last_checkpoint_at == 2_000
    assert beta_review.error == nil
  end

  test "reports non-git and missing roots as per-sandbox errors", %{root: root} do
    git_root = init_repo!(Path.join(root, "git"))
    commit!(git_root, %{"f.txt" => "x\n"}, "init")
    plain = Path.join(root, "plain")
    File.mkdir_p!(plain)

    state =
      state_for(root, [
        sandbox(plain, "plain"),
        sandbox(git_root, "repo"),
        sandbox(Path.join(root, "missing"), "missing")
      ])

    assert [plain_review, repo_review, missing_review] = Review.snapshot(state).sandboxes
    assert plain_review.error == "not a git work tree"
    assert repo_review.error == nil
    assert missing_review.error =~ "root not found"
  end

  test "unborn repositories still show their staged diff", %{root: root} do
    dir = init_repo!(Path.join(root, "unborn"))
    File.write!(Path.join(dir, "first.txt"), "hello\n")
    git!(dir, ["add", "first.txt"])

    state = state_for(root, [sandbox(dir, "unborn")])
    [review] = Review.snapshot(state).sandboxes

    assert [%Review.Change{path: "first.txt", status: "A"}] = review.changes
    assert review.diff =~ "new file mode"
    assert review.diff =~ "+hello"
    assert review.error == nil
  end

  test "Control.session_review loads a persisted session review", %{root: root} do
    dir = init_repo!(Path.join(root, "persisted"))
    commit!(dir, %{"a.txt" => "one\n"}, "init")
    File.write!(Path.join(dir, "a.txt"), "one\ntwo\n")

    id = "review-persisted-#{System.unique_integer([:positive])}"
    state = state_for(root, [sandbox(dir, "persisted")], id)
    :ok = Store.save(state)
    on_exit(fn -> Store.delete(id) end)

    assert {:ok, %Review.Snapshot{session_id: ^id} = review} = Control.session_review(id)
    assert [%Review.Sandbox{label: "persisted", changed_files: 1}] = review.sandboxes
    assert hd(review.sandboxes).diff =~ "+two"

    assert {:error, :not_found} =
             Control.session_review("review-missing-#{System.unique_integer([:positive])}")
  end
end
