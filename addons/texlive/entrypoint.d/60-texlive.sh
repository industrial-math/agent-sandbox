# texlive add-on, sourced by the entrypoint as root before it drops to `agent`.
# TeX Live is installed on the host into the volume agent-sandbox-texlive
# (addons/texlive/texlive.sh install) and mounted read-only at /opt/texlive. Links
# its commands into /opt/agent-sandbox/bin, which is on PATH also for shells and
# agent sessions started later with `podman exec`. The links go through
# /opt/texlive/current, so a new release installed on the host is picked up without
# relinking. Never fails the container start: without it, only TeX is missing.
texlive_setup() {
    local arch bin f name n=0
    case "$(uname -m)" in
        x86_64)        arch=x86_64-linux ;;
        aarch64|arm64) arch=aarch64-linux ;;
        *) echo "WARN: texlive: TeX Live has no binaries for $(uname -m); add-on inactive." >&2; return 0 ;;
    esac
    bin=/opt/texlive/current/bin/$arch
    if [ ! -x "$bin/kpsewhich" ]; then
        echo "WARN: texlive: no TeX Live in /opt/texlive (is the agent-sandbox-texlive volume empty?)." \
             "Install it on the host with addons/texlive/texlive.sh install, then restart the sandbox." >&2
        return 0
    fi
    for f in "$bin"/*; do
        name=${f##*/}
        # Add-on commands and the image's own programs win over TeX Live's
        if [ -e "/opt/agent-sandbox/bin/$name" ] || [ -L "/opt/agent-sandbox/bin/$name" ] \
            || [ -e "/usr/bin/$name" ] || [ -e "/usr/local/bin/$name" ]; then
            continue
        fi
        ln -s "$f" "/opt/agent-sandbox/bin/$name" && n=$((n + 1))
    done
    echo "texlive: TeX Live $(readlink /opt/texlive/current), $n commands on PATH"
}
texlive_setup || echo "WARN: texlive: setup failed; add-on inactive." >&2
unset -f texlive_setup
