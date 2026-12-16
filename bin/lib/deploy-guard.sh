# Deploy guard, sourced by bin/deploy and bin/deploy-manual (they define log_error).
# A deploy runs only from a clean checkout of the deploy branch that matches its origin. There is no override.

deploy_guard_fail() {
    log_error "$1"
    exit 1
}

# The commit that require_clean_deploy_branch checked. update_server_checkout deploys only this commit.
DEPLOY_GUARD_SHA=""

# Stops the script unless the project dir is a clean checkout of $2 that matches origin/$2.
# Sets DEPLOY_GUARD_SHA to the checked commit.
require_clean_deploy_branch() {
    local project_dir="$1"
    local branch="$2"
    local git_env_vars
    local current_branch
    local tree_status
    local index_flags
    local local_head
    local remote_head

    # An inherited GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE or other repository variable would point
    # the checks at another repository. Replace refs could make git show other content.
    git_env_vars="$(git rev-parse --local-env-vars)" || deploy_guard_fail "Cannot list the git environment variables."
    # shellcheck disable=SC2086 # The list is split on purpose: one variable name per word.
    unset $git_env_vars
    export GIT_NO_REPLACE_OBJECTS=1

    git -C "$project_dir" fetch --quiet origin "+refs/heads/$branch:refs/remotes/origin/$branch" \
        || deploy_guard_fail "Cannot fetch origin/$branch."
    current_branch="$(git -C "$project_dir" branch --show-current)" \
        || deploy_guard_fail "Cannot read the current branch."

    if [[ "$current_branch" != "$branch" ]]; then
        deploy_guard_fail "Deploy runs only from $branch (current: ${current_branch:-detached HEAD}). Merge the change into $branch and push it first."
    fi

    tree_status="$(git -C "$project_dir" status --porcelain --untracked-files=all)" \
        || deploy_guard_fail "Cannot read the status of the working tree."

    if [[ -n "$tree_status" ]]; then
        deploy_guard_fail "The working tree has uncommitted or untracked changes. Commit them and merge them into $branch, or stash them."
    fi

    # 'git ls-files -v' marks assume-unchanged files with a lowercase letter and skip-worktree files with 'S'.
    # 'git status' does not show changes in these files.
    index_flags="$(git -C "$project_dir" ls-files -v)" || deploy_guard_fail "Cannot read the index."

    if grep -q '^[[:lower:]S]' <<< "$index_flags"; then
        deploy_guard_fail "Some tracked files are marked assume-unchanged or skip-worktree. Clear the flags (git update-index --no-assume-unchanged --no-skip-worktree <file>) first."
    fi

    local_head="$(git -C "$project_dir" rev-parse --verify --quiet HEAD)" \
        || deploy_guard_fail "Cannot resolve HEAD."
    remote_head="$(git -C "$project_dir" rev-parse --verify --quiet "refs/remotes/origin/$branch")" \
        || deploy_guard_fail "Cannot resolve refs/remotes/origin/$branch."

    if [[ "$local_head" != "$remote_head" ]]; then
        deploy_guard_fail "Local $branch differs from origin/$branch: push or pull first."
    fi

    DEPLOY_GUARD_SHA="$local_head"
}

# Fast-forwards the server checkout in $REMOTE_DIR to the commit that require_clean_deploy_branch
# checked, over SSH (uses SERVER_SSH_KEY, SERVER_USER, SERVER_IP and REMOTE_DIR from deploy.conf).
# Before the update, the server must be on $1 with no changes to tracked files, no assume-unchanged or
# skip-worktree flags and no untracked files that the checked commit does not ignore. After the update,
# its HEAD must be DEPLOY_GUARD_SHA, with no changes to tracked files, no untracked files (ignored files
# are allowed) and no flags. Otherwise the script stops before dependencies, migrations and restart.
# It does not delete anything on the server.
update_server_checkout() {
    local branch="$1"

    [[ -n "$DEPLOY_GUARD_SHA" ]] || deploy_guard_fail "Run require_clean_deploy_branch before update_server_checkout."

    # The arguments go in through stdin, so that only bash on the server parses them. The script is
    # wrapped in a function, so that bash reads all of it before a command can read stdin.
    {
        printf 'set -- %q %q %q\n' "$REMOTE_DIR" "$branch" "$DEPLOY_GUARD_SHA"
        cat <<'REMOTE_SCRIPT'
server_update() {
    local remote_dir="$1"
    local branch="$2"
    local expected_sha="$3"
    local git_env_vars
    local current_branch
    local server_head

    fail() {
        echo "[ERROR] $1" >&2
        exit 1
    }

    # $1: 'no' checks tracked files only, 'all' also refuses untracked files. $2 says when it runs.
    require_clean() {
        local tree_status
        local index_flags

        tree_status="$(git status --porcelain --untracked-files="$1")" || fail "Cannot read the status of $remote_dir."
        [[ -z "$tree_status" ]] || fail "$remote_dir is not clean ($2):
$tree_status"
        index_flags="$(git ls-files -v)" || fail "Cannot read the index of $remote_dir."
        if grep -q '^[[:lower:]S]' <<< "$index_flags"; then
            fail "$remote_dir has tracked files marked assume-unchanged or skip-worktree ($2)."
        fi
    }

    # Refuses untracked files that the root .gitignore of the target commit and .git/info/exclude do not
    # ignore, so that the check after the update cannot fail on them. It refuses a target commit with a
    # .gitignore outside the root, because it reads only the root one. It does not read the global
    # excludes file, so it can refuse more files than the check after the update.
    require_no_untracked_for_target() {
        local target_ignore=""
        local info_exclude
        local untracked
        local ignore_line
        local target_files
        local exclude_args=()

        # -z: without it, git quotes unusual paths and a quoted name does not end in /.gitignore.
        target_files="$(set -o pipefail; git ls-tree -r -z --name-only "$expected_sha" | tr '\0' '\n')" \
            || fail "Cannot list the files of $expected_sha."
        if grep -q '/\.gitignore$' <<< "$target_files"; then
            fail "$expected_sha has a .gitignore outside the root. The deploy check reads only the root .gitignore."
        fi
        if git cat-file -e "$expected_sha:.gitignore" 2>/dev/null; then
            target_ignore="$(git show "$expected_sha:.gitignore")" || fail "Cannot read .gitignore of $expected_sha."
        fi
        # git reads an exclude file by its size, so a pipe does not work: pass each pattern as --exclude.
        while IFS= read -r ignore_line; do
            # Like git reading an ignore file: drop a trailing CR and trailing spaces that are not escaped.
            ignore_line="${ignore_line%$'\r'}"
            while [[ "$ignore_line" == *" " && "$ignore_line" != *"\\ " ]]; do
                ignore_line="${ignore_line% }"
            done
            [[ -z "$ignore_line" || "$ignore_line" == "#"* ]] || exclude_args+=("--exclude=$ignore_line")
        done <<< "$target_ignore"
        info_exclude="$(git rev-parse --git-path info/exclude)" || fail "Cannot find info/exclude in $remote_dir."
        if [[ -f "$info_exclude" ]]; then
            exclude_args+=("--exclude-from=$info_exclude")
        fi
        untracked="$(git ls-files --others "${exclude_args[@]}")" \
            || fail "Cannot list the untracked files in $remote_dir."
        [[ -z "$untracked" ]] || fail "$remote_dir has untracked files that $expected_sha does not ignore (before the update):
$untracked"
    }

    git_env_vars="$(git rev-parse --local-env-vars)" || fail "Cannot list the git environment variables on the server."
    # shellcheck disable=SC2086 # The list is split on purpose: one variable name per word.
    unset $git_env_vars
    export GIT_NO_REPLACE_OBJECTS=1

    # deploy.conf may give REMOTE_DIR relative to the home directory of the deploy user.
    case "$remote_dir" in
        "~") remote_dir="$HOME" ;;
        "~/"*) remote_dir="$HOME/${remote_dir#"~/"}" ;;
    esac

    cd -- "$remote_dir" || fail "Cannot enter $remote_dir."
    current_branch="$(git symbolic-ref --short -q HEAD)" || fail "$remote_dir is not on a branch (detached HEAD)."
    [[ "$current_branch" == "$branch" ]] || fail "$remote_dir is on $current_branch, not on $branch."
    require_clean no "before the update"

    git fetch --quiet origin "+refs/heads/$branch:refs/remotes/origin/$branch" || fail "Cannot fetch origin/$branch on the server."
    git cat-file -e "$expected_sha^{commit}" || fail "The server cannot find the checked commit $expected_sha after the fetch."
    require_no_untracked_for_target
    git merge --ff-only --quiet "$expected_sha" || fail "Cannot fast-forward $remote_dir to the checked commit $expected_sha."

    server_head="$(git rev-parse --verify --quiet HEAD)" || fail "Cannot resolve HEAD in $remote_dir."
    [[ "$server_head" == "$expected_sha" ]] \
        || fail "$remote_dir is at $server_head after the update, not at the checked commit $expected_sha. The server has local commits."
    require_clean all "after the update"
}
server_update "$@"
REMOTE_SCRIPT
    } | ssh -i "$SERVER_SSH_KEY" "$SERVER_USER@$SERVER_IP" "bash -s" \
        || deploy_guard_fail "The server update stopped before dependencies, migrations and restart. See the error above."
}
