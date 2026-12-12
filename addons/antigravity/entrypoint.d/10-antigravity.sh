# antigravity add-on, sourced by the entrypoint as root before it drops to `agent`.
# Installs or updates the Antigravity CLI in the root-owned /opt/antigravity (a named
# volume shared by all sandboxes), puts `agy` on PATH and hands the agent the
# sandbox's environment notes (the same text Claude Code gets as CLAUDE.md) as a
# global rules file, ~/.gemini/AGENTS.md -> /etc/agent-sandbox/AGENTS.md, unless you
# keep an AGENTS.md of your own there. Never fails the container start.
antigravity_setup() {
    local d=/opt/agent-sandbox/addons/antigravity f=/run/agent-sandbox/addons/antigravity.env
    local content line key val version="" sha="" src rules=/home/agent/.gemini/AGENTS.md
    if content=$(drop_to_agent cat "$f" 2>/dev/null); then
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?(ANTIGRAVITY_VERSION|ANTIGRAVITY_SHA512)=(.*)$ ]] || continue
            key=${BASH_REMATCH[2]} val=${BASH_REMATCH[3]}
            val=${val%%[[:space:]]#*}; val=${val%"${val##*[![:space:]]}"}
            val=${val#[\"\']}; val=${val%[\"\']}
            case "$key" in
                ANTIGRAVITY_VERSION) version=$val ;;
                ANTIGRAVITY_SHA512)  sha=$val ;;
            esac
        done <<< "$content"
    else
        echo "WARN: antigravity: $f is not readable by agent; using defaults (and the gateway" \
             "may not allow Google's hosts)." >&2
    fi
    version=${version:-latest}

    if ! src=$(drop_to_agent cat "$d/libexec/install-antigravity" 2>/dev/null); then
        echo "WARN: antigravity: $d/libexec/install-antigravity is not readable by agent; add-on inactive." >&2
        return 0
    fi
    if ! ANTIGRAVITY_VERSION=$version ANTIGRAVITY_SHA512=$sha bash -c "$src" install-antigravity; then
        if [ -x /opt/antigravity/bin/agy ]; then
            echo "WARN: Antigravity CLI update failed, keeping $(readlink /opt/antigravity/bin/agy)" >&2
        else
            echo "WARN: the Antigravity CLI could not be installed; \`agy\` is unavailable. Check the" \
                 "gateway log (antigravity.env mounted into the gateway?)." >&2
        fi
    fi
    [ -x /opt/antigravity/bin/agy ] && ln -sfn /opt/antigravity/bin/agy /opt/agent-sandbox/bin/agy

    # The notes as a global rule. ~/.gemini belongs to agent, so the link is made as
    # agent; a regular file there is yours and stays.
    if [ -r /etc/agent-sandbox/AGENTS.md ]; then
        if drop_to_agent test -e "$rules" && ! drop_to_agent test -L "$rules"; then
            echo "NOTE: antigravity: ~/.gemini/AGENTS.md is your own file; the sandbox's environment" \
                 "notes are not linked there (they are in /etc/agent-sandbox/AGENTS.md)." >&2
        else
            drop_to_agent ln -sfn /etc/agent-sandbox/AGENTS.md "$rules" \
                || echo "WARN: antigravity: could not link $rules (is ~/.gemini writable by agent?)." >&2
        fi
    fi
}
antigravity_setup || echo "WARN: antigravity: setup failed." >&2
unset -f antigravity_setup
