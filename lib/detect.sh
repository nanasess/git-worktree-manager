#!/bin/bash
#
# detect.sh - Project detection and repository enumeration
#

# Check if the project root itself is a git repository
is_single_repo() {
    local project_root
    project_root="$(get_project_root)"
    [ -d "$project_root/.git" ] || [ -f "$project_root/.git" ]
}

# List git repositories under the project root.
# Single repo: returns "."
# Multi repo: returns subdirectory names
list_git_repos() {
    local project_root
    project_root="$(get_project_root)"

    # Single repo: project_root itself has .git
    if is_single_repo; then
        echo "."
        return
    fi

    # Multi repo: scan immediate subdirectories
    local repos=()
    for dir in "$project_root"/*/; do
        [ -d "$dir" ] || continue
        dir="${dir%/}"
        if [ -d "$dir/.git" ] || [ -f "$dir/.git" ]; then
            repos+=("$(basename "$dir")")
        fi
    done

    echo "${repos[@]}"
}

# List worktree repository directories within a task directory.
# Multi repo: task_dir/repo1, task_dir/repo2, ...
# Single repo: task_dir itself
list_task_repo_dirs() {
    local task_dir="$1"
    local dirs=()

    for repo_dir in "$task_dir"/*/; do
        [ -d "$repo_dir" ] || continue
        repo_dir="${repo_dir%/}"
        if [ -d "$repo_dir/.git" ] || [ -f "$repo_dir/.git" ]; then
            dirs+=("$repo_dir")
        fi
    done

    # Single repo: task_dir itself is the worktree
    if [ ${#dirs[@]} -eq 0 ]; then
        if [ -f "$task_dir/.git" ] || [ -d "$task_dir/.git" ]; then
            dirs+=("$task_dir")
        fi
    fi

    echo "${dirs[@]}"
}

# List all worktree task names, one per line, sorted and deduped.
# Mirrors the discovery logic used by `worktree list` so that `switch` and
# `list` always agree on the set of valid task names. Prints nothing when no
# worktrees exist.
#
# Task directories are found by walking the worktrees base and stopping at the
# first directory that is a task: one holding a `.git` (single repo) or one
# with a sub-repo holding a `.git` (multi repo). The walk never descends into a
# task, so git repositories nested inside a worktree's working tree (vendored
# plugins, node_modules, ...) are not mistaken for tasks, and large working
# trees are not scanned. Broken worktrees (a stale `.git` gitdir pointer) are
# still listed: only the presence of `.git` is checked, git is not invoked.
list_all_task_names() {
    local worktrees_base
    worktrees_base="$(get_worktrees_base)"
    [ -d "$worktrees_base" ] || return 0

    local single=false
    is_single_repo && single=true

    {
        _collect_task_dirs "$worktrees_base" "" "$single" 1
        _registered_task_names "$worktrees_base" "$single"
    } | LC_ALL=C sort -u
}

# Print the task names of the worktrees registered in the project's
# repositories, one per line. The filesystem walk stops at the first task
# directory, so this is what surfaces a task created inside another task's
# directory (e.g. "feature/child" inside "feature") without scanning the
# working trees themselves.
_registered_task_names() {
    local worktrees_base="$1"
    local single="$2"
    local physical_base
    physical_base="$(cd "$worktrees_base" && pwd -P)"

    local path repo_path branch
    while IFS=$'\t' read -r path repo_path branch; do
        # Stale registrations (directory removed by hand) are not tasks.
        [ -e "${path}/.git" ] || continue
        worktree_path_to_task "$path" "$worktrees_base" "$physical_base" "$single" || true
    done < <(list_registered_worktrees)
}

# Print the task name for a registered worktree <path>, or return 1 when the
# path is not under the worktrees base. git records worktree paths with
# symlinks resolved (e.g. /var -> /private/var on macOS), so the physical base
# is matched as well as the logical one.
worktree_path_to_task() {
    local path="$1"
    local worktrees_base="$2"
    local physical_base="$3"
    local single="$4"

    local relative
    case "$path" in
        "${physical_base}/"*) relative="${path#"${physical_base}"/}" ;;
        "${worktrees_base}/"*) relative="${path#"${worktrees_base}"/}" ;;
        *) return 1 ;;
    esac

    if [ "$single" = true ]; then
        printf '%s\n' "$relative"
    else
        # Multi repo: <task>/<sub-repo>.
        case "$relative" in */*) ;; *) return 1 ;; esac
        printf '%s\n' "${relative%/*}"
    fi
}

# Directory depth (relative to the worktrees base) up to which task directories
# are searched. Task names may contain slashes (e.g. "feature/foo").
TASK_DIR_MAX_DEPTH=5

# Print the task names found under <dir> (whose name relative to the worktrees
# base is <relative>, empty for the base itself), one per line.
_collect_task_dirs() {
    local dir="$1"
    local relative="$2"
    local single="$3"
    local depth="$4"

    local child child_relative
    for child in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
        [ -d "$child" ] || continue
        [ -L "$child" ] && continue
        child_relative="${relative:+${relative}/}${child##*/}"

        if is_task_dir "$child" "$single"; then
            printf '%s\n' "$child_relative"
        elif [ "$depth" -lt "$TASK_DIR_MAX_DEPTH" ]; then
            _collect_task_dirs "$child" "$child_relative" "$single" $((depth + 1))
        fi
    done
}

# Return 0 if <dir> is a task directory.
# Single repo: <dir> itself is a worktree.
# Multi repo: some immediate subdirectory of <dir> is a worktree.
is_task_dir() {
    local dir="$1"
    local single="$2"

    [ -e "$dir/.git" ] && return 0
    [ "$single" = true ] && return 1

    local sub
    for sub in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
        [ -d "$sub" ] || continue
        [ -e "$sub/.git" ] && return 0
    done
    return 1
}

# Print "<worktree path>\t<repository path>\t<branch>" for every worktree
# registered in the project's repositories, one per line; <repository path> is
# the repository it is registered in, <branch> is empty for a detached HEAD.
# Paths are those git records (absolute, symlinks resolved). One
# `git worktree list` per repository, so this is cheap even with many
# worktrees. Registrations can be stale: callers must check the directory.
list_registered_worktrees() {
    local project_root
    project_root="$(get_project_root)"

    local repo line path branch
    for repo in $(list_git_repos); do
        path="" branch=""
        while IFS= read -r line; do
            case "$line" in
                "worktree "*) path="${line#worktree }" ;;
                "branch refs/heads/"*) branch="${line#branch refs/heads/}" ;;
                "")
                    [ -n "$path" ] && printf '%s\t%s\t%s\n' "$path" "${project_root}/${repo}" "$branch"
                    path="" branch=""
                    ;;
            esac
        done < <(git -C "${project_root}/${repo}" worktree list --porcelain 2>/dev/null || true)
        [ -n "$path" ] && printf '%s\t%s\t%s\n' "$path" "${project_root}/${repo}" "$branch"
    done
    return 0
}

# Return 0 if <path> is a worktree of the repository at <repo_path>, i.e. both
# share the same git common directory. A registration can outlive its
# directory, which may then be re-created as an unrelated repository (even on
# the same branch name); this tells the two apart. Forks git, so call it only
# for a few candidates, not for every worktree.
worktree_belongs_to_repo() {
    local path="$1"
    local repo_path="$2"

    local common expected
    common="$(git -C "$path" rev-parse --git-common-dir 2>/dev/null)" || return 1
    expected="$(git -C "$repo_path" rev-parse --git-common-dir 2>/dev/null)" || return 1
    # rev-parse may print a path relative to -C; compare physical paths.
    common="$(cd "$path" && cd "$common" && pwd -P)" || return 1
    expected="$(cd "$repo_path" && cd "$expected" && pwd -P)" || return 1
    [ "$common" = "$expected" ]
}

# Get the main (bare) repository path for a given worktree repo directory
get_main_repo_path() {
    local repo_dir="$1"
    local task_dir="$2"
    local project_root="$3"

    if [ "$repo_dir" = "$task_dir" ]; then
        # Single repo: main repo is project_root itself
        echo "$project_root"
    else
        local repo_name
        repo_name="$(basename "$repo_dir")"
        echo "${project_root}/${repo_name}"
    fi
}

# List non-git items under project root (for symlinking).
# Returns empty for single repo (worktree contains all files).
list_non_git_items() {
    # Single repo: worktree contains all files, no symlinks needed
    if is_single_repo; then
        echo ""
        return
    fi

    local project_root
    project_root="$(get_project_root)"
    local items=()

    for item in "$project_root"/*; do
        [ -e "$item" ] || continue
        local name
        name="$(basename "$item")"

        # Skip directories that are git repositories
        if [ -d "$item" ]; then
            if [ -d "$item/.git" ] || [ -f "$item/.git" ]; then
                continue
            fi
        fi

        items+=("$name")
    done

    # Include dotfiles
    for item in "$project_root"/.*; do
        [ -e "$item" ] || continue
        local name
        name="$(basename "$item")"
        # Skip . and ..
        [ "$name" = "." ] || [ "$name" = ".." ] && continue
        # Skip .git
        [ "$name" = ".git" ] && continue
        # Skip .worktreerc (handled separately as a hook)
        [ "$name" = ".worktreerc" ] && continue
        items+=("$name")
    done

    echo "${items[@]}"
}

# Refresh the cached <remote>/HEAD symbolic ref from the remote.
#
# `git fetch` does NOT update <remote>/HEAD, so once it is set the cached value
# survives even after the remote's default branch changes. This refreshes it via
# `git remote set-head <remote> --auto`, which queries the remote — a NETWORK
# operation. Call it only from a fetch context (create/checkout), never from
# offline-capable paths like cleanup. Best-effort: failures are ignored so the
# caller falls back to the existing cached value / main/master heuristics.
refresh_remote_head() {
    local repo_path="$1"
    local remote="$2"
    git -C "$repo_path" remote set-head "$remote" --auto >/dev/null 2>&1 || true
}

# Detect the default branch of a specific remote (from <remote>/HEAD).
# Stdout on success: branch name (e.g., "main").
# Returns 1 if detection fails.
#
# This is read-only by design (no network): it trusts the cached <remote>/HEAD
# when present. Callers in a fetch context should call refresh_remote_head first
# to avoid a stale cache (see issue #23).
detect_remote_default_branch() {
    local repo_path="$1"
    local remote="$2"

    local ref
    ref=$(git -C "$repo_path" symbolic-ref "refs/remotes/${remote}/HEAD" 2>/dev/null)
    if [ -n "$ref" ]; then
        echo "${ref#refs/remotes/${remote}/}"
        return
    fi

    if git -C "$repo_path" remote set-head "$remote" --auto >/dev/null 2>&1; then
        ref=$(git -C "$repo_path" symbolic-ref "refs/remotes/${remote}/HEAD" 2>/dev/null)
        if [ -n "$ref" ]; then
            echo "${ref#refs/remotes/${remote}/}"
            return
        fi
    fi

    if git -C "$repo_path" rev-parse --verify "${remote}/main" >/dev/null 2>&1; then
        echo "main"
    elif git -C "$repo_path" rev-parse --verify "${remote}/master" >/dev/null 2>&1; then
        echo "master"
    else
        return 1
    fi
}

# Detect the base remote and its default branch.
# Prefers 'upstream' (fork workflow) over 'origin'.
# Stdout on success: "<remote> <branch>" (e.g., "upstream master").
# Returns 1 if neither remote yields a default branch.
detect_base_remote_branch() {
    local repo_path="$1"

    if git -C "$repo_path" remote get-url upstream >/dev/null 2>&1; then
        local upstream_default
        if upstream_default="$(detect_remote_default_branch "$repo_path" upstream)"; then
            echo "upstream ${upstream_default}"
            return
        fi
    fi

    local origin_default
    if origin_default="$(detect_remote_default_branch "$repo_path" origin)"; then
        echo "origin ${origin_default}"
        return
    fi

    return 1
}

# Detect the default branch of a repository.
# Prefers upstream's default branch when an 'upstream' remote exists,
# falling back to origin (fork workflows where origin diverges from upstream).
detect_default_branch() {
    local repo_path="$1"

    local result
    if result="$(detect_base_remote_branch "$repo_path")"; then
        echo "${result#* }"
        return
    fi

    log_error "Cannot detect default branch: $repo_path"
    return 1
}
