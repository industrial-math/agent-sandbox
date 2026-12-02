# texlive

*LaTeX from one shared TeX Live.*

TeX Live is too large for the images (a full install is about 8 GB), and downloading it
at every start would be slow. So this add-on keeps **one** TeX Live per host in a
named volume, `agent-sandbox-texlive`, and mounts it read-only into every sandbox that
has the add-on:

- `addons/texlive/texlive.sh` installs it once with `install-tl`, in a one-shot
  container that writes the volume. That container has normal network access (it's you
  installing, not the agent), so CTAN never has to be allowlisted in a gateway.
- The sandboxes mount the volume at `/opt/texlive`, read-only. At start, the add-on's
  hook links the TeX Live commands (`pdflatex`, `lualatex`, `latexmk`, `biber`, ...) into
  `/opt/agent-sandbox/bin`, which is on `PATH`.
- Packages are added and updated on the host with `texlive.sh tlmgr …` /
  `texlive.sh update`. The agent can't change the installation, and it needs no
  network for TeX.
- XeTeX looks fonts up by name through fontconfig. After every change, `texlive.sh`
  builds any missing formats (`fmtutil-sys --missing`) and writes
  `/opt/texlive/fontconfig/texlive.conf` (the TeX Live font folders) plus a prebuilt
  font cache into the volume. The start hook links that file to
  `/etc/fonts/conf.d/09-texlive.conf`, so `\setmainfont{TeX Gyre Pagella}` works in
  `xelatex` too. The one-shot container installs fontconfig for this if its image lacks
  it.
- What TeX writes per user (the luaotfload font cache, `fmtutil --user` formats) goes to
  `~/.cache/texlive/<year>/` in the shared cache volume, so it is built once, not once
  per sandbox start.

## Setup

The files mentioned below are in [`addons/texlive/`](https://github.com/industrial-math/agent-sandbox/tree/main/addons/texlive) of the repository.

=== "Quadlet"

    1. Install TeX Live, as your normal user (like `setup.sh`; it runs the container as the
       sandbox user with `sudo`):
       ```bash
       addons/texlive/texlive.sh install                   # scheme-medium, about 2 GB
       addons/texlive/texlive.sh install --scheme full     # everything, about 8 GB
       ```
       Pass `--sandbox-user` if it isn't `agent-sandbox`. This takes from a few minutes
       (medium) to an hour (full), depending on the mirror.
    2. Enable the add-on: `setup.sh … --addon texlive` or, for an existing instance,
       `setup.sh add-addon <name> texlive`. Then `systemctl --user daemon-reload` and
       restart the instance as the sandbox user. There is no env file to fill in.

    One installation serves every instance of the sandbox user.

=== "Compose"

    1. Install TeX Live into a Docker volume (as a user that can run `docker`):
       ```bash
       addons/texlive/texlive.sh --engine docker install
       ```
       With Podman Compose, use `--engine podman --sandbox-user "$USER"`.
    2. Add `-f ../../addons/texlive/compose.yaml` (or add it to `COMPOSE_FILE`). The volume
       is declared `external`, so Compose refuses to start until step 1 created it.

Check it inside the sandbox: `podman exec -u agent <name> pdflatex --version`. The agent's
start log shows `texlive: TeX Live <year>, N commands on PATH`.

Units you maintain yourself: see [Installing by hand](../concepts/addons.md#installing-by-hand).

## Maintaining it

All commands run as your normal user on the host; options such as `--sandbox-user` or
`--engine docker` go before the command.

```bash
addons/texlive/texlive.sh info                        # release, scheme, size, repository
addons/texlive/texlive.sh tlmgr install siunitx biblatex   # more packages
addons/texlive/texlive.sh tlmgr install collection-fontsextra
addons/texlive/texlive.sh update                      # tlmgr update --self --all
```

New packages are visible in running sandboxes at once. A package that brings a new
command (a script in `bin/`) needs a restart of the sandbox before that command is on
`PATH`.

**Yearly releases.** `tlmgr` doesn't update from one TeX Live release to the next;
`update` says so when a new release is out. Run `texlive.sh install` again: it installs
the new release next to the old one (`/opt/texlive/<year>/`), switches
`/opt/texlive/current` to it and deletes the old one. The sandboxes keep running and use
the new release from then on. The new release gets the scheme of the old one (unless
you pass `--scheme`) and every package you added with `tlmgr install` that is still in
TeX Live.

### Options of `texlive.sh`

| Option | Default | |
|---|---|---|
| `--scheme S` | `medium` | `install-tl` scheme: `minimal`, `basic`, `small`, `medium`, `full`, ... |
| `--packages LIST` | `latexmk` | Packages or collections installed after the scheme (space- or comma-separated) |
| `--mirror URL` | `https://mirror.ctan.org/systems/texlive/tlnet` | TeX Live repository. The default picks a mirror near you; the install uses one mirror throughout |
| `--force` | | Install again even if this release is installed |
| `--sandbox-user U` | `agent-sandbox` | Whose Podman holds the volume (`"$USER"` = yours) |
| `--engine E` | `podman` if installed | `podman` or `docker` (Docker runs as you; `--sandbox-user` is ignored) |
| `--volume V` | `agent-sandbox-texlive` | Volume name, or an absolute host folder. Change the add-on's drop-in or compose overlay to match |
| `--image IMAGE` | `<registry>/agent-sandbox:minimal` | Image of the one-shot container: needs bash, perl, curl, tar and flock |
| `--registry REG` | `$AGENT_SANDBOX_REGISTRY` or `ghcr.io/industrial-math` | Registry of the default image (`localhost` for images from `build.sh`) |

`texlive.sh shell` opens a root shell in the one-shot container with TeX Live on
`PATH`, for anything the commands above don't cover.

### Layout of the volume

| Path | |
|---|---|
| `/opt/texlive/<year>/` | One release (`bin/<arch>/`, `texmf-dist/`, `texmf-var/`, ...) |
| `/opt/texlive/current` | Symlink to the release in use; the commands on `PATH` point through it |
| `/opt/texlive/texmf-local/` | `TEXMFLOCAL`: your own site-wide files, kept across releases |

Docs and sources of the packages are not installed, to save space (`texdoc` finds
nothing).

## Use (inside the sandbox)

```bash
latexmk -pdf -interaction=nonstopmode -halt-on-error main.tex
latexmk -lualatex main.tex
kpsewhich siunitx.sty          # is a package installed?
```

The agent's notes tell it that it can't install packages and to report a missing one
instead. Files in the project folder or in `~/texmf` (`TEXMFHOME`) are found as usual,
so a single `.sty` can also live in the project.

## Troubleshooting

`WARN: texlive: no TeX Live in /opt/texlive`
:   The volume is empty: TeX Live wasn't installed yet, or into another user's or
    engine's volume. Run `texlive.sh info` with the same `--sandbox-user` / `--engine`,
    install if needed, and restart the sandbox. Note that `podman volume prune` deletes
    the volume while no sandbox with the add-on is running.

`sudo: … podman … cannot connect` or cgroup warnings
:   `texlive.sh` reaches the sandbox user's Podman through `sudo` and its systemd user
    instance, which needs lingering (`setup.sh` enables it). Alternatively run it as
    the sandbox user itself (`sudo machinectl shell agent-sandbox@`, then
    `texlive.sh --sandbox-user agent-sandbox …` from a copy of the script).

`I can't find the format file xelatex.fmt`, or XeTeX can't find a TeX Live font by name
:   Installs made before fontconfig support lack the xetex formats and the font
    snippet. Run `texlive.sh update` (it adds both). The sandbox side (linking the
    snippet into `/etc/fonts/conf.d`) is the add-on's start hook, which `setup.sh`
    copied when the add-on was enabled: refresh it from the current checkout with
    `./setup.sh add-addon <name> texlive` (Quadlet; Compose mounts the checkout
    directly), then restart the sandbox. The start log should show
    `texlive: TeX Live fonts registered with fontconfig`, and `fc-list | grep -i gyre`
    should list the TeX Gyre fonts. If you
    built `xelatex.fmt` yourself with `fmtutil-user`, delete that copy afterwards
    (`rm -r ~/.cache/texlive/*/texmf-var/web2c` inside the sandbox): a user format
    shadows the system one and breaks after the next update of XeTeX. If `xetex` needs
    libraries the sandbox image lacks, the start log says so; use a `-utils` flavor
    then.

`checksum mismatch for install-tl-unx.tar.gz`
:   The mirror was updating. Try again, or pick a mirror with `--mirror`.

`tlmgr: … older than remote repository`
:   A new yearly release is out; see [Yearly releases](#maintaining-it).
