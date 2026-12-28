#!/usr/bin/env bash
set -euo pipefail
project=${1:?Usage: ./pair.sh /absolute/path/to/project}
project=$(cd "$project" && pwd)
container=$(docker ps -q --filter "label=devcontainer.local_folder=$project")
[[ -n "$container" && "$container" != *$'\n'* ]] || { echo 'Expected one running devcontainer for this project.' >&2; exit 1; }
container_port=$(docker exec "$container" bash -c 'source /etc/t3-code.env; printf "%s" "$T3_PORT"')
[[ "$container_port" =~ ^[0-9]+$ ]]
endpoint=$(docker port "$container" "$container_port/tcp")
[[ "$endpoint" =~ ^127\.0\.0\.1:([0-9]+)$ ]] || { echo 'Expected a loopback-only published T3 port.' >&2; exit 1; }
base_url="http://127.0.0.1:${BASH_REMATCH[1]}"
exec docker exec -u 0 "$container" /usr/local/bin/t3-code-pair --base-url "$base_url"
