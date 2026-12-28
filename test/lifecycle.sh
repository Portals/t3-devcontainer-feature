#!/usr/bin/env bash
# Runs in a disposable test container with a running T3 and another cached version. Checks that manual
# start and stop follow a container startup from its first moment, and that an interrupted update is rolled back.
set -euo pipefail
source /etc/t3-code.env
other=${1:?Pass a different cached T3 version}
support=/usr/local/share/t3-code
state=${T3CODE_HOME:-/var/lib/t3-code}
lock="$state/runtime/update.lock"
root=$(mktemp -d /tmp/t3-lifecycle-XXXXXX)
marker="$state/userdata/.feature-lifecycle"
cp -p "$support/resolve-version.sh" "$root/resolver"
cp -p /usr/local/bin/t3-code-start "$root/start"
cp -p "$support/container-startup.sh" "$root/startup"
browser=
restore() {
    sudo cp -p "$root/resolver" "$support/resolve-version.sh"
    sudo cp -p "$root/start" /usr/local/bin/t3-code-start
    sudo cp -p "$root/startup" "$support/container-startup.sh"
    if [[ -n "$browser" ]]; then cp -p "$root/browser" "$browser"; fi
}
trap restore EXIT
running() { t3-code-status >/dev/null 2>&1; }
stopped() { ! running; }
wait_for() {
    for _attempt in {1..600}; do
        if "$@"; then return 0; fi
        sleep 0.1
    done
    echo "Timed out waiting for: $*" >&2
    return 1
}
lock_free() { flock -n "$lock" true; }
lock_held() { ! lock_free; }
identity=$(sha256sum "$state/userdata/environment-id")
wait_for lock_free
running

# A startup whose release lookup waits for a signal and then fails, so only ordering is under test.
cat > "$root/waiting" <<STUB
#!/usr/bin/env bash
touch "$root/resolving"
for _attempt in {1..600}; do
    if [[ -e "$root/continue" ]]; then exit 1; fi
    sleep 0.1
done
exit 1
STUB
sudo install -m 0755 "$root/waiting" "$support/resolve-version.sh"
during_startup() { # AUTOSTART COMMAND
    local startup manual
    if [[ -e "$root/resolving" ]]; then mv "$root/resolving" "$root/continue" "$(mktemp -d "$root/done-XXXXXX")/"; fi
    sudo env T3_AUTOSTART_OVERRIDE="$1" bash "$support/container-startup.sh" > "$root/startup.log" 2>&1 &
    startup=$!
    wait_for test -e "$root/resolving"
    "$2" > "$root/manual.log" 2>&1 &
    manual=$!
    wait_for grep -q 'Waiting for T3' "$root/manual.log"
    kill -0 "$manual"
    touch "$root/continue"
    wait "$startup"
    wait "$manual"
}
t3-code-stop
during_startup true t3-code-stop
stopped
grep -F 'T3 ready' "$root/startup.log" >/dev/null
echo 'ok: a stop during automatic startup leaves T3 stopped'
during_startup false t3-code-start
running
echo 'ok: a start during an update without autostart leaves T3 running'

# The container's own command runs right after the entrypoint. Startup must already hold the lock by then,
# even when the background process is slow to begin.
printf '#!/usr/bin/env bash\nsleep 3\nexec bash "%s"\n' "$root/startup" > "$root/slow-startup"
sudo install -m 0755 "$root/slow-startup" "$support/container-startup.sh"
reset_startup() { mv "$root/resolving" "$root/continue" "$(mktemp -d "$root/done-XXXXXX")/"; }
from_entrypoint() { # AUTOSTART COMMAND
    cat > "$root/command" <<COMMAND
#!/usr/bin/env bash
if flock -n "$lock" true; then echo 'The container command ran before startup took the lock.' >&2; exit 1; fi
if [[ -e /proc/\$\$/fd/7 || -n "\${T3_UPDATE_LOCK_FD:-}" ]]; then echo 'The container command inherited the lock.' >&2; exit 1; fi
touch "$root/continue"
exec $2
COMMAND
    chmod 0755 "$root/command"
    sudo env T3_AUTOSTART_OVERRIDE="$1" bash "$support/container-entrypoint.sh" \
        runuser -u "$T3_DEV_USER" -- env HOME="$HOME" T3CODE_HOME="$state" "$root/command"
    lock_free
}
t3-code-stop
reset_startup
from_entrypoint true t3-code-stop
stopped
grep -F 'T3 ready' /var/log/t3-code-startup.log >/dev/null
reset_startup
from_entrypoint false t3-code-start
running
sudo cp -p "$root/startup" "$support/container-startup.sh"
echo 'ok: start and stop from the container command follow startup'

# A healthy T3 must not let a start skip a running update.
flock "$lock" sleep 300 &
holder=$!
wait_for lock_held
result=0
timeout 5 t3-code-start > "$root/busy.log" 2>&1 || result=$?
pkill -P "$holder" || true
wait "$holder" || true
[[ "$result" == 124 ]]
# A process can inherit this variable without the descriptor.
T3_UPDATE_LOCK_FD=7 t3-code-stop 7>&-
stopped
T3_UPDATE_LOCK_FD=7 t3-code-start 7>&-
running
echo 'ok: start waits for the lock, and a stale lock hint is ignored'

# Kill an update after it switched runtimes, as a container stop would.
previous=$(readlink "$state/runtime/current")
[[ "$previous" != "versions/$other" ]]
cat > "$root/hanging-start" <<STUB
#!/usr/bin/env bash
printf 'after\n' > "$marker"
touch "$root/activated"
exec sleep 300
STUB
interrupt_update() {
    local updater
    if [[ -e "$root/activated" ]]; then mv "$root/activated" "$(mktemp -d "$root/done-XXXXXX")/"; fi
    printf 'before\n' > "$marker"
    sudo cp -p "$root/resolver" "$support/resolve-version.sh"
    sudo install -m 0755 "$root/hanging-start" /usr/local/bin/t3-code-start
    setsid bash "$support/runtime-update.sh" "$other" > "$root/interrupted.log" 2>&1 &
    updater=$!
    wait_for test -e "$root/activated"
    kill -KILL -- "-$updater"
    wait "$updater" || true
    sudo cp -p "$root/start" /usr/local/bin/t3-code-start
    [[ "$(readlink "$state/runtime/current")" == "versions/$other" && "$(cat "$marker")" == after ]]
    snapshot="$state/runtime/$(readlink "$state/runtime/activating")"
    [[ -d "$snapshot/userdata" ]]
}
check_restored() {
    [[ "$(readlink "$state/runtime/current")" == "$previous" && ! -L "$state/runtime/activating" ]]
    [[ "$(cat "$marker")" == before && "$(cat "$snapshot/failed-userdata/${marker##*/}")" == after ]]
    [[ "$(sha256sum "$state/userdata/environment-id")" == "$identity" ]]
    [[ "$(jq -r .status "$snapshot/.backup.json")" == rolled-back ]]
}
interrupt_update
sudo install -m 0755 "$root/waiting" "$support/resolve-version.sh"
touch "$root/continue"
sudo env T3_AUTOSTART_OVERRIDE=true bash "$support/container-startup.sh" > "$root/recovery.log" 2>&1 || {
    cat "$root/recovery.log" >&2
    exit 1
}
check_restored
running
echo 'ok: the next container start rolls back an interrupted update'
interrupt_update
# Interrupted again between the two moves of the rollback itself.
mv "$state/userdata" "$snapshot/failed-userdata"
bash "$support/runtime-update.sh" --recover
check_restored
bash "$support/runtime-update.sh" --recover
check_restored
interrupt_update
mv "$state/userdata" "$snapshot/failed-userdata"
t3-code-start
running
check_restored
echo 'ok: an interrupted rollback resumes, also from a manual start'
interrupt_update
# Something recreated userdata after the interrupted rollback, such as T3 run by hand.
mv "$state/userdata" "$snapshot/failed-userdata"
mkdir "$state/userdata"
printf 'recreated\n' > "$marker"
t3-code-start
running
check_restored
grep -rFx recreated "$snapshot"/failed-userdata-*/"${marker##*/}" >/dev/null
echo 'ok: recovery keeps recreated userdata and restores the saved copy'
# A rollback that cannot finish must not start T3.
interrupt_update
mv "$snapshot/previous-runtime" "$root/previous-runtime"
if t3-code-start > "$root/unrecoverable.log" 2>&1; then echo 'T3 started on an unfinished update.' >&2; exit 1; fi
stopped
grep -F "$snapshot" "$root/unrecoverable.log" >/dev/null
mv "$root/previous-runtime" "$snapshot/previous-runtime"
t3-code-start
running
check_restored
echo 'ok: T3 does not start while an update cannot be rolled back'

# A slow browser check must stop at the preparation deadline and release the lock.
sudo cp -p "$root/resolver" "$support/resolve-version.sh"
case "$(uname -m)" in x86_64) platform=linux64 ;; *) platform=linux-arm64 ;; esac
browser="$state/tools/chrome-headless-shell/$platform/$(jq -r .browser "$state/runtime/versions/$other/.resolved-version.json")/chrome-headless-shell"
cp -p "$browser" "$root/browser"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$$" > "%s"\nsleep 300\n' "$root/browser-worker" > "$root/slow-browser"
install -m 0755 "$root/slow-browser" "$browser"
result=0
T3_PREPARE_TIMEOUT=20 bash "$support/runtime-update.sh" "$other" > "$root/browser-timeout.log" 2>&1 || result=$?
[[ "$result" == 124 && -s "$root/browser-worker" ]]
if kill -0 "$(cat "$root/browser-worker")" 2>/dev/null; then echo 'Browser check survived cancellation.' >&2; exit 1; fi
lock_free
running
[[ "$(readlink "$state/runtime/current")" == "$previous" ]]
echo 'PASS: manual start and stop follow a running startup, interrupted updates are rolled back, and cancelled ones release the lock.'
