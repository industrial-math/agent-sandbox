#!/bin/bash
# texlive add-on: installs and maintains ONE TeX Live for all sandboxes on this host,
# in the named volume agent-sandbox-texlive. Sandboxes with the add-on mount it
# read-only at /opt/texlive, so TeX Live is neither in the image nor downloaded at
# every start. This script runs a one-shot container (with normal network, not
# through a gateway: it is you installing, not the agent) that writes the volume.
#
# Run it as YOUR normal user, like setup.sh: it runs the container as the sandbox
# user (with sudo unless that is you), whose Podman storage holds the volume.
#
#   ./texlive.sh install [--scheme S] [--packages LIST] [--mirror URL] [--force]
#                           install the current TeX Live release (once per host).
#                           When a new yearly release is out, run it again: it installs
#                           the new release next to the old one (same scheme, plus the
#                           packages added to the old one), switches over, then deletes
#                           the old one.
#   ./texlive.sh update     tlmgr update --self --all
#   ./texlive.sh tlmgr ARG...   any tlmgr command, e.g. tlmgr install siunitx
#                           (texlive.sh options go before "tlmgr")
#   ./texlive.sh info       installed release, scheme, size, repository
#   ./texlive.sh shell      a root shell in the one-shot container (debugging)
#
#   --scheme S        install-tl scheme: minimal, basic, small, medium, full, ...
#                     (default: medium, about 2 GB; full is about 8 GB)
#   --packages LIST   packages/collections installed after the scheme, space- or
#                     comma-separated (default: latexmk)
#   --mirror URL      TeX Live repository (default:
#                     https://mirror.ctan.org/systems/texlive/tlnet, which picks a
#                     mirror near you)
#   --force           install again even if this release is installed already
#   --sandbox-user U  the sandbox user (default: agent-sandbox; "$USER" = yourself)
#   --engine E        podman (default if installed) or docker (Compose with Docker:
#                     runs as you, --sandbox-user is ignored)
#   --volume V        volume name or absolute host folder (default: agent-sandbox-texlive;
#                     the sandboxes' drop-in / compose overlay must mount the same)
#   --image IMAGE     image of the one-shot container (default:
#                     $AGENT_SANDBOX_REGISTRY/agent-sandbox:minimal, registry default
#                     ghcr.io/industrial-math); needs bash, perl, curl, tar, flock
#   --registry REG    registry for the default image ("localhost" for ./build.sh images)
set -euo pipefail

SCHEME=medium
SCHEME_SET=0
PACKAGES=latexmk
MIRROR=https://mirror.ctan.org/systems/texlive/tlnet
FORCE=0
SANDBOX_USER=agent-sandbox
ENGINE=
VOLUME=agent-sandbox-texlive
IMAGE=
REGISTRY=${AGENT_SANDBOX_REGISTRY:-ghcr.io/industrial-math}

usage() { sed -n '2,39p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "ERROR: $*" >&2; exit 1; }

CMD=
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --scheme)       SCHEME=$2; SCHEME_SET=1; shift 2 ;;
        --packages)     PACKAGES=$2; shift 2 ;;
        --mirror)       MIRROR=$2; shift 2 ;;
        --force)        FORCE=1; shift ;;
        --sandbox-user) SANDBOX_USER=$2; shift 2 ;;
        --engine)       ENGINE=$2; shift 2 ;;
        --volume)       VOLUME=$2; shift 2 ;;
        --image)        IMAGE=$2; shift 2 ;;
        --registry)     REGISTRY=$2; shift 2 ;;
        -h|--help)      usage; exit 0 ;;
        -*)             die "unknown option: $1 (see --help)" ;;
        *)
            [ -z "$CMD" ] || die "unexpected argument: $1 (see --help)"
            CMD=$1; shift
            # Everything after "tlmgr" is tlmgr's
            if [ "$CMD" = tlmgr ]; then ARGS=("$@"); break; fi ;;
    esac
done
case "$CMD" in
    install|update|info|shell) ;;
    tlmgr) [ ${#ARGS[@]} -gt 0 ] || die "tlmgr: which command? e.g. $0 tlmgr install siunitx" ;;
    "")    usage; exit 2 ;;
    *)     die "unknown command $CMD (install, update, tlmgr, info, shell)" ;;
esac
[[ "$SCHEME" =~ ^(scheme-)?[a-z]+$ ]] || die "--scheme: e.g. medium or full"
SCHEME=scheme-${SCHEME#scheme-}
PACKAGES=${PACKAGES//,/ }
[[ "$PACKAGES" =~ ^[A-Za-z0-9_.\ -]*$ ]] || die "--packages: package names, space- or comma-separated"
[[ "$MIRROR" =~ ^https?://[^[:space:]]+$ ]] || die "--mirror: an http(s) URL"
[[ "$VOLUME" =~ ^/[^:,[:space:]]*$ || "$VOLUME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] \
    || die "--volume: a volume name or an absolute path without ':' or ','"
IMAGE=${IMAGE:-$REGISTRY/agent-sandbox:minimal}

if [ -z "$ENGINE" ]; then
    if command -v podman >/dev/null; then ENGINE=podman
    elif command -v docker >/dev/null; then ENGINE=docker
    else die "neither podman nor docker found"; fi
fi
case "$ENGINE" in podman|docker) ;; *) die "--engine must be podman or docker" ;; esac

# The engine as the sandbox user: rootless Podman keeps its volumes per user
engine() {
    if [ "$ENGINE" = docker ] || [ "$SANDBOX_USER" = "$(id -un)" ]; then
        "$ENGINE" "$@"
    else
        local uid home
        uid=$(id -u "$SANDBOX_USER" 2>/dev/null) || die "user $SANDBOX_USER does not exist (--sandbox-user?)"
        home=$(getent passwd "$SANDBOX_USER" | cut -d: -f6)
        # Its systemd user instance runs (setup.sh enables linger), so point Podman at it
        (cd / && sudo -u "$SANDBOX_USER" -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$uid" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" podman "$@")
    fi
}

# ---------------------------------------------------------------------------
# What runs inside the one-shot container, as its root (= the sandbox user with
# rootless Podman). Layout of the volume, mounted at /opt/texlive:
#   /opt/texlive/<year>/        TEXDIR of a release (bin/<arch>/, texmf-dist/, ...)
#   /opt/texlive/current        -> <year>, the release the sandboxes use
#   /opt/texlive/texmf-local/   TEXMFLOCAL, kept across releases
# ---------------------------------------------------------------------------
# shellcheck disable=SC2016
IN_CONTAINER='
set -euo pipefail
umask 022
root=/opt/texlive
cmd=$1; shift
die() { echo "ERROR: $*" >&2; exit 1; }
case "$(uname -m)" in
    x86_64)        arch=x86_64-linux ;;
    aarch64|arm64) arch=aarch64-linux ;;
    *)             die "TeX Live has no binaries for $(uname -m) here" ;;
esac
for t in perl curl tar flock sha512sum; do command -v "$t" >/dev/null || die "the image lacks $t (--image?)"; done
exec 9>"$root/.lock"
flock -n 9 || { echo "Waiting for another texlive.sh on this volume ..."; flock 9; }

current=
if [ -L "$root/current" ] && [ -f "$root/current/.complete" ]; then current=$(readlink "$root/current"); fi
need_current() {
    [ -n "$current" ] || die "no TeX Live in this volume yet: run texlive.sh install first"
    export PATH="$root/current/bin/$arch:$PATH"
}
# XeTeX finds fonts through fontconfig, also while its formats are built: without
# fontconfig in this container, fmtutil silently skips the xetex formats
ensure_fontconfig() {
    command -v fc-cache >/dev/null && [ -e /etc/fonts/fonts.conf ] && return 0
    echo "Installing fontconfig into the one-shot container ..."
    { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends fontconfig; } >/dev/null \
        || die "could not install fontconfig (needed for the xetex formats); use an --image that has it"
}
# After every change: formats that are missing (fmtutil skips one when its engine
# fails), and the fontconfig snippet + font cache that make the TeX Live fonts
# findable by name for XeTeX. The sandboxes link the snippet into /etc/fonts/conf.d
# at start and read the prebuilt cache from the volume.
finish() {
    local conf=$root/fontconfig/texlive.conf
    export PATH="$root/current/bin/$arch:$PATH"
    fmtutil-sys --missing >/dev/null 2>&1 || true
    if command -v xelatex >/dev/null && ! kpsewhich -engine=xetex -progname=xelatex xelatex.fmt >/dev/null; then
        echo "WARN: the xelatex format could not be built; run texlive.sh shell, then fmtutil-sys --byfmt xelatex to see why." >&2
    fi
    mkdir -p "$root/fontconfig"
    cat > "$conf.tmp" <<CONF
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<!-- Written by addons/texlive/texlive.sh: the TeX Live fonts for fontconfig (XeTeX) -->
<fontconfig>
  <dir>$root/current/texmf-dist/fonts/opentype</dir>
  <dir>$root/current/texmf-dist/fonts/truetype</dir>
  <dir>$root/texmf-local/fonts/opentype</dir>
  <dir>$root/texmf-local/fonts/truetype</dir>
  <cachedir>$root/fontconfig/cache</cachedir>
</fontconfig>
CONF
    mv "$conf.tmp" "$conf"
    # Only these folders, cached only in the volume
    FONTCONFIG_FILE=$conf fc-cache -f >/dev/null 2>&1 \
        || echo "WARN: fc-cache failed; XeTeX in the sandboxes scans the TeX Live fonts on first use instead." >&2
    echo "Fonts for XeTeX: $(FONTCONFIG_FILE=$conf fc-list : family | wc -l) font faces of TeX Live registered with fontconfig."
    echo "The sandboxes pick them up at their next start (start hook of the add-on: refresh it with setup.sh add-addon <name> texlive if the instance was set up from an older checkout)."
}

case "$cmd" in
install)
    # shellcheck disable=SC2064
    tmp=$(mktemp -d); trap "rm -rf $tmp" EXIT
    # mirror.ctan.org redirects every request to some mirror: settle on one, so the
    # installer, its checksum and the packages come from the same place
    repo=$(curl -fsSL --retry 3 -o /dev/null -w "%{url_effective}" "$TL_MIRROR/") \
        || die "$TL_MIRROR is unreachable"
    repo=${repo%/}
    echo "Repository: $repo"
    curl -fsSL --retry 3 -o "$tmp/install-tl-unx.tar.gz" "$repo/install-tl-unx.tar.gz"
    curl -fsSL --retry 3 -o "$tmp/install-tl-unx.tar.gz.sha512" "$repo/install-tl-unx.tar.gz.sha512"
    want=$(awk "{print \$1; exit}" "$tmp/install-tl-unx.tar.gz.sha512")
    got=$(sha512sum "$tmp/install-tl-unx.tar.gz" | awk "{print \$1}")
    [ -n "$want" ] && [ "$want" = "$got" ] || die "checksum mismatch for install-tl-unx.tar.gz (mirror out of sync? try again or use --mirror)"
    tar -xzf "$tmp/install-tl-unx.tar.gz" -C "$tmp"
    src=$(find "$tmp" -mindepth 1 -maxdepth 1 -type d -name "install-tl-*" | head -n 1)
    [ -n "$src" ] || die "install-tl-unx.tar.gz has no install-tl-* folder"
    year=$(grep -oE "version [0-9]{4}" "$src/release-texlive.txt" | head -n 1 | awk "{print \$2}")
    [[ "$year" =~ ^[0-9]{4}$ ]] || die "could not read the release year from install-tl"
    dir=$root/$year
    if [ -f "$dir/.complete" ] && [ "$TL_FORCE" != 1 ]; then
        ln -sfn "$year" "$root/current"
        echo "TeX Live $year is installed already ($(cat "$dir/.scheme" 2>/dev/null || echo "scheme unknown"))."
        echo "Update it with: texlive.sh update. Install it again from scratch with: texlive.sh install --force"
        exit 0
    fi
    [ "$current" = "$year" ] && echo "NOTE: reinstalling the release the sandboxes use; TeX is unavailable in them until this finishes."
    rm -rf "$dir"
    scheme=$TL_SCHEME
    old_pkgs=
    if [ -n "$current" ] && [ "$current" != "$year" ]; then
        # A new release: the scheme of the old one (unless --scheme was given) and the
        # packages that were added to it come along
        [ "$TL_SCHEME_SET" = 1 ] || scheme=$(cat "$root/$current/.scheme" 2>/dev/null || echo "$TL_SCHEME")
        old_pkgs=$tmp/old.pkgs
        "$root/$current/bin/$arch/tlmgr" info --only-installed --data name 2>/dev/null \
            | LC_ALL=C sort -u > "$old_pkgs" || true
    fi
    # Formats and font maps of the release live in its folder; what a user
    # generates (luaotfload font cache, fmtutil --user) goes to the shared cache
    # volume of the sandboxes, per release.
    cat > "$tmp/texlive.profile" <<PROFILE
selected_scheme $scheme
TEXDIR $dir
TEXMFLOCAL $root/texmf-local
TEXMFSYSVAR $dir/texmf-var
TEXMFSYSCONFIG $dir/texmf-config
TEXMFVAR ~/.cache/texlive/$year/texmf-var
TEXMFCONFIG ~/.config/texlive/$year/texmf-config
TEXMFHOME ~/texmf
binary_$arch 1
instopt_adjustpath 0
instopt_adjustrepo 0
instopt_letter 0
instopt_portable 0
instopt_write18_restricted 1
tlpdbopt_autobackup 0
tlpdbopt_install_docfiles 0
tlpdbopt_install_srcfiles 0
PROFILE
    ensure_fontconfig
    echo "Installing TeX Live $year ($scheme) into $dir. This takes a while ..."
    perl "$src/install-tl" --profile "$tmp/texlive.profile" --repository "$repo"
    export PATH="$dir/bin/$arch:$PATH"
    # Later updates go through the redirector again (or the mirror you chose)
    tlmgr option repository "$TL_MIRROR"
    if [ -n "${TL_PACKAGES// /}" ]; then
        # shellcheck disable=SC2086
        tlmgr install $TL_PACKAGES
    fi
    if [ -s "$old_pkgs" ]; then
        tlmgr info --only-installed --data name | LC_ALL=C sort -u > "$tmp/new.pkgs"
        tlmgr info --data name | LC_ALL=C sort -u > "$tmp/available.pkgs"
        # Missing in the new release, still in the repository; binary packages
        # (name.<arch>) come with their parent
        LC_ALL=C comm -23 "$old_pkgs" "$tmp/new.pkgs" | grep -v "\.$arch\$" \
            | LC_ALL=C comm -12 - "$tmp/available.pkgs" > "$tmp/add.pkgs" || true
        if [ -s "$tmp/add.pkgs" ]; then
            echo "Installing the $(wc -l < "$tmp/add.pkgs") packages added to TeX Live $current ..."
            xargs tlmgr install < "$tmp/add.pkgs" \
                || echo "WARN: some packages of TeX Live $current could not be installed; see above." >&2
        fi
    fi
    echo "$scheme" > "$dir/.scheme"
    touch "$dir/.complete"
    ln -sfn "$year" "$root/current"
    finish
    for old in "$root"/[0-9][0-9][0-9][0-9]; do
        [ -d "$old" ] && [ "$old" != "$dir" ] || continue
        echo "Removing the old release $old"
        rm -rf "$old"
    done
    echo "TeX Live $year ready: $(du -sh "$dir" | cut -f1). Restart the sandboxes once to put its commands on PATH."
    ;;
update)
    need_current
    ensure_fontconfig
    log=$(mktemp)
    set +e
    tlmgr update --self --all 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    set -e
    if [ "$rc" != 0 ] && grep -qi "older than remote repository" "$log"; then
        echo
        echo "A new TeX Live release is out; tlmgr does not update across releases."
        echo "Run: texlive.sh install   (installs it next to TeX Live $current, then switches)"
    fi
    rm -f "$log"
    finish
    exit "$rc"
    ;;
tlmgr)
    need_current
    ensure_fontconfig
    rc=0
    tlmgr "$@" || rc=$?
    finish
    exit "$rc"
    ;;
info)
    need_current
    echo "TeX Live $current in $root/$current ($(cat "$root/current/.scheme" 2>/dev/null || echo "scheme unknown"))"
    tlmgr --version | tail -n 1
    echo "Size:       $(du -sh "$root/$current" | cut -f1)"
    echo "Repository: $(tlmgr option repository | sed "s/^.*: //")"
    ;;
shell)
    export PATH="$root/current/bin/$arch:$PATH"
    cd "$root"
    bash -i
    ;;
esac
'

# Host folder instead of a volume: Podman labels it for the container (SELinux)
mount=$VOLUME:/opt/texlive
case "$VOLUME" in
    /*) [ "$ENGINE" = podman ] && mount+=":z"
        [ -d "$VOLUME" ] || die "$VOLUME does not exist; create it (owned by the sandbox user) first" ;;
esac
tty=()
if [ "$CMD" = shell ]; then tty=(-it); elif [ -t 1 ]; then tty=(-t); fi
echo "== TeX Live ($CMD) in $VOLUME, as $([ "$ENGINE" = docker ] && id -un || echo "$SANDBOX_USER") with $ENGINE, image $IMAGE"
# The sandbox images point every download at the gateway proxy: not here
exec_args=(run --rm "${tty[@]}" --name agent-sandbox-texlive-admin
    --entrypoint /bin/bash --user 0:0 --workdir /
    -e HTTP_PROXY= -e HTTPS_PROXY= -e http_proxy= -e https_proxy= -e NO_PROXY= -e no_proxy=
    -e "TL_SCHEME=$SCHEME" -e "TL_SCHEME_SET=$SCHEME_SET" -e "TL_PACKAGES=$PACKAGES" -e "TL_MIRROR=${MIRROR%/}" -e "TL_FORCE=$FORCE"
    -v "$mount"
    "$IMAGE" -c "$IN_CONTAINER" texlive "$CMD")
engine "${exec_args[@]}" "${ARGS[@]}"
