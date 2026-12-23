#!/usr/bin/env bats
#
# `list --merged` against a fake `gh`: no network access, no authentication.

load 'test_helper/common'

setup() {
    TEST_WORK_DIR="$(mktemp -d)"
    REPO_DIR="${TEST_WORK_DIR}/app"
    WORKTREES_DIR="${TEST_WORK_DIR}/app.worktrees"
    export GH_FIXTURES="${TEST_WORK_DIR}/fixtures"
    export GH_LOG="${TEST_WORK_DIR}/gh.log"
    mkdir -p "$GH_FIXTURES" "${TEST_WORK_DIR}/bin"
    : > "$GH_LOG"

    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
    export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
    export GIT_CONFIG_GLOBAL=/dev/null

    git init --quiet "$REPO_DIR"
    git -C "$REPO_DIR" commit --quiet --allow-empty -m init

    # Fake gh: answers with the "<branch> <oid>" lines of the fixture file
    # <owner>_<repo>, limited to the branches named in the query.
    cat > "${TEST_WORK_DIR}/bin/gh" <<'STUB'
#!/usr/bin/env bash
owner="" repo="" query=""
for arg in "$@"; do
    case "$arg" in
        owner=*) owner="${arg#owner=}" ;;
        repo=*) repo="${arg#repo=}" ;;
        query=*) query="${arg#query=}" ;;
    esac
done
echo "${owner}/${repo}" >> "$GH_LOG"
[ -f "${GH_FIXTURES}/${owner}_${repo}" ] || { echo '{"errors":[]}'; exit 1; }
while read -r branch oid; do
    case "$query" in *"headRefName: \"${branch}\""*) echo "$branch $oid" ;; esac
done < "${GH_FIXTURES}/${owner}_${repo}"
STUB
    chmod +x "${TEST_WORK_DIR}/bin/gh"
    export PATH="${TEST_WORK_DIR}/bin:$PATH"
    cd "$REPO_DIR"
}

teardown() {
    cleanup_test_env
}

# add_worktree <task> [branch]: worktree with one commit of its own
add_worktree() {
    git -C "$REPO_DIR" worktree add --quiet -b "${2:-$1}" "${WORKTREES_DIR}/$1"
    git -C "${WORKTREES_DIR}/$1" commit --quiet --allow-empty -m "$1"
}

# merged_pr <owner>_<repo> <task> [branch]: record the task's HEAD as merged
merged_pr() {
    echo "${3:-$2} $(git -C "${WORKTREES_DIR}/$2" rev-parse HEAD)" >> "${GH_FIXTURES}/$1"
}

@test "list --merged: finds PRs merged upstream in a fork workflow" {
    git remote add origin git@github.com:me/app.git
    git remote add upstream https://github.com/canonical/app.git
    add_worktree feature/done
    add_worktree feature/wip
    merged_pr canonical_app feature/done

    run "$WORKTREE_CMD" list --merged --names-only
    assert_success
    assert_output "feature/done"
}

@test "list --merged: also finds PRs merged in the fork itself" {
    git remote add origin git@github.com:me/app.git
    git remote add upstream https://github.com/canonical/app.git
    add_worktree fork-only
    merged_pr me_app fork-only

    # canonical_app has no fixture: a failing request must not hide the others.
    run "$WORKTREE_CMD" list --merged --names-only
    assert_success
    assert_output "fork-only"
}

@test "list --merged: ignores a branch with commits added after the merge" {
    git remote add origin https://github.com/me/app.git
    add_worktree continued
    merged_pr me_app continued
    git -C "${WORKTREES_DIR}/continued" commit --quiet --allow-empty -m more

    run "$WORKTREE_CMD" list --merged --names-only
    assert_success
    assert_output ""
}

@test "list --merged: ignores an unrelated PR with the same branch name" {
    git remote add origin https://github.com/me/app.git
    add_worktree patch-1
    echo "patch-1 0123456789012345678901234567890123456789" > "${GH_FIXTURES}/me_app"

    run "$WORKTREE_CMD" list --merged --names-only
    assert_success
    assert_output ""
}

@test "list --merged: a worktree behind the PR head is still merged" {
    git remote add origin https://github.com/me/app.git
    add_worktree pr-1 topic
    merged_pr me_app pr-1 topic
    echo "topic 0123456789012345678901234567890123456789" >> "${GH_FIXTURES}/me_app"

    run "$WORKTREE_CMD" list --merged --names-only
    assert_success
    assert_output "pr-1"
}

@test "list --merged: falls back to another GitHub remote" {
    git remote add local /nonexistent/app.git
    git remote add github https://github.com/me/app.git
    add_worktree done
    merged_pr me_app done

    run "$WORKTREE_CMD" list --merged --names-only
    assert_success
    assert_output "done"
}

@test "list --merged: looks branches up in batches, not one by one" {
    git remote add origin https://github.com/me/app.git
    local i
    for i in $(seq 1 60); do
        git worktree add --quiet -b "task-$i" "${WORKTREES_DIR}/task-$i"
    done
    git -C "${WORKTREES_DIR}/task-60" commit --quiet --allow-empty -m last
    merged_pr me_app task-60

    run "$WORKTREE_CMD" list --merged --names-only
    assert_success
    assert_output "task-60"
    [ "$(wc -l < "$GH_LOG")" -eq 2 ]
}

@test "list: shows [merged] only for the merged branch" {
    git remote add origin https://github.com/me/app.git
    add_worktree done
    add_worktree wip
    merged_pr me_app done

    run "$WORKTREE_CMD" list
    assert_success
    assert_line --regexp 'done.*\[merged\]'
    refute_line --regexp 'wip.*\[merged\]'
}
