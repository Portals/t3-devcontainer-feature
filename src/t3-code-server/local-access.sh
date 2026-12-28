# shellcheck shell=bash
t3_loopback_url() {
    [[ "$1" =~ ^http://127\.0\.0\.1:([1-9][0-9]{0,4})$ ]] && (( BASH_REMATCH[1] <= 65535 ))
}

# The CLI and the server load the same machine policy. Never replace a different
# administrator policy or silently run without the policy baked into this image.
t3_require_policy() {
    local policy=/etc/t3code/policy.json
    if [[ -L /etc/t3code || -L "$policy" || ! -f "$policy" ||
          "$(stat -c '%u:%a' /etc/t3code)" != 0:755 || "$(stat -c '%u:%a' "$policy")" != 0:644 ]] ||
        ! cmp -s /usr/local/share/t3-code/policy.json "$policy"; then
        echo 'Missing, changed or insecure T3 managed policy. Rebuild the devcontainer.' >&2
        return 1
    fi
}

t3_check_runtime() {
    t3_require_policy || return 1
    timeout --foreground 30 "$1" policy check /etc/t3code/policy.json >/dev/null 7>&- || {
        echo 'This T3 runtime cannot validate the required managed policy. Use T3 0.1.18 or newer.' >&2
        return 1
    }
}
