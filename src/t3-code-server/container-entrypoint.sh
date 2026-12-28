#!/usr/bin/env bash
set -euo pipefail

export T3CODE_HOME=${T3CODE_HOME:-/var/lib/t3-code}
# Updating and starting T3 can take minutes, so do that in the background. No T3 problem may hold up or
# stop other Features and the container's command.
log=/var/log/t3-code-startup.log
if ! { : > "$log"; } 2>/dev/null; then
    echo "Cannot write $log; T3 startup messages are discarded." >&2
    log=/dev/null
fi
# The background startup inherits the lifecycle lock, so start and stop commands in the container's command
# wait for it. The subshell keeps the lock out of that command.
launch_startup() (
    source /etc/t3-code.env
    lock="$T3CODE_HOME/runtime/update.lock"
    # shellcheck disable=SC2016 # The inner shell expands T3CODE_HOME.
    runuser -u "$T3_DEV_USER" -- env T3CODE_HOME="$T3CODE_HOME" bash -c '
        umask 077
        mkdir -p "$T3CODE_HOME/runtime" && touch "$T3CODE_HOME/runtime/update.lock"
    ' || exit 1
    exec 7>"$lock" || exit 1
    if flock -n 7; then export T3_UPDATE_LOCK_FD=7; fi
    setsid --fork bash /usr/local/share/t3-code/container-startup.sh </dev/null >"$log" 2>&1
)
if bash /usr/local/share/t3-code/storage-init.sh; then
    launch_startup || echo 'Could not launch T3 startup.' >&2
else
    echo 'Could not prepare T3 storage; T3 was not started.' >&2
fi
if [[ "$#" -gt 0 ]]; then exec "$@"; fi
