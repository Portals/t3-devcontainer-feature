#!/usr/bin/env bash
# Prepare, update and start T3. The entrypoint runs this in the background and passes on the lifecycle lock.
set -euo pipefail
source /etc/t3-code.env

export T3CODE_HOME=${T3CODE_HOME:-/var/lib/t3-code}
source /usr/local/share/t3-code/server-state.sh
t3_lifecycle_lock
as_user() {
    runuser -u "$T3_DEV_USER" -- env HOME="$T3_DEV_HOME" PATH="$PATH" T3CODE_HOME="$T3CODE_HOME" T3_UPDATE_LOCK_FD=7 "$@"
}

# Seed as the development user. The installer serializes cache writes and stages
# a complete replacement before moving a damaged directory aside.
support=/usr/local/share/t3-code
if ! as_user bash "$support/install-browser.sh" "$T3CODE_HOME" "$support/versions.json" --seed; then
    echo 'Could not prepare the browser cache. Check volume permissions and free space, then restart the container. See /var/log/t3-code-startup.log.' |
        as_user tee "$T3CODE_HOME/run/startup-error" >&2
    exit 1
fi

target="$T3_DEV_HOME/.agents/skills/worktree-cleanup"
if [[ ! -e "$target" && ! -L "$target" ]]; then
    runuser -u "$T3_DEV_USER" -- mkdir -p "$(dirname "$target")"
    runuser -u "$T3_DEV_USER" -- cp -R /usr/local/share/t3-code/skills/worktree-cleanup "$target"
fi

as_user bash /usr/local/share/t3-code/runtime-update.sh --recover

if [[ "${T3_AUTO_UPDATE:-false}" == true || "${T3_VERSION:-latest}" != latest ]]; then
    selector=${T3_VERSION:-latest}
    if [[ "$selector" == latest ]]; then selector=${T3_UPDATE_CHANNEL:-stable}; fi
    as_user env T3_PREPARE_TIMEOUT="${T3_STARTUP_UPDATE_TIMEOUT:-120}" \
        bash /usr/local/share/t3-code/runtime-update.sh "$selector" "${T3_UPDATE_CHANNEL:-stable}" || \
        echo 'T3 update failed; continuing with the installed runtime.' >&2
fi

if [[ "${T3_AUTOSTART_OVERRIDE:-$T3_AUTOSTART}" == true ]]; then
    as_user t3-code-start
fi
