For Ubuntu 26.04 LTS use `mcr.microsoft.com/devcontainers/base:ubuntu26.04` with `"remoteUser": "vscode"`. T3 runs as that non-root user. The Feature installs T3 and a sandboxed browser without installing or changing Node.js/npm.

Publish port 3773 on loopback, for example `"runArgs": ["--publish", "127.0.0.1:37730:3773", "--shm-size=1g"]`. Choose a free fixed host port per project. Inside the container run `t3-code-pair --base-url http://127.0.0.1:37730` with that host port. Paste the private five-minute link into the desktop app, then use **Open in this environment's browser** for development URLs.

**T3 accepts connections only through the local Docker bridge gateway.** The Feature requires a T3 runtime with managed policy support (tested with 0.1.18 and nightly). It installs `/etc/t3code/policy.json` and refuses a conflicting policy. T3 Connect is disabled and unlinked. Linked environments, remote preview tunnels, webhook tasks and product telemetry are disabled. Check `t3 policy show`.

T3 requires device pairing permission even for the local Mac. The server listens on container loopback. A TCP forwarder accepts only the Docker bridge gateway. T3 starts without LAN or Tailscale Serve and refuses a detected Tailscale installation in the container. Docker Desktop controls the host bind. Only publish on `127.0.0.1`, never forward externally, and use trusted projects. Administrators and users with shell access can forward ports independently.

Set `workspace` explicitly when `/workspaces` contains multiple directories and there is no `/workspace`. Check `t3-code-status` for startup failures. Run `t3-code-browser-check` and inspect `/var/log/t3-code-startup.log` if Chrome fails. The check blocks T3 while the container stays usable.

`version: "latest"` follows `channel` (`stable` or `nightly`); an exact version stays pinned. Startup updates have a preparation-only deadline and preserve the installed runtime on failure. The host `update.sh PROJECT` updates a running server without rebuilding; activation can interrupt T3 tasks. Failed readiness restores the prior runtime and saved state.

The Feature mounts only `/var/lib/t3-code`. Add explicit per-project home/provider mounts when needed; the repository examples include a selected-user home volume. `repairHomeOwnership` opts into UID/GID repair of that selected home.

`t3-code-status --json` reports the installation receipt and last update. `t3-code-prune` previews conservative retention; `--apply` removes only expired attributable artifacts. Unknown caches and recovery data remain protected.

Chrome retains its own sandbox. `seccomp=unconfined` permits browser user namespaces; no privileged mode or extra capabilities are requested. A tighter host-provided seccomp policy requires separate compatibility validation.

When combined with Docker-in-Docker, that other Feature requests privileged mode. On Ubuntu hosts with AppArmor's unprivileged-user-namespace restriction, privileged containers can lose Chrome's usable namespace sandbox. Configure a suitable host AppArmor/user-namespace policy before combining these Features. The CI Docker composition job permits user namespaces on its disposable runner and restores the original policy afterward; the T3 Feature never changes host policy or disables Chrome's sandbox.

The Feature and examples also set `T3CODE_TELEMETRY_ENABLED="false"`, `DO_NOT_TRACK="1"` and `T3CODE_OTEL_SDK_DISABLED="true"`. The last setting disables OpenTelemetry export by default. Other tools may honor `DO_NOT_TRACK`. Changing these variables cannot override the managed product telemetry restriction. The desktop app and provider CLIs have their own settings.
