# claude-code

*Claude Code in the sandbox.*

Installs [Claude Code](https://docs.anthropic.com/en/docs/claude-code) when the container
starts and mounts its config folder, `~/.claude`. Without this add-on (or
[codex](codex.md)) the sandbox has no coding agent, and the gateway doesn't let
it reach Anthropic at all. `setup.sh` adds it unless you pick only `--addon codex`.

- **The CLI** is not in the image. At start, the add-on's hook runs
  `libexec/install-claude-code` as root (before the entrypoint drops to `agent`) and
  installs into the named volume `agent-sandbox-claude-cli` at `/opt/claude-code`:
  root-owned, so the agent can run but not replace it, and shared, so each version is
  downloaded once per machine. `claude` is linked into `/opt/agent-sandbox/bin` (on
  `PATH`, also for `podman exec`). Claude Code's own auto-updater is off.
- **`CLAUDE_CODE_VERSION`** in `claude-code.env`: `stable` (default) or `latest` are
  checked at most once a day (`CLAUDE_CODE_CHECK_MINUTES`), an exact version such as
  `2.1.30` pins it. If a download fails, the version already in the volume is kept.
- **`~/.claude`** (login, settings, memory): the named volume `agent-sandbox-claude`,
  shared by all instances, so you log in once. `setup.sh --claude-config /path` mounts a
  host folder instead (Compose: `CLAUDE_CONFIG=/path` in `.env`).
- **Managed CLAUDE.md:** the hook copies the sandbox's environment notes
  (`/etc/agent-sandbox/AGENTS.md`: image layers + every add-on's `claude.md`) to
  `/etc/claude-code/CLAUDE.md`, which Claude Code loads in every session. Root-owned and
  outside `~/.claude`, so it always matches the image and the active add-ons.
- **Firewall:** the gateway reads `claude-code.env` and allowlists its `*_HOST` values:
  `api.anthropic.com`, `claude.ai`, `console.anthropic.com`, `platform.claude.com`,
  `downloads.claude.ai` and `*.frame.claudeusercontent.com` (artifacts).
- **Telemetry:** off (`DISABLE_TELEMETRY`, `DISABLE_ERROR_REPORTING`), as is the
  auto-updater (`DISABLE_AUTOUPDATER`). The add-on doesn't set
  `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`, because that also turns artifacts off.

## Artifacts

Claude can publish reports as [artifacts](https://code.claude.com/docs/en/artifacts):
pages on claude.ai, private to the account Claude is logged in with until you share them
from the page header. With the [matrix](matrix.md) add-on, Claude puts its reports there
and posts only the link to the reports room.

What it takes:

- **A claude.ai login** (`/login`) on a Pro, Max, Team or Enterprise plan. Sessions that
  use an `ANTHROPIC_API_KEY` (e.g. from `sandbox.env`) can't publish. On Team and
  Enterprise, artifacts must be on in the organisation's settings.
- **An interactive session**, as in `claude --dangerously-skip-permissions`. In
  `claude -p` runs artifacts are off by default.
- **`*.frame.claudeusercontent.com` allowlisted**, which `CLAUDE_CODE_ARTIFACT_HOST` in
  `claude-code.env` does. Claude reads an artifact from there to update it. If your
  `claude-code.env` predates this line, add it and restart the gateway.

`CLAUDE_CODE_ARTIFACT_AUTO_OPEN=0` keeps Claude Code from opening a browser in the
sandbox on each publish. To turn artifacts off, set `CLAUDE_CODE_DISABLE_ARTIFACT=1` in
`sandbox.env`.

Whatever Claude can read, it can put in an artifact, as with any allowed host: the page
lands in your own claude.ai account, but sharing it is up to you.

## Setup

Quadlet: part of every `setup.sh` run (or `--addon claude-code` next to `--addon codex`).
Log in once: `podman exec -it -u agent <name> claude`.

Compose: `cp ../../addons/claude-code/claude-code.env.example claude-code.env` in
`deploy/compose`, then add `-f ../../addons/claude-code/compose.yaml` (the default
`COMPOSE_FILE` in `.env.example` already does). The file must be readable by uid 1000 in
the agent.
