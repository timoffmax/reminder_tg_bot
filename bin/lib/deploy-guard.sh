# Deploy guard, sourced by bin/deploy and bin/deploy-manual (they define log_error).
# A deploy runs only from a clean checkout of the deploy branch that matches its origin. There is no override.

deploy_guard_fail() {
    log_error "$1"
    exit 1
}

# Stops the script unless the project dir is a clean checkout of $2 that matches origin/$2.
require_clean_deploy_branch() {
    local project_dir="$1"
    local branch="$2"
    local current_branch
    local tree_status
    local index_flags
    local local_head
    local remote_head

    # An inherited GIT_DIR or GIT_WORK_TREE would point the checks at another repository.
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY

    git -C "$project_dir" fetch --quiet origin "$branch" || deploy_guard_fail "Cannot fetch origin/$branch."
    current_branch="$(git -C "$project_dir" branch --show-current)"

    if [[ "$current_branch" != "$branch" ]]; then
        deploy_guard_fail "Deploy runs only from $branch (current: ${current_branch:-detached HEAD}). Merge the change into $branch and push it first."
    fi

    tree_status="$(git -C "$project_dir" status --porcelain --untracked-files=all)" || deploy_guard_fail "Cannot read the status of the working tree."

    if [[ -n "$tree_status" ]]; then
        deploy_guard_fail "The working tree has uncommitted or untracked changes. Commit them and merge them into $branch, or stash them."
    fi

    # 'git ls-files -v' marks assume-unchanged files with a lowercase letter and skip-worktree files with 'S'.
    # 'git status' does not show changes in these files.
    index_flags="$(git -C "$project_dir" ls-files -v)" || deploy_guard_fail "Cannot read the index."

    if grep -q '^[[:lower:]S]' <<< "$index_flags"; then
        deploy_guard_fail "Some tracked files are marked assume-unchanged or skip-worktree. Clear the flags (git update-index --no-assume-unchanged --no-skip-worktree <file>) first."
    fi

    local_head="$(git -C "$project_dir" rev-parse HEAD)"
    remote_head="$(git -C "$project_dir" rev-parse "refs/remotes/origin/$branch")"

    if [[ "$local_head" != "$remote_head" ]]; then
        deploy_guard_fail "Local $branch differs from origin/$branch: push or pull first."
    fi
}
