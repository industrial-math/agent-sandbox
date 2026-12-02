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
    texlive_fonts
    echo "texlive: TeX Live $(readlink /opt/texlive/current), $n commands on PATH"
}
# XeTeX looks fonts up by name through fontconfig. texlive.sh writes a snippet with
# the TeX Live font folders and a prebuilt cache into the volume; register it.
texlive_fonts() {
    local conf=/opt/texlive/fontconfig/texlive.conf missing
    [ -x /opt/texlive/current/bin/"$arch"/xetex ] || return 0
    missing=$(ldd /opt/texlive/current/bin/"$arch"/xetex 2>/dev/null | awk '/not found/ {print $1}' | tr '\n' ' ')
    if [ -n "$missing" ]; then
        echo "WARN: texlive: xelatex needs libraries this image lacks ($missing); use a -utils flavor for XeTeX." >&2
    fi
    if [ ! -r "$conf" ]; then
        echo "WARN: texlive: no $conf; run addons/texlive/texlive.sh update on the host so XeTeX finds TeX Live fonts by name." >&2
        return 0
    fi
    if [ -d /etc/fonts/conf.d ]; then
        if ln -sfn "$conf" /etc/fonts/conf.d/09-texlive.conf; then
            echo "texlive: TeX Live fonts registered with fontconfig (/etc/fonts/conf.d/09-texlive.conf)"
        else
            echo "WARN: texlive: could not write /etc/fonts/conf.d; XeTeX finds TeX Live fonts only by file name." >&2
        fi
    elif [ ! -e /etc/fonts/fonts.conf ]; then
        # No fontconfig in the image: a minimal configuration for XeTeX
        install -d -m 0755 /etc/fonts
        cat > /etc/fonts/fonts.conf <<'FONTS'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <dir>/usr/share/fonts</dir>
  <include ignore_missing="yes">/opt/texlive/fontconfig/texlive.conf</include>
  <cachedir prefix="xdg">fontconfig</cachedir>
</fontconfig>
FONTS
        echo "texlive: TeX Live fonts registered with fontconfig (/etc/fonts/fonts.conf)"
    fi
}
texlive_setup || echo "WARN: texlive: setup failed; add-on inactive." >&2
unset -f texlive_setup texlive_fonts
