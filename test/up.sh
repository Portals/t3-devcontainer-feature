#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
if [[ ! -f "$root/.devcontainer/devcontainer.json" ]]; then
    "$root/setup.sh" "$root"
fi
node - "$root/.devcontainer/devcontainer.json" <<'NODE'
const fs = require('node:fs');
const { features = {} } = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
if (!features['./features/t3-code-server']) throw new Error('Expected the local ./features/t3-code-server Feature.');
NODE
feature="$root/.devcontainer/features/t3-code-server"
mkdir -p "$feature"
cp -R "$root/src/t3-code-server/." "$feature/"
devcontainer up --workspace-folder "$root" "$@"
