#!/usr/bin/env bash
# Runs as root in a disposable test container: "on STATUS" makes curl report STATUS for GitHub API
# requests, and "off" restores curl and prints the requests that were refused.
set -euo pipefail
shim=/usr/local/bin/curl
log=/tmp/t3-refused-api-requests
case "${1:?on or off}" in
    on)
        status=${2:?HTTP status}
        [[ "$status" =~ ^[0-9]{3}$ && ! -e "$shim" ]]
        real=$(command -v curl)
        install -m 0666 /dev/null "$log"
        cat > "$shim" <<SHIM
#!/usr/bin/env bash
for argument in "\$@"; do
    if [[ "\$argument" == https://api.github.com/* ]]; then
        printf '%s\n' "\$argument" >> "$log"
        printf '%s' "$status"
        exit 0
    fi
done
exec "$real" "\$@"
SHIM
        chmod 0755 "$shim"
        ;;
    off)
        grep -q "$log" "$shim"
        mv "$shim" "$log.shim"
        cat "$log"
        ;;
    *) echo 'Use on or off.' >&2; exit 1 ;;
esac
