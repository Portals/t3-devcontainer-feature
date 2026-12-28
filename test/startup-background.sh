#!/usr/bin/env bash
# Runs as root in a disposable test container: the entrypoint must run the container's command
# without waiting for T3's own startup, however long that takes or if it fails.
set -euo pipefail
support=/usr/local/share/t3-code
root=$(mktemp -d /tmp/t3-startup-XXXXXX)
cp -p "$support/container-startup.sh" "$root/startup"
trap 'cp -p "$root/startup" "$support/container-startup.sh"' EXIT
cat > "$root/slow" <<SLOW
#!/usr/bin/env bash
printf '%s\n' "\$\$" > "$root/worker"
exec sleep 300
SLOW
install -m 0755 "$root/slow" "$support/container-startup.sh"
[[ "$(timeout 20 bash "$support/container-entrypoint.sh" printf 'command ran')" == 'command ran' ]]
for _attempt in {1..50}; do
    if [[ -s "$root/worker" ]]; then break; fi
    sleep 0.1
done
worker=$(cat "$root/worker")
kill -0 "$worker"
kill "$worker"
printf '#!/usr/bin/env bash\ntouch "%s"\nexit 1\n' "$root/failed" > "$root/failing"
install -m 0755 "$root/failing" "$support/container-startup.sh"
[[ "$(timeout 20 bash "$support/container-entrypoint.sh" printf 'command ran')" == 'command ran' ]]
for _attempt in {1..50}; do
    if [[ -e "$root/failed" ]]; then break; fi
    sleep 0.1
done
[[ -e "$root/failed" ]]
# A directory in place of the log makes it unwritable even for root.
log=/var/log/t3-code-startup.log
mv "$log" "$root/saved-log"
mkdir "$log"
[[ "$(timeout 20 bash "$support/container-entrypoint.sh" printf 'command ran' 2>"$root/warning")" == 'command ran' ]]
grep -F "Cannot write $log" "$root/warning"
rmdir "$log"
mv "$root/saved-log" "$log"
echo 'PASS: slow or failing T3 startup does not hold up the container command.'
