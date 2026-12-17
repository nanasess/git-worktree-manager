#!/usr/bin/env bats

load 'test_helper/common'

setup_file() {
    setup_multi_repo
    export TEST_WORK_DIR MULTI_REPO_DIR WORKTREES_DIR
}

teardown_file() {
    cleanup_test_env
}

@test "create: worktrees are created for multiple repos" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" create test-task --no-install
    assert_success

    [ -d "${WORKTREES_DIR}/test-task" ]
    [ -d "${WORKTREES_DIR}/test-task/EcAuth" ]
    [ -d "${WORKTREES_DIR}/test-task/ecauth-website" ]
    [ -d "${WORKTREES_DIR}/test-task/ecauth-auth-js" ]
}

@test "create: branches are created in each repo" {
    git -C "${MULTI_REPO_DIR}/EcAuth" rev-parse --verify test-task
    git -C "${MULTI_REPO_DIR}/ecauth-website" rev-parse --verify test-task
    git -C "${MULTI_REPO_DIR}/ecauth-auth-js" rev-parse --verify test-task
}

@test "create: CLAUDE.local.md includes Worktree Context" {
    [ -f "${WORKTREES_DIR}/test-task/CLAUDE.local.md" ]
    grep -q "Worktree Context" "${WORKTREES_DIR}/test-task/CLAUDE.local.md"
}

# A project-root CLAUDE.local.md must be copied (not symlinked) into the
# worktree, preserved, and have the worktree context appended — while the
# original stays untouched.
@test "create: project-root CLAUDE.local.md is copied and original untouched" {
    printf 'my local notes\n' > "${MULTI_REPO_DIR}/CLAUDE.local.md"
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" create local-task --no-install
    assert_success

    local wt="${WORKTREES_DIR}/local-task/CLAUDE.local.md"
    [ -f "$wt" ]
    [ ! -L "$wt" ]
    grep -q "my local notes" "$wt"
    grep -q "Worktree Context" "$wt"

    # The project-root original must be left unchanged.
    run grep -q "Worktree Context" "${MULTI_REPO_DIR}/CLAUDE.local.md"
    assert_failure

    "$WORKTREE_CMD" cleanup local-task --force --delete-branches
    rm -f "${MULTI_REPO_DIR}/CLAUDE.local.md"
}

@test "create: --branch-prefix creates prefixed branches" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" create test-task2 --branch-prefix ci/ --no-install
    assert_success

    git -C "${MULTI_REPO_DIR}/EcAuth" rev-parse --verify ci/test-task2
}

@test "create: duplicate task name fails" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" create test-task --no-install
    assert_failure
}

@test "list: shows test-task and test-task2" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" list
    assert_success
    assert_output --partial "test-task"
    assert_output --partial "test-task2"
}

# Regression: git repositories nested inside a sub-repo worktree (e.g. vendored
# plugins) must not be listed as tasks of their own.
@test "list --names-only: ignores git repos nested inside a sub-repo worktree" {
    cd "$MULTI_REPO_DIR"
    local nested="${WORKTREES_DIR}/test-task/EcAuth/vendor/acme/plugin"
    mkdir -p "$nested"
    git -C "$nested" init --quiet

    run "$WORKTREE_CMD" list --names-only
    rm -rf "${WORKTREES_DIR}/test-task/EcAuth/vendor"
    assert_success
    [ "$output" = "$(printf 'test-task\ntest-task2')" ]
}

# A task created inside another task's directory is not reached by the
# filesystem walk; it must still be listed via the registered worktrees.
@test "list --names-only: lists a task created inside another task" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" create test-task/child --branch-prefix child/ --no-install
    assert_success

    run "$WORKTREE_CMD" list --names-only
    assert_success
    [ "$output" = "$(printf 'test-task\ntest-task/child\ntest-task2')" ]

    run "$WORKTREE_CMD" cleanup test-task/child --force --delete-branches
    assert_success
    run "$WORKTREE_CMD" list --names-only
    [ "$output" = "$(printf 'test-task\ntest-task2')" ]
}

# switch: in a multi-repo project, resolution lands on the task directory
# (the worktree's project root), not on an individual sub-repo.
@test "switch: resolves to the task directory in a multi-repo project" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" switch test-task
    assert_success
    assert_output "${WORKTREES_DIR}/test-task"
}

@test "switch: unique substring resolves to the task directory" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" switch task2
    assert_success
    assert_output "${WORKTREES_DIR}/test-task2"
}

@test "switch: ambiguous name fails and lists candidates" {
    cd "$MULTI_REPO_DIR"
    # 'test' is a prefix of both test-task and test-task2 -> ambiguous.
    run "$WORKTREE_CMD" switch test
    assert_failure
    assert_output --partial "Ambiguous worktree name: 'test'"
    assert_output --partial "test-task"
    assert_output --partial "test-task2"
}

# switch by branch name: test-task2 was created with --branch-prefix ci/, so
# its branch is 'ci/test-task2' while its task directory is 'test-task2'. The
# exact branch name must resolve to the task directory even though it is not a
# task name (nor a substring of one).
@test "switch: exact branch name resolves to the task directory" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" switch ci/test-task2
    assert_success
    assert_output "${WORKTREES_DIR}/test-task2"
}

@test "switch: unknown branch/name fails and lists available worktrees" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" switch feature/nonexistent
    assert_failure
    assert_output --partial "No worktree matches: 'feature/nonexistent'"
}

# switch by GitHub issue URL maps to the 'issue-<N>' task naming convention.
@test "switch: issue URL resolves to the issue-<N> task directory" {
    cd "$MULTI_REPO_DIR"
    # Create the worktree the issue URL is expected to resolve to.
    "$WORKTREE_CMD" create issue-4242 --no-install
    run "$WORKTREE_CMD" switch https://github.com/EcAuth/EcAuth/issues/4242
    assert_success
    assert_output "${WORKTREES_DIR}/issue-4242"
    "$WORKTREE_CMD" cleanup issue-4242 --force --delete-branches
}

@test "switch: issue URL with no matching worktree fails" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" switch https://github.com/EcAuth/EcAuth/issues/999999
    assert_failure
    assert_output --partial "No worktree found for issue #999999"
}

@test "switch: non-GitHub URL is rejected" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" switch https://example.com/foo/bar
    assert_failure
    assert_output --partial "Invalid GitHub URL"
}

# completion in a multi-repo project: task names come from `list --names-only`,
# so they are the task directories, matching what `switch` accepts.
@test "completion bash: switch completes multi-repo task names" {
    cd "$MULTI_REPO_DIR"
    run env PATH="$(dirname "$WORKTREE_CMD"):$PATH" bash -c '
        eval "$(worktree completion bash)"
        COMP_WORDS=(worktree switch "test")
        COMP_CWORD=2
        _worktree
        printf "%s\n" "${COMPREPLY[@]}"
    '
    assert_success
    assert_line "test-task"
    assert_line "test-task2"
}

# The project root of a multi-repo project is not itself a git repo, so branch
# completion has to descend into the sub-repos. test-task2 was created with
# --branch-prefix ci/, giving a branch name no task name would produce.
@test "completion bash: checkout collects branches from sub-repos" {
    cd "$MULTI_REPO_DIR"
    run env PATH="$(dirname "$WORKTREE_CMD"):$PATH" bash -c '
        eval "$(worktree completion bash)"
        COMP_WORDS=(worktree checkout "ci/")
        COMP_CWORD=2
        _worktree
        printf "%s\n" "${COMPREPLY[@]}"
    '
    assert_success
    assert_output --partial "ci/test-task2"
}

@test "pull: exits 0" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" pull
    assert_success
}

@test "checkout main: exits 0" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" checkout main
    assert_success
}

@test "checkout default branch: exits 0" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" checkout
    assert_success
}

@test "cleanup test-task: removes worktree and branch" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" cleanup test-task --force --delete-branches
    assert_success

    [ ! -d "${WORKTREES_DIR}/test-task" ]
    run git -C "${MULTI_REPO_DIR}/EcAuth" rev-parse --verify test-task
    assert_failure
}

@test "cleanup test-task2: removes worktree and branch" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" cleanup test-task2 --force --delete-branches
    assert_success

    [ ! -d "${WORKTREES_DIR}/test-task2" ]
    run git -C "${MULTI_REPO_DIR}/EcAuth" rev-parse --verify ci/test-task2
    assert_failure
}

@test "list: shows no worktrees after cleanup" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" list
    assert_success
    assert_output --partial "No worktrees found"
}

# mise config inheritance per sub-repo.
# Use mise.local.toml (conventionally gitignored) to avoid clashing with any
# mise.toml that may already be tracked in upstream sub-repos.
@test "create: inherits untracked mise.local.toml per sub-repo" {
    cd "$MULTI_REPO_DIR"
    for repo in EcAuth ecauth-website ecauth-auth-js; do
        printf '[tools]\nphp = "8.3"\n' > "${MULTI_REPO_DIR}/${repo}/mise.local.toml"
    done

    run "$WORKTREE_CMD" create mise-task --no-install
    assert_success

    for repo in EcAuth ecauth-website ecauth-auth-js; do
        [ -f "${WORKTREES_DIR}/mise-task/${repo}/mise.local.toml" ]
        diff "${MULTI_REPO_DIR}/${repo}/mise.local.toml" "${WORKTREES_DIR}/mise-task/${repo}/mise.local.toml"
    done
}

@test "cleanup: removes mise-task" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" cleanup mise-task --force --delete-branches
    assert_success

    [ ! -d "${WORKTREES_DIR}/mise-task" ]
    for repo in EcAuth ecauth-website ecauth-auth-js; do
        rm -f "${MULTI_REPO_DIR}/${repo}/mise.local.toml"
    done
}

# URL-based checkout (PR scoped to one repo)
@test "checkout: PR URL creates worktree only for matching repo" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" checkout https://github.com/EcAuth/EcAuth/pull/1 --no-install
    assert_success

    [ -d "${WORKTREES_DIR}/pr-1" ]
    [ -d "${WORKTREES_DIR}/pr-1/EcAuth" ]
    [ -f "${WORKTREES_DIR}/pr-1/EcAuth/.git" ]
    # Non-matching repos should NOT have a worktree under pr-1/
    [ ! -d "${WORKTREES_DIR}/pr-1/ecauth-website" ]
    [ ! -d "${WORKTREES_DIR}/pr-1/ecauth-auth-js" ]
}

@test "checkout: PR URL with no matching repo fails" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" checkout https://github.com/some/unrelated/pull/1 --no-install
    assert_failure
}

@test "cleanup: removes PR worktree" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" cleanup pr-1 --force --delete-branches
    assert_success

    [ ! -d "${WORKTREES_DIR}/pr-1" ]
}

# Regression: a worktree sub-repo whose `.git` pointer is stale (gitdir
# references a path that no longer exists) must not cause `worktree list`
# to silently abort under `set -euo pipefail`. The bad repo should be
# labeled `[broken worktree]` and remaining repos must still be listed.
@test "list: broken sub-repo is reported and does not abort listing" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" create broken-task --no-install
    assert_success

    # Point EcAuth's .git at a non-existent gitdir to simulate a stale worktree.
    echo "gitdir: /nonexistent/path/that/does/not/exist" \
        > "${WORKTREES_DIR}/broken-task/EcAuth/.git"

    run "$WORKTREE_CMD" list
    assert_success
    assert_output --partial "broken-task"
    assert_output --partial "EcAuth"
    assert_output --partial "[broken worktree]"
    # Other repos in the same task must still be enumerated.
    assert_output --partial "ecauth-website"
    assert_output --partial "ecauth-auth-js"

    # Cleanup: restore the .git pointer so worktree cleanup can run.
    rm -rf "${WORKTREES_DIR}/broken-task"
    git -C "${MULTI_REPO_DIR}/EcAuth" worktree prune
    git -C "${MULTI_REPO_DIR}/ecauth-website" worktree remove --force "${WORKTREES_DIR}/broken-task/ecauth-website" 2>/dev/null || true
    git -C "${MULTI_REPO_DIR}/ecauth-auth-js" worktree remove --force "${WORKTREES_DIR}/broken-task/ecauth-auth-js" 2>/dev/null || true
    git -C "${MULTI_REPO_DIR}/ecauth-website" worktree prune
    git -C "${MULTI_REPO_DIR}/ecauth-auth-js" worktree prune
    git -C "${MULTI_REPO_DIR}/EcAuth" branch -D broken-task 2>/dev/null || true
    git -C "${MULTI_REPO_DIR}/ecauth-website" branch -D broken-task 2>/dev/null || true
    git -C "${MULTI_REPO_DIR}/ecauth-auth-js" branch -D broken-task 2>/dev/null || true
}

# Regression: a task containing a broken sub-repo must still be removable
# under `cleanup --force`. Without the fix the broken sub-repo causes
# `set -euo pipefail` to abort cleanup_task before reaching the other repos.
@test "cleanup --force: removes task with a broken sub-repo" {
    cd "$MULTI_REPO_DIR"
    run "$WORKTREE_CMD" create broken-cleanup --no-install
    assert_success

    # Stale gitdir pointer (the main repo path is fine; only the per-worktree
    # gitdir entry is missing) — mirrors `git worktree remove` being
    # impossible without falling back to direct removal.
    echo "gitdir: /nonexistent/per-worktree/gitdir" \
        > "${WORKTREES_DIR}/broken-cleanup/EcAuth/.git"

    run "$WORKTREE_CMD" cleanup broken-cleanup --force --delete-branches
    assert_success
    assert_output --partial "broken worktree"
    [ ! -d "${WORKTREES_DIR}/broken-cleanup" ]

    # Tidy: registries on the other repos still reference the removed paths.
    git -C "${MULTI_REPO_DIR}/EcAuth" worktree prune
    git -C "${MULTI_REPO_DIR}/EcAuth" branch -D broken-cleanup 2>/dev/null || true
}
