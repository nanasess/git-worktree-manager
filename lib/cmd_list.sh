#!/bin/bash
#
# cmd_list.sh - list subcommand
#

# Detect whether the worktree <repo_dir>, with <branch> checked out, is the
# head of a merged GitHub PR. Asking GitHub (rather than `git branch --merged`)
# catches squash/rebase merges too.
# Returns 0 if merged, 1 otherwise (incl. gh unavailable, non-GitHub remote,
# auth/network errors, or no matching PR). All failures are silent so the
# list output stays clean.
#
# A match needs both the branch name and the commit: HEAD must be one of the
# PR's commits. The name alone is not enough, because the result is piped into
# `worktree cleanup`: a worktree with commits added after the merge, or an
# unrelated fork PR with the same branch name (e.g. "main"), must not match.
#
# The lookup is cached per git repository, see _load_merged_pr_commits.
is_branch_merged_via_gh() {
    local repo_dir="$1"
    local branch="$2"

    [ -z "$branch" ] && return 1
    command -v gh >/dev/null 2>&1 || return 1

    # Lazily declare the module-scoped caches. Bash 4.2+ supports `-gA`.
    if ! declare -p __merged_commits_cache >/dev/null 2>&1; then
        declare -gA __merged_commits_loaded
        declare -gA __merged_commits_cache
    fi

    # All worktrees of a repository share one common dir (may be relative).
    local common_dir head_oid
    common_dir="$(cd "$repo_dir" 2>/dev/null \
        && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null \
        && pwd -P)" || return 1
    head_oid="$(git -C "$repo_dir" rev-parse --verify --quiet HEAD 2>/dev/null)" || return 1

    if [ -z "${__merged_commits_loaded[$common_dir]+_}" ]; then
        __merged_commits_loaded[$common_dir]=1
        _load_merged_pr_commits "$repo_dir" "$common_dir"
    fi

    # Neither branch names nor object ids can contain a space.
    [ -n "${__merged_commits_cache["$common_dir $branch $head_oid"]+_}" ]
}

# Print the "<owner> <repo>" pairs whose PRs decide the merged state, one per
# line. In fork workflows (origin=fork, upstream=canonical) PRs are merged
# upstream, while others may live on the fork itself, so both are printed.
# Without either, the first remote pointing to GitHub is used.
_merged_pr_repos() {
    local repo_dir="$1"
    local remote_name url parsed printed=""

    for remote_name in upstream origin; do
        url="$(git -C "$repo_dir" remote get-url "$remote_name" 2>/dev/null)" || continue
        parsed="$(parse_github_remote_url "$url" 2>/dev/null)" || continue
        [ "$parsed" = "$printed" ] && continue
        echo "$parsed"
        printed="$parsed"
    done
    [ -n "$printed" ] && return 0

    while IFS= read -r remote_name; do
        [ -z "$remote_name" ] && continue
        url="$(git -C "$repo_dir" remote get-url "$remote_name" 2>/dev/null)" || continue
        parsed="$(parse_github_remote_url "$url" 2>/dev/null)" || continue
        echo "$parsed"
        return 0
    done < <(git -C "$repo_dir" remote 2>/dev/null)
    return 0
}

# Fill __merged_commits_cache with the commits of every merged PR whose head
# branch is checked out in one of the repository's worktrees.
#
# Calling gh once per branch would turn a sub-second listing into ~50s on a
# real project, and listing the latest N merged PRs misses older ones in busy
# repositories. Instead, all branches are looked up by name in batches, using
# one aliased GraphQL field per branch, so the cost depends on the number of
# worktrees and not on the number of PRs.
_load_merged_pr_commits() {
    local repo_dir="$1"
    local cache_prefix="$2"
    # GitHub limits a query to 500,000 nodes. The query below needs up to
    # 50 branches * 50 PRs * 100 commits = 250,000. Not paginated on purpose:
    # beyond these limits a merged worktree is merely not listed.
    local batch_size=50

    local branches=() line
    while IFS= read -r line; do
        case "$line" in
            "branch refs/heads/"*) branches+=("${line#branch refs/heads/}") ;;
        esac
    done < <(git -C "$repo_dir" worktree list --porcelain 2>/dev/null)
    [ ${#branches[@]} -eq 0 ] && return 0

    # The requests run in parallel, each writing to its own file so that their
    # lines cannot interleave.
    local out_dir
    out_dir="$(mktemp -d)" || return 0

    local owner repo start n=0
    while read -r owner repo; do
        [ -z "$repo" ] && continue
        for ((start = 0; start < ${#branches[@]}; start += batch_size)); do
            local fields="" i=0 b
            for b in "${branches[@]:start:batch_size}"; do
                # Git forbids backslashes in ref names, but allows quotes.
                b="${b//\"/\\\"}"
                fields+="b${i}: pullRequests(headRefName: \"${b}\", states: MERGED, first: 50, orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { headRefName commits(last: 100) { nodes { commit { oid } } } } } "
                i=$((i + 1))
            done

            gh api graphql \
                -f owner="$owner" -f repo="$repo" \
                -f query="query(\$owner: String!, \$repo: String!) { repository(owner: \$owner, name: \$repo) { ${fields}} }" \
                --jq '.data.repository[].nodes[] | .headRefName as $ref | .commits.nodes[] | "\($ref) \(.commit.oid)"' \
                >"${out_dir}/${n}" 2>/dev/null </dev/null &
            n=$((n + 1))
        done
    done < <(_merged_pr_repos "$repo_dir")
    wait || true

    local head_ref oid
    while read -r head_ref oid; do
        # A failed request may leave an error body behind; keep only object ids.
        [[ "$oid" =~ ^[0-9a-f]{40,64}$ ]] || continue
        __merged_commits_cache["$cache_prefix $head_ref $oid"]=1
    done < <(cat "$out_dir"/* 2>/dev/null)
    rm -rf "$out_dir"
    return 0
}

# Return 0 if any sub-repo under <task_dir> has a merged head branch.
# Used by `--merged` (any-merged semantics): unlike `cleanup --merged` which
# requires every sub-repo to be merged, this only needs one merged sub-repo
# for the task to surface in the filtered list.
task_has_merged_subrepo() {
    local task_dir="$1"
    local repo_dirs_str
    repo_dirs_str="$(list_task_repo_dirs "$task_dir")"
    [ -z "$repo_dirs_str" ] && return 1

    local repo_dirs
    read -ra repo_dirs <<< "$repo_dirs_str"
    for repo_dir in "${repo_dirs[@]}"; do
        # Broken worktrees can't be queried for a branch.
        git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1 || continue
        local branch
        branch="$(git -C "$repo_dir" branch --show-current 2>/dev/null || true)"
        if is_branch_merged_via_gh "$repo_dir" "$branch"; then
            return 0
        fi
    done
    return 1
}

cmd_list_usage() {
    echo -e "${BOLD}worktree list${NC} - List current worktrees"
    echo ""
    echo -e "${BOLD}USAGE:${NC}"
    echo "    worktree list [OPTIONS]"
    echo ""
    echo -e "${BOLD}OPTIONS:${NC}"
    echo "    --merged       Show only tasks with at least one merged sub-repo"
    echo "    --names-only   Print task names only (one per line, no decoration)"
    echo "    -h, --help     Show help"
    echo ""
    echo -e "${BOLD}ALIASES:${NC}"
    echo "    worktree ls"
    echo ""
    echo -e "${BOLD}EXAMPLES:${NC}"
    echo "    worktree list --merged --names-only | worktree cleanup --force"
}

cmd_list() {
    local merged_only=false
    local names_only=false

    while [ $# -gt 0 ]; do
        case "$1" in
            --merged)
                merged_only=true
                ;;
            --names-only)
                names_only=true
                ;;
            -h|--help)
                cmd_list_usage
                return 0
                ;;
            *)
                log_error "Unknown option: $1"
                cmd_list_usage
                return 1
                ;;
        esac
        shift
    done

    local project_name
    project_name="$(get_project_name)"
    local worktrees_base
    worktrees_base="$(get_worktrees_base)"

    # --names-only is the machine-readable mode: skip headers and log_info
    # noise so the output can be piped into `worktree cleanup` cleanly.
    if [ "$names_only" = false ]; then
        echo ""
        echo -e "${BOLD}${project_name}${NC} worktrees"
        echo "============================================"
    fi

    if [ ! -d "$worktrees_base" ]; then
        if [ "$names_only" = false ]; then
            log_info "No worktrees found"
            echo ""
        fi
        return 0
    fi

    # Discover all worktree task names. Shared with `worktree switch` via
    # list_all_task_names so the two commands always agree on the valid set.
    local task_names=()
    while IFS= read -r task_name; do
        [ -n "$task_name" ] && task_names+=("$task_name")
    done < <(list_all_task_names)

    if [ ${#task_names[@]} -eq 0 ] && [ "$names_only" = false ]; then
        log_info "No worktrees found"
    fi

    for task_name in "${task_names[@]}"; do
        local task_dir="${worktrees_base}/${task_name}"

        if [ "$merged_only" = true ]; then
            if ! task_has_merged_subrepo "$task_dir"; then
                continue
            fi
        fi

        if [ "$names_only" = true ]; then
            echo "$task_name"
            continue
        fi

        echo ""
        echo -e "  ${BOLD}${task_name}${NC}"
        echo "  ------------------------------------------"

        # List repositories in the task directory (single and multi repo)
        local repo_dirs_str
        repo_dirs_str="$(list_task_repo_dirs "$task_dir")"
        if [ -n "$repo_dirs_str" ]; then
            read -ra repo_dirs <<< "$repo_dirs_str"
            for repo_dir in "${repo_dirs[@]}"; do
                local repo_name
                if [ "$repo_dir" = "$task_dir" ]; then
                    # Single repo: show project name
                    repo_name="$(get_project_name)"
                else
                    repo_name="$(basename "$repo_dir")"
                fi

                # Detect broken worktrees (e.g., stale .git gitdir pointer)
                # to avoid misleading "?" branch / "[modified]" labels and to
                # keep `set -e` from aborting the loop later.
                if ! git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1; then
                    echo -e "    ${repo_name}: ${RED}[broken worktree]${NC}"
                    continue
                fi

                local branch
                branch="$(git -C "$repo_dir" branch --show-current 2>/dev/null || echo "?")"

                # Check for modifications
                local status_icon=""
                if ! git -C "$repo_dir" diff --quiet 2>/dev/null || ! git -C "$repo_dir" diff --cached --quiet 2>/dev/null; then
                    status_icon=" ${YELLOW}[modified]${NC}"
                fi

                # Check for untracked files.
                # `|| ls_files_rc=$?` keeps `set -euo pipefail` from aborting
                # when git fails; PIPESTATUS is not preserved across `|| true`,
                # so we capture the rc directly. rc=141 means head -n 1 closed
                # the pipe (SIGPIPE'd git) — the captured first line is valid.
                local untracked="" ls_files_rc=0
                untracked=$(git -C "$repo_dir" ls-files --others --exclude-standard 2>/dev/null | head -n 1) || ls_files_rc=$?
                if [ "$ls_files_rc" -ne 0 ] && [ "$ls_files_rc" -ne 141 ]; then
                    untracked=""
                fi
                if [ -n "$untracked" ]; then
                    status_icon="${status_icon} ${YELLOW}[untracked]${NC}"
                fi

                # PR-based merged check: catches squash/rebase merges too.
                # Silently no-ops when gh is missing or the remote is not GitHub.
                if is_branch_merged_via_gh "$repo_dir" "$branch"; then
                    status_icon="${status_icon} ${GREEN}[merged]${NC}"
                fi

                echo -e "    ${repo_name}: ${GREEN}${branch}${NC}${status_icon}"
            done
        fi
    done

    if [ "$names_only" = false ]; then
        echo ""
    fi
    return 0
}
