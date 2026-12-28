import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

test('setup and registry examples use Ubuntu 26.04, loopback and telemetry opt-outs', t => {
    const root = fileURLToPath(new URL('../', import.meta.url));
    const project = mkdtempSync(path.join(tmpdir(), 't3 setup-'));
    t.after(() => rmSync(project, { recursive: true, force: true }));
    execFileSync(path.join(root, 'setup.sh'), [project]);
    const json = file => JSON.parse(readFileSync(file, 'utf8'));
    const local = json(path.join(project, '.devcontainer/devcontainer.json'));
    const registry = json(path.join(root, 'examples/ghcr-devcontainer.json'));
    const feature = json(path.join(project, '.devcontainer/features/t3-code-server/devcontainer-feature.json'));
    assert.ok(local.features['./features/t3-code-server']);
    const major = feature.version.split('.')[0];
    assert.ok(registry.features[`ghcr.io/portals/t3-devcontainer-feature/t3-code-server:${major}`]);
    for (const config of [local, registry, json(path.join(root, 'examples/devcontainer.json'))]) {
        assert.equal(config.image, 'mcr.microsoft.com/devcontainers/base:ubuntu26.04');
        assert.equal(config.remoteUser, 'vscode');
        assert.match(config.runArgs[1], /^127\.0\.0\.1:[1-9]\d{0,4}:3773$/);
    }
    for (const { containerEnv } of [feature, local, registry]) {
        assert.equal(containerEnv.DO_NOT_TRACK, '1');
        assert.equal(containerEnv.T3CODE_TELEMETRY_ENABLED, 'false');
        assert.equal(containerEnv.T3CODE_OTEL_SDK_DISABLED, 'true');
        assert.equal(containerEnv.OTEL_SDK_DISABLED, undefined);
    }
});
