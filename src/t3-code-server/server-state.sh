state=${T3CODE_HOME:-/var/lib/t3-code}

t3_supervisor_pid() {
    local pid
    [[ -r "$state/run/server.pid" ]] || return 1
    read -r pid < "$state/run/server.pid"
    [[ "$pid" =~ ^[0-9]+$ && -r "/proc/$pid/cmdline" ]] || return 1
    [[ "$(stat -c %u "/proc/$pid")" == "$(id -u "$T3_DEV_USER")" ]] || return 1
    tr '\0' '\n' < "/proc/$pid/cmdline" | grep -Eq '(^|/)t3-code-run$' || return 1
    [[ "$(ps -o pgid= -p "$pid" | xargs)" == "$pid" ]] || return 1
    printf '%s\n' "$pid"
}

t3_listener_inodes() {
    local port
    printf -v port '%04X' "$T3_PORT"
    awk -v port="$port" '$4 == "0A" { split($2, address, ":"); if (address[2] == port) print $10 }' /proc/net/tcp /proc/net/tcp6
}

t3_server_ready() {
    local pid member descriptor target inode
    local -a inodes members
    pid=$(t3_supervisor_pid) || return 1
    mapfile -t inodes < <(t3_listener_inodes)
    # Both the loopback T3 listener and the gateway-only forwarder must belong
    # to this supervisor. An unrelated process on either socket is not ready.
    [[ "${#inodes[@]}" == 2 ]] || return 1
    local -A owned=()
    mapfile -t members < <(ps -eo pid=,pgid= | awk -v group="$pid" '$2 == group { print $1 }')
    for member in "${members[@]}"; do
        for descriptor in /proc/"$member"/fd/*; do
            target=$(readlink "$descriptor" 2>/dev/null) || continue
            for inode in "${inodes[@]}"; do
                if [[ "$target" == "socket:[$inode]" ]]; then
                    owned[$inode]=1
                    if [[ "${#owned[@]}" == 2 ]]; then
                        curl --noproxy '*' --silent --fail --max-time 2 "http://127.0.0.1:$T3_PORT/" >/dev/null
                        return "$?"
                    fi
                fi
            done
        done
    done
    return 1
}

# Serialize starting, stopping and updating T3 on descriptor 7. A caller that already holds the lock
# passes T3_UPDATE_LOCK_FD=7; without that descriptor the hint is stale and ignored. Close descriptor 7
# for anything that outlives the caller.
t3_lifecycle_lock() {
    local lock="$state/runtime/update.lock"
    local inherited=${T3_UPDATE_LOCK_FD:-}
    unset T3_UPDATE_LOCK_FD
    if [[ "$inherited" == 7 && /proc/$$/fd/7 -ef "$lock" ]]; then return 0; fi
    mkdir -p "$state/runtime"
    exec 7>"$lock"
    if flock -n 7; then return 0; fi
    echo 'Waiting for T3 to finish updating, starting or stopping.' >&2
    flock -w 600 7 || { echo 'T3 is still busy; try again later.' >&2; return 1; }
}
