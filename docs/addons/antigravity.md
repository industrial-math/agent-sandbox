# antigravity

*Google's Antigravity CLI in the sandbox, for Gemini models.*

Installs the [Antigravity CLI](https://github.com/google-antigravity/antigravity-cli)
(`agy`) when the container starts and mounts its home folder, `~/.gemini`. Works next to
[claude-code](claude-code.md) and [codex](codex.md), or alone.

- **The CLI** is not in the image. At start, the add-on's hook runs
  `libexec/install-antigravity` as root and installs into the named volume
  `agent-sandbox-antigravity-cli` at `/opt/antigravity` (root-owned, shared by all
  instances). It downloads the same file as Google's `install.sh`: the CLI's own update
  manifest names the current release and its sha512, and the tarball comes from Google's
  `storage.googleapis.com` bucket and is checked against that checksum. `agy` is linked
  into `/opt/agent-sandbox/bin` (on `PATH`). The binary is about 300 MB; the volume keeps
  the two newest releases.
- **`ANTIGRAVITY_VERSION`** in `antigravity.env`: `latest` (default, checked at most once
  a day) or an exact release `<version>-<build>` such as `1.5.25-4542227695927296`. Google
  only publishes the checksum of the current release, so an older exact release also
  needs **`ANTIGRAVITY_SHA512`** (the tarball's sha512, as `sha512sum` prints it). A
  failed download keeps the installed release.
- **No self-updates:** `AGY_CLI_DISABLE_AUTO_UPDATE=true` is set in the container. The
  CLI's own updater would try to replace the root-owned binary; updates come from the
  entrypoint instead. Don't run `agy update`.
- **`~/.gemini`** (login token, `antigravity-cli/settings.json`, rules, skills,
  conversations): the named volume `agent-sandbox-antigravity`, shared by all instances of
  the sandbox user, so one login serves them all. Compose can use a host folder instead
  (`ANTIGRAVITY_CONFIG` in `.env`). The folder is shared with Google's older Gemini CLI,
  which isn't installed here.
- **Environment notes:** the hook links `~/.gemini/AGENTS.md`, which `agy` reads as a
  global rules file, to `/etc/agent-sandbox/AGENTS.md` (the same text Claude Code gets as
  its managed CLAUDE.md). If you keep an `AGENTS.md` of your own there, the hook leaves it
  alone and says so in the log; put your own global rules into `~/.gemini/GEMINI.md`
  instead to keep both.
- **Permissions** stay as you configure them. `agy --dangerously-skip-permissions` is the
  counterpart of `claude --dangerously-skip-permissions`; Google's denylist of dangerous
  commands still applies. The CLI's own terminal sandbox (`--sandbox`) is off by default
  and not needed here: the container and the gateway are the sandbox.
- **Firewall:** the gateway reads `antigravity.env` and allowlists
    - the Antigravity backend, its config and feature flags: `cloudcode-pa.googleapis.com`,
      `daily-cloudcode-pa.googleapis.com`, `cloudaicompanion.googleapis.com`,
      `aicode.googleapis.com`, `antigravity-unleash.goog`;
    - the Gemini API for API keys: `generativelanguage.googleapis.com`;
    - sign-in and token refresh: `accounts.google.com`, `oauth2.googleapis.com`,
      `www.googleapis.com`;
    - downloads: the update manifest
      (`antigravity-cli-auto-updater-974169037036.us-central1.run.app`) and
      `storage.googleapis.com`.

    Google doesn't publish this list; it follows what the CLI contacts (as collected by
    [agy-container](https://github.com/lmmx/agy-container)). Telemetry hosts
    (`play.googleapis.com`, `firebaselogging-pa.googleapis.com`) are not on it. An
    allowed `storage.googleapis.com` reaches every public bucket; with an exact
    `ANTIGRAVITY_VERSION` already installed you can drop `ANTIGRAVITY_DOWNLOAD_HOST`.
    Gemini Enterprise and Vertex AI accounts need their regional endpoints too (the
    commented `ANTIGRAVITY_ENTERPRISE_HOST` line). If something still fails, the gateway
    log names the blocked host.

## Login

The OAuth token from a Google sign-in has a broad scope (it includes `cloud-platform`).
The gateway only lets the sandbox reach the hosts above, not general Google Cloud APIs,
but the agent can read the token, as it can read Claude's login in `~/.claude`. Use an
account you'd trust a coding agent with.

1. **Google account, inside the sandbox:**
   ```bash
   podman exec -it -u agent <name> agy login --no-browser
   ```
   Open the printed URL on any device and sign in. The browser is sent on to a
   `localhost` address that doesn't load; copy that whole address (or the code) from the
   address bar and paste it into the terminal. The token is stored as a file in
   `~/.gemini/antigravity-cli/` (there is no keyring in the container), and the CLI
   refreshes it from then on. `agy login --status` checks it.
2. **Gemini API key:** select the provider in `~/.gemini/antigravity-cli/settings.json`,
   ```json
   { "modelProvider": "gemini" }
   ```
   and pass the key from your shell to the `agy` session only (`-e` without a value takes
   it from your environment):
   ```bash
   GEMINI_API_KEY=... podman exec -it -u agent -e GEMINI_API_KEY <name> agy
   ```
   Don't put the key into `sandbox.env`, where every process sees it. The session and
   whatever it runs can still read it.

## Setup

Quadlet: `setup.sh … --addon antigravity` (plus `--addon claude-code` to keep Claude),
start, log in as above. An existing instance: `setup.sh add-addon <name> antigravity`.
The `~/.gemini` mount point is part of images built after this add-on was added; with an
older image a new named volume belongs to root and `agy` can't write to it (pull the
current image).

Compose, in `deploy/compose`:

```bash
cp ../../addons/antigravity/antigravity.env.example antigravity.env
docker compose -f compose.yaml -f ../../addons/antigravity/compose.yaml up -d
docker compose exec -u agent agent agy login --no-browser
docker compose exec -u agent agent agy
```

`antigravity.env` must be readable by uid 1000 in the agent: your own user with
`compose.podman.yaml`, otherwise `chown 1000 antigravity.env`. A host folder as
`ANTIGRAVITY_CONFIG` must be writable by uid 1000.

The agent log shows `Antigravity CLI <release> ready`. `could not fetch the release
manifest` or `checksum mismatch` means the download hosts are blocked or Google has
changed how it publishes the CLI; the installed release keeps working.
