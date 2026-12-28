# T3 Code Server devcontainer feature

Run T3 and its sandboxed browser as a non-root user in an Ubuntu 26.04 LTS devcontainer. The Feature uses the [official standalone installer](https://t3.codes/install.sh) without installing or changing Node.js or npm in the container.

## Quick start on Docker Desktop

Start Docker Desktop and make sure Node.js and the [Dev Container CLI](https://github.com/devcontainers/cli) are on your Mac's PATH. From this checkout, configure a project that has no devcontainer yet.

```sh
project=/absolute/path/to/project
./setup.sh "$project"
devcontainer up --workspace-folder "$project"
```

T3 updates and starts in the background, so it does not hold up the container, other Features or your setup commands. Startup progress is in `/var/log/t3-code-startup.log`. Check `devcontainer exec --workspace-folder "$project" t3-code-status`. Once it shows `HTTP 200`, run `./pair.sh "$project"` and paste the private five-minute pairing URL into the desktop app.

The [local example](examples/devcontainer.json) uses the stable channel and publishes only on loopback. Match the desktop and server channels. Run `devcontainer exec --workspace-folder "$project" bash` to enter the container. Open development URLs with **Open in this environment's browser**.

**Chrome keeps its sandbox.** The launcher enforces `T3CODE_SERVER_BROWSER_SANDBOX=1` for T3's server browser, including after updates. To allow user namespaces, the Feature requests `seccomp=unconfined`, which removes Docker's syscall filter for the entire project container. It does not request privileged mode or change the Docker daemon. Use trusted projects and follow your host's container policy.

For an existing devcontainer, merge these fields into your configuration. Copy `src/t3-code-server` into `.devcontainer/features/` first, preserving any local changes. Microsoft's Ubuntu 26.04 tag is `ubuntu26.04` with no hyphen.

```json
{
  "image": "mcr.microsoft.com/devcontainers/base:ubuntu26.04",
  "remoteUser": "vscode",
  "features": {
    "./features/t3-code-server": {}
  },
  "runArgs": ["--publish", "127.0.0.1:37730:3773", "--shm-size=1g"]
}
```

Choose a free, fixed host port for each project. Keep the `127.0.0.1` prefix so the desktop address stays private and works after a rebuild. `setup.sh` picks and saves a free port. For registry installs see the [GHCR example](examples/ghcr-devcontainer.json) and the [Feature reference](src/t3-code-server/README.md).

With a volume clone or no Feature checkout on the Mac, run this inside the container as the development user. Substitute the host port from your `--publish` entry.

```sh
t3-code-pair --base-url http://127.0.0.1:37730
```

Paste the private link into the desktop app within five minutes. It grants terminal and file access. Keep it out of logs, issues and chat. The host helper `./pair.sh "$project"` checks Docker's actual mapping and runs the same command.

## Local access

**T3 accepts connections only through the local Docker bridge gateway.** The Feature installs a [managed policy](src/t3-code-server/policy.json) that disables and unlinks T3 Connect for this container and disables linked environments, remote preview tunnels, webhook tasks and product telemetry. The server-side browser still renders and streams tabs. T3 0.1.18 and current nightly support the policy. Installation refuses to overwrite a different policy. A missing, changed or unsupported policy blocks T3. Check `t3 policy show` inside the container.

T3 treats even a Mac paired over loopback as a paired device. Removing `remote` from its [client policy](https://github.com/pingdotgg/t3code/blob/v0.1.18/docs/user/managed-policy.md#clients-and-t3-connect) would revoke those sessions and disable pairing. Instead the Feature binds T3 to container loopback. A separate TCP forwarder accepts only the Docker bridge gateway after T3 confirms the policy. The launcher refuses LAN and Tailscale Serve options, and startup refuses an installed Tailscale CLI, socket or interface. Pairing links omit relay and access-management write permissions.

**The host controls publication.** Use a normal Docker bridge, never host networking, public port mappings or external forwarding. An in-container command cannot inspect Docker Desktop's host mapping or prevent forwarding on the Mac. Check `docker port CONTAINER 3773/tcp` on the Mac for exactly one `127.0.0.1:PORT` binding. The Feature does not mount the Docker socket. Treat the development user, administrators, privileged containers and anyone with terminal access as trusted. They can run other binaries or forward ports themselves.

## Startup troubleshooting

- If the sandboxed browser fails, only T3 stops. Check `t3-code-status` (or `startupError` in `t3-code-status --json`), `/var/log/t3-code-startup.log` and `/var/lib/t3-code/logs/server.log`. Run `t3-code-browser-check` as the development user. Docker-in-Docker requests privileged mode. On some Docker hosts, AppArmor's `kernel.apparmor_restrict_unprivileged_userns` can prevent Chrome from creating its sandbox. Check the Docker host's namespace policy with its administrator. On Docker Desktop that host is a Linux VM. Keep Chrome sandboxed. After fixing the cause, run `t3-code-start`. If the image's browser executable is missing from the volume, restarting the container saves the incomplete directory beside the replacement as `.damaged-*` and restores the browser from the image.
- With `workspace: "auto"`, the Feature uses `/workspace` first. If multiple directories exist under `/workspaces`, including hidden folders such as `.worktrees`, set the Feature option `"workspace": "/workspaces/my-repo"` and rebuild. With no checkout the fallback is the development user's home.

## T3 telemetry and diagnostics

The managed policy turns off product telemetry and relay tracing even if saved settings or environment variables request them. The Feature and examples also set `DO_NOT_TRACK=1`, `T3CODE_TELEMETRY_ENABLED=false` and `T3CODE_OTEL_SDK_DISABLED=true`. The last setting disables OpenTelemetry export by default. Other tools may honor `DO_NOT_TRACK`. Local logs, update checks, provider requests and pairing still work. The Mac desktop app and provider CLIs have their own settings. See [T3's telemetry documentation](https://github.com/pingdotgg/t3code/blob/v0.1.18/docs/user/telemetry.md).

## Updates and storage

`channel` accepts `stable` or `nightly`. With `version: "latest"`, startup follows that channel without a new Feature release. An exact `version` pins the runtime at build time, startup and in the host updater. `autoUpdate: false` disables channel checks; an exact pin is still reconciled at startup. `startupUpdateTimeout` defaults to 120 seconds and bounds preparation only; activation and rollback are never force-killed by this deadline.

Update T3 in a running container:

```sh
./update.sh /path/to/project
```

The updater verifies the standalone runtime and matching browser, snapshots T3 state and restarts T3 without rebuilding the container. This can interrupt active T3 tasks and terminals. Failed readiness restores the previous runtime and saved state. An update interrupted by a container stop is rolled back the same way at the next start. `t3-code-start` and `t3-code-stop` wait for a running update or startup, then take effect. `--check` makes no changes (exit 2 means an update is available); `--version VERSION` selects a one-time exact release. `--channel stable|nightly` overrides channel selection when `version` is `latest`; a configured exact pin takes precedence. Editing Feature update arguments and running `update.sh` applies those settings without a rebuild.

The Feature mounts only `/var/lib/t3-code`, preserving T3 history, pairing, browser data, worktrees and runtime recovery data. The examples explicitly mount the selected user's home to retain user-installed tools and provider logins. Set `repairHomeOwnership: true` for that private home volume when UID/GID changes are expected. Other users' homes are left alone. Put system packages in the image or other Features.

Inside the container, `t3-code-status --json` reports the last update and install receipt. Receipts record the bootstrap script hash and compare GitHub's archive digest with the vendor's `SHA256SUMS`. If GitHub's API refuses the lookup, usually because a shared IP address hit its rate limit, the Feature relies on `SHA256SUMS` alone and the receipt says `digestSource: "release-checksums"`. In that case a nightly is never replaced by an older one, and a network error leaves the installed version in place. The official installer verifies the archive itself. Set `installerSha256` to pin the bootstrap script itself. Reapplying the Feature on a prebuilt image verifies and reuses an identical runtime.

`t3-code-prune` previews expired managed runtimes, browser archives and committed backups, retaining the newest three of each. `--keep N --apply` performs cleanup. Active/rollback versions, live browsers, retained-backup dependencies, incomplete recovery data and unattributed artifacts are protected. Worktrees and user data are never pruning targets. Cleanup is manual.

The bundled `$worktree-cleanup` skill tracks resources owned by individual worktrees and preserves unfinished work and shared environments. It installs into `~/.agents/skills` on first start and preserves customizations.

[GitHub Actions tests](.github/workflows/test.yaml) cover both channels on Ubuntu 26.04, amd64/arm64, persistence, prebuilt image reuse, compatibility and failure recovery. [Run checks locally](test/README.md).

## Publishing

Change the Feature's `version` for each Feature release; new T3 releases do not require this. Generate the reference with:

```sh
devcontainer features generate-docs --project-folder ./src --namespace portals/t3-devcontainer-feature --github-owner Portals --github-repo t3-devcontainer-feature
```

Run **Release features** on `main`. All tests pass before the official `devcontainers/action` publishes the Feature and version aliases. The workflow then removes the generated collection index, leaving only `t3-code-server` in GHCR. A fresh registry install verifies the browser and updater. Publishing uses the repository's scoped `GITHUB_TOKEN`.
