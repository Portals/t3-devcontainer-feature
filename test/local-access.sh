#!/usr/bin/env bash
# Run only in the isolated integration container. Never contact an external service.
set -euo pipefail
state=$T3CODE_HOME
# The preview API returns before the browser finishes launching. Inspect the
# real Chromium renderer, independently of the standalone browser probe.
sandboxed_renderer() {
    local pid
    for pid in $(pgrep -f "^$state/tools/chrome-headless-shell/.* --type=renderer"); do
        if grep -aq -- '--no-sandbox' "/proc/$pid/cmdline"; then return 1; fi
        if grep -Eq '^NoNewPrivs:[[:space:]]+1$' "/proc/$pid/status" &&
            grep -Eq '^Seccomp:[[:space:]]+2$' "/proc/$pid/status"; then return 0; fi
    done
    return 1
}
for _attempt in {1..100}; do
    if sandboxed_renderer; then break; fi
    sleep 0.2
done
sandboxed_renderer || { echo 'T3 preview has no sandboxed Chromium renderer.' >&2; exit 1; }
t3 policy show | grep -F 'loaded this policy.' >/dev/null
jq -e '.limits | .connect==false and .linkedEnvironments==false and
    .webhookTasks==false and .previewTunnel==false and .telemetry==false' /etc/t3code/policy.json >/dev/null
[[ ! -w /etc/t3code/policy.json && ! -w /etc/t3code ]]
for base in http://0.0.0.0:3773 http://localhost:3773 http://127.0.0.1:0 http://127.0.0.1:65536 \
    http://127.0.0.1:37730@outside.invalid http://127.0.0.1:37730/path; do
    if t3-code-pair --base-url "$base" >/dev/null 2>&1; then exit 1; fi
    if t3 auth pairing create --base-url="$base" --help >/dev/null 2>&1; then exit 1; fi
done
# --help keeps even a regression in the flag guard from starting a service.
for flag in --tailscale-serve --tailscale --lan --connect --host=0.0.0.0; do
    if t3 "$flag" --help >/dev/null 2>&1; then exit 1; fi
done
if grep -Eq 'pairingUrl:|#token=' "$state/logs/server.log" /var/log/t3-code-startup.log; then
    echo 'Found a pairing credential in a log.' >&2
    exit 1
fi
# A connection from the container bridge address (not the gateway) must not
# reach the server. Check that the listener really exists before this test.
address=$(ip -j -4 route get "$(ip -j -4 route show default | jq -r '.[0].gateway')" | jq -r '.[0].prefsrc')
ss -H -ltn | grep -F "$address:3773" >/dev/null
if curl --noproxy '*' -s --max-time 3 "http://$address:3773/" >/dev/null; then exit 1; fi

t3-code-stop
root=$(mktemp -d)
browser=$(find "$state/tools/chrome-headless-shell" -type f -name chrome-headless-shell -print -quit)
restore() {
    if [[ -e "$browser.saved" ]]; then mv -f "$browser.saved" "$browser"; fi
    if [[ -e /etc/t3code/policy.saved ]]; then sudo mv /etc/t3code/policy.saved /etc/t3code/policy.json; fi
}
trap restore EXIT
if [[ "${1:-}" == docker ]]; then
    sudo mkdir /workspaces/.worktrees
    if t3-code-start >"$root/ambiguous" 2>&1; then exit 1; fi
    grep -F 'Multiple folders under /workspaces' "$root/ambiguous" >/dev/null
    T3_WORKSPACE=/workspaces/repo t3-code-start
    [[ "$(readlink "/proc/$(cat "$state/run/server.pid")/cwd")" == /workspaces/repo ]]
    t3-code-stop
    sudo rmdir /workspaces/.worktrees
fi
# No Tailscale installation or account is needed to exercise the guard.
ln -s /bin/false "$root/tailscale"
if PATH="$root:$PATH" t3-code-start >"$root/tailscale-error" 2>&1; then exit 1; fi
grep -F 'without Tailscale' "$root/tailscale-error" >/dev/null
sudo mv /etc/t3code/policy.json /etc/t3code/policy.saved
if t3-code-start >"$root/unsafe" 2>&1; then exit 1; fi
grep -F 'managed policy' "$root/unsafe" >/dev/null
restore
mv "$browser" "$browser.saved"
printf '#!/bin/sh\nexit 1\n' > "$browser"
chmod +x "$browser"
if t3-code-start >"$root/failed" 2>&1; then exit 1; fi
if t3-code-status >"$root/status" 2>&1; then exit 1; fi
if t3-code-status --json >"$root/status.json"; then exit 1; fi
reason=$(jq -er .startupError "$root/status.json")
[[ "$reason" == *kernel.apparmor_restrict_unprivileged_userns* && "$reason" == *t3-code-browser-check* && "$reason" == */var/log/t3-code-startup.log* ]]
if [[ "${1:-}" == docker ]]; then [[ "$reason" == *Docker-in-Docker* ]]; fi
grep -Fx "$reason" "$root/failed" >/dev/null
grep -Fx "$reason" "$root/status" >/dev/null

# Shorten the caller's deadline only in this test copy. The detached worker
# must be gone before the start command reports a timeout.
sed 's/^startup_timeout=120$/startup_timeout=3/' /usr/local/bin/t3-code-start > "$root/short-start"
printf '#!/bin/sh\necho "$$" > "%s"\nexec sleep 300\n' "$root/browser-pid" > "$browser"
if timeout 15 bash "$root/short-start" >"$root/slow" 2>&1; then exit 1; fi
grep -F 'startup timed out' "$root/slow" >/dev/null
[[ -s "$root/browser-pid" && ! -e "$state/run/server.pid" ]]
if kill -0 "$(cat "$root/browser-pid")" 2>/dev/null; then exit 1; fi
flock -n "$state/run/server.lock" true
flock -n "$state/runtime/update.lock" true

# Let the real 30s browser timeout kill the parent. Its child ignores TERM,
# so cleanup must still target the group after the supervisor has exited.
cat > "$browser" <<'STUB'
#!/usr/bin/env bash
(
    trap '' TERM
    echo "$BASHPID" > "$child_pid_file"
    exec sleep 300
) &
wait
STUB
export child_pid_file="$root/browser-child"
assert_clean_startup() {
    local pid
    read -r pid < "$child_pid_file"
    for _attempt in {1..50}; do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then echo 'Browser child survived startup failure.' >&2; exit 1; fi
    [[ ! -e "$state/run/server.pid" ]]
    flock -n "$state/run/server.lock" true
    flock -n "$state/runtime/update.lock" true
}
if timeout 60 t3-code-start >"$root/inner" 2>&1; then exit 1; fi
grep -F 'Browser sandbox probe failed.' "$root/inner" >/dev/null
assert_clean_startup

# Cancel the caller while the same probe is still running.
rm "$child_pid_file"
t3-code-start >"$root/cancelled" 2>&1 &
starter=$!
for _attempt in {1..150}; do
    [[ -s "$child_pid_file" ]] && break
    sleep 0.1
done
[[ -s "$child_pid_file" && ! -e "/proc/$(cat "$child_pid_file")/fd/9" ]]
kill -TERM "$starter"
if wait "$starter"; then exit 1; else [[ $? == 143 ]]; fi
assert_clean_startup
restore

# Keep the rest of the cache intact, as happens after a partial volume loss.
mv "$browser" "$root/original-browser"
seed() {
    sudo env T3_AUTOSTART_OVERRIDE=false bash /usr/local/share/t3-code/container-startup.sh
}
chmod u-w "$(dirname "$(dirname "$browser")")"
if seed >"$root/seed-error" 2>&1; then exit 1; fi
chmod u+w "$(dirname "$(dirname "$browser")")"
if t3-code-status --json >"$root/seed-status"; then exit 1; fi
jq -e '.startupError | contains("browser cache")' "$root/seed-status" >/dev/null
seed
[[ -x "$browser" ]]
cmp "$root/original-browser" "$browser"
t3-code-start
t3-code-status --json | jq -e '.ready and .startupError==null' >/dev/null
