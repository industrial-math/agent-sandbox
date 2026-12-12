# Updates and maintenance

## Images

=== "Quadlet"

    The units carry `AutoUpdate=registry`. Enable the timer once as the sandbox user and
    new images are pulled and the services restarted automatically:

    ```bash
    systemctl --user enable --now podman-auto-update.timer
    podman auto-update            # by hand
    ```

=== "Compose"

    ```bash
    docker compose pull && docker compose up -d
    ```

Images are rebuilt on every push to `main` and weekly (new Julia releases, base image
fixes). Each is also tagged `<flavor>-YYYYMMDD` if you want to pin a date.

## Agent CLIs (Claude Code, Codex, Antigravity)

The CLIs are installed at container start, so a restart updates them:

- `CLAUDE_CODE_VERSION` in `claude-code.env`: `stable` (default), `latest`, or an exact
  version.
- `CODEX_VERSION` in `codex.env`: `latest` (default) or an exact version.
- `ANTIGRAVITY_VERSION` in `antigravity.env`: `latest` (default) or an exact
  `<version>-<build>`.

Channels are checked at most once a day, and a failed download keeps the installed
version. To force a check, delete `/opt/claude-code/.checked-*`,
`/opt/codex/.checked-latest` or `/opt/antigravity/.checked-latest` as root in the
container and restart it.

## Add-on files

`setup.sh` copies each add-on's commands, notes and start hooks to
`~/.config/agent-sandbox/addons/<addon>/` of the sandbox user when the add-on is enabled.
After pulling a newer checkout of this repository, refresh them, then restart the
instance:

```bash
./setup.sh add-addon <name> <addon>...     # e.g. add-addon web texlive notify
```

`add-addon` with add-ons the instance already has only rewrites their files and
drop-ins; env files are kept. Compose mounts the add-on folders from the checkout, so a
restart is enough there.

## Resetting state

Stop the sandbox, then remove the volume you want to reset, e.g.:

```bash
podman volume rm agent-sandbox-julia-depot
```

The volumes are listed in [Paths and volumes](../reference/paths-volumes.md). Most are
shared by all instances on the machine.
