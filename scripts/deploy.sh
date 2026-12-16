#!/bin/bash
# Deployment script for Telegram Reminder Bot
# Runs on the server (called by scripts/webhook_deploy.py) and deploys only origin/master
# into a master checkout.

set -e

DEPLOY_BRANCH="master"

fail() {
    echo "[ERROR] $1" >&2
    exit 1
}

# Stops if the checkout has changes to tracked files or tracked files marked assume-unchanged or
# skip-worktree. $1: 'no' checks tracked files only, 'all' also refuses untracked files (ignored files
# are allowed). $2 says when it runs.
require_clean_checkout() {
    local tree_status
    local index_flags

    tree_status="$(git -C "$APP_DIR" status --porcelain --untracked-files="$1")" || fail "Cannot read the status of $APP_DIR."
    [[ -z "$tree_status" ]] || fail "$APP_DIR is not clean ($2):
$tree_status"
    index_flags="$(git -C "$APP_DIR" ls-files -v)" || fail "Cannot read the index of $APP_DIR."
    if grep -q '^[[:lower:]S]' <<< "$index_flags"; then
        fail "$APP_DIR has tracked files marked assume-unchanged or skip-worktree ($2)."
    fi
}

# Refuses untracked files that the root .gitignore of commit $1 and .git/info/exclude do not
# ignore, so that the check after the update cannot fail on them. It refuses a target commit with a
# .gitignore outside the root, because it reads only the root one. It does not read the global
# excludes file, so it can refuse more files than the check after the update.
require_no_untracked_for_target() {
    local target_sha="$1"
    local target_ignore=""
    local info_exclude
    local untracked
    local ignore_line
    local target_files
    local exclude_args=()

    # -z: without it, git quotes unusual paths and a quoted name does not end in /.gitignore.
    target_files="$(set -o pipefail; git -C "$APP_DIR" ls-tree -r -z --name-only "$target_sha" | tr '\0' '\n')" \
        || fail "Cannot list the files of $target_sha."
    if grep -q '/\.gitignore$' <<< "$target_files"; then
        fail "$target_sha has a .gitignore outside the root. The deploy check reads only the root .gitignore."
    fi
    if git -C "$APP_DIR" cat-file -e "$target_sha:.gitignore" 2>/dev/null; then
        target_ignore="$(git -C "$APP_DIR" show "$target_sha:.gitignore")" || fail "Cannot read .gitignore of $target_sha."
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
    info_exclude="$(git -C "$APP_DIR" rev-parse --git-path info/exclude)" \
        || fail "Cannot find info/exclude in $APP_DIR."
    if [[ -f "$info_exclude" ]]; then
        exclude_args+=("--exclude-from=$info_exclude")
    fi
    untracked="$(git -C "$APP_DIR" ls-files --others "${exclude_args[@]}")" \
        || fail "Cannot list the untracked files in $APP_DIR."
    [[ -z "$untracked" ]] || fail "$APP_DIR has untracked files that $target_sha does not ignore (before the update):
$untracked"
}

echo "Starting deployment..."

# An inherited GIT_DIR, GIT_WORK_TREE or other repository variable would point git at another
# repository. Replace refs could make git show other content.
GIT_ENV_VARS="$(git rev-parse --local-env-vars)" || fail "Cannot list the git environment variables."
# shellcheck disable=SC2086 # The list is split on purpose: one variable name per word.
unset $GIT_ENV_VARS
export GIT_NO_REPLACE_OBJECTS=1

# Get the current directory (should be the app directory)
APP_DIR=$(pwd)
CURRENT_BRANCH="$(git -C "$APP_DIR" symbolic-ref --short -q HEAD)" \
    || fail "Deploy runs only from $DEPLOY_BRANCH (current: detached HEAD). Check out $DEPLOY_BRANCH in $APP_DIR first."

if [[ "$CURRENT_BRANCH" != "$DEPLOY_BRANCH" ]]; then
    fail "Deploy runs only from $DEPLOY_BRANCH (current: $CURRENT_BRANCH). Check out $DEPLOY_BRANCH in $APP_DIR first."
fi

require_clean_checkout no "before the update"

# Fast-forward to origin/master as the user who owns the repository
git -C "$APP_DIR" fetch --quiet origin "+refs/heads/$DEPLOY_BRANCH:refs/remotes/origin/$DEPLOY_BRANCH" \
    || fail "Cannot fetch origin/$DEPLOY_BRANCH."
ORIGIN_HEAD="$(git -C "$APP_DIR" rev-parse --verify --quiet "refs/remotes/origin/$DEPLOY_BRANCH")" \
    || fail "Cannot resolve refs/remotes/origin/$DEPLOY_BRANCH in $APP_DIR."
require_no_untracked_for_target "$ORIGIN_HEAD"
git -C "$APP_DIR" merge --ff-only --quiet "$ORIGIN_HEAD" \
    || fail "Cannot fast-forward $APP_DIR to origin/$DEPLOY_BRANCH."

APP_HEAD="$(git -C "$APP_DIR" rev-parse --verify --quiet HEAD)" || fail "Cannot resolve HEAD in $APP_DIR."
[[ "$APP_HEAD" == "$ORIGIN_HEAD" ]] \
    || fail "$APP_DIR is at $APP_HEAD, not at origin/$DEPLOY_BRANCH ($ORIGIN_HEAD). The checkout has local commits."
require_clean_checkout all "after the update"

# Update dependencies as reminder_bot user
sudo -u reminder_bot $APP_DIR/venv/bin/pip install -r requirements.txt

# Run database migrations as reminder_bot user
echo "[INFO] Running database migrations..."
if sudo -u reminder_bot $APP_DIR/venv/bin/alembic upgrade head 2>/dev/null; then
    echo "[SUCCESS] Database migrations completed"
else
    echo "[INFO] Setting up Alembic for existing database..."
    if sudo -u reminder_bot $APP_DIR/venv/bin/python $APP_DIR/scripts/setup_alembic.py; then
        echo "[SUCCESS] Alembic setup completed"
    else
        echo "[WARNING] Alembic setup failed, falling back to manual setup"
        # Fallback to setup_db.py for initial setup
        sudo -u reminder_bot $APP_DIR/venv/bin/python setup_db.py
    fi
fi

# Fix permissions
sudo chown -R reminder_bot:reminder_bot $APP_DIR

# Restart service
sudo systemctl restart reminder-bot

# Check service status
sudo systemctl status reminder-bot

echo "Deployment completed!"
