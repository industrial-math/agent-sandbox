# orchestrator add-on, sourced by the entrypoint as root before it drops to `agent`.
# Runs after the coding-agent add-ons' hooks (sorted by add-on name) and registers the
# `agents` MCP server (bin/agents, on PATH) with each of them that is mounted:
#   claude-code  ~/.claude/.claude.json, user scope (as agent)
#   antigravity  ~/.gemini/config/mcp_config.json (as agent)
#   codex        /etc/codex/config.toml, which the codex hook has just rewritten (as root)
# Existing entries and other servers stay; nothing is written twice.
# AGENTS_MCP_CLIENTS (sandbox.env) limits the CLIs: e.g. "claude codex", or "none".
# With claude-code it also installs Claude Code hooks in the managed settings
# (/etc/claude-code/managed-settings.json, like matrix and notify) that pass worker
# events to the orchestrator: `agents hook` on SessionStart, UserPromptSubmit and
# PostToolUse, and `agents hook --wait` on Stop in the background (asyncRewake), which
# wakes Claude when a worker ends. AGENTS_HOOKS=off (sandbox.env) leaves them out.
# It also makes `agents statusline` Claude Code's status line, which records Claude's
# 5-hour and weekly usage for `agents limits` and then prints the user's own status line
# (~/.claude/settings.json) unchanged. AGENTS_STATUSLINE=off leaves it out; a status
# line that someone else put into the managed settings is kept.
# Never fails the container start.
orchestrator_setup() {
    local d=/opt/agent-sandbox/addons/orchestrator bin=/opt/agent-sandbox/bin/agents src
    local want=" ${AGENTS_MCP_CLIENTS:-claude codex agy} " user=()
    if [ ! -L "$bin" ] || ! src=$(drop_to_agent cat "$d/bin/agents" 2>/dev/null); then
        echo "WARN: orchestrator: $d/bin/agents is not readable by agent; add-on inactive." >&2
        return 0
    fi
    case "$want" in *" none "*) echo "orchestrator: MCP registration off (AGENTS_MCP_CLIENTS=none)"; return 0 ;; esac
    [[ "$want" == *" claude "* && -e /opt/agent-sandbox/addons/claude-code ]] && user+=(claude)
    [[ "$want" == *" agy "* && -e /opt/agent-sandbox/addons/antigravity ]] && user+=(agy)
    if [ ${#user[@]} -gt 0 ]; then
        drop_to_agent "$bin" register --command "$bin" "${user[@]}" | sed 's/^/orchestrator: /' \
            || echo "WARN: orchestrator: could not register the MCP server for ${user[*]}." >&2
    fi
    if [[ "$want" == *" codex "* && -e /opt/agent-sandbox/addons/codex ]]; then
        if [ -f /etc/codex/config.toml ]; then
            # The script lives in the agent-owned mount: read as agent, run as root
            python3 -I - register --command "$bin" --codex-config /etc/codex/config.toml codex <<< "$src" \
                | sed 's/^/orchestrator: /' \
                || echo "WARN: orchestrator: could not register the MCP server for codex." >&2
        else
            echo "WARN: orchestrator: no /etc/codex/config.toml (codex hook failed?); codex has no agents MCP server." >&2
        fi
    fi
    return 0
}
orchestrator_hooks() {
    local bin=/opt/agent-sandbox/bin/agents settings=/etc/claude-code/managed-settings.json tmp
    local wait=${AGENTS_WAIT_TIMEOUT:-14400}
    [ -L "$bin" ] && [ -e /opt/agent-sandbox/addons/claude-code ] || return 0
    [[ " ${AGENTS_MCP_CLIENTS:-claude} " == *" claude "* ]] || return 0
    [[ "$wait" =~ ^[0-9]+$ ]] || wait=14400
    install -d -m 0755 /etc/claude-code
    tmp=$(mktemp)
    [ -s "$settings" ] || echo '{}' > "$settings"
    # Drop this add-on's earlier hooks (a restarted container), keep the others' (matrix,
    # notify), then append ours unless AGENTS_HOOKS turns them off
    if ! jq --arg c "$bin hook" --argjson t $(( wait + 60 )) --arg off "${AGENTS_HOOKS:-on}" '
        .hooks = ((.hooks // {}) | map_values(map(select(any(.hooks[]?; (.command // "") | startswith($c)) | not))))
        | if ($off | ascii_downcase | IN("off", "none", "0", "no", "false")) then . else
            reduce ("SessionStart", "UserPromptSubmit", "PostToolUse") as $e (.;
                .hooks[$e] = ((.hooks[$e] // []) + [{hooks: [{type: "command", command: $c, timeout: 15}]}]))
            | .hooks.Stop = ((.hooks.Stop // []) + [{hooks: [{type: "command", command: ($c + " --wait"),
                                                            timeout: $t, asyncRewake: true}]}])
          end
        | .hooks |= with_entries(select(.value | length > 0))' "$settings" > "$tmp"; then
        rm -f "$tmp"
        echo "WARN: orchestrator: could not add the Claude Code hooks to $settings." >&2
        return 0
    fi
    install -m 0644 "$tmp" "$settings"
    # The status line: ours, unless it is turned off or the managed settings have another
    if jq --arg c "$bin statusline" --arg off "${AGENTS_STATUSLINE:-on}" '
        if ($off | ascii_downcase | IN("off", "none", "0", "no", "false")) then
            if (.statusLine.command // "") == $c then del(.statusLine) else . end
        elif (.statusLine == null) or ((.statusLine.command // "") == $c) then
            .statusLine = {type: "command", command: $c, padding: 0}
        else . end' "$settings" > "$tmp"; then
        install -m 0644 "$tmp" "$settings"
    else
        echo "WARN: orchestrator: could not set the Claude Code status line in $settings." >&2
    fi
    rm -f "$tmp"
    case "${AGENTS_HOOKS:-on}" in
        [Oo][Ff][Ff]|[Nn][Oo][Nn][Ee]|0|[Nn][Oo]|[Ff][Aa][Ll][Ss][Ee]) echo "orchestrator: Claude Code hooks off (AGENTS_HOOKS)" ;;
        *) echo "orchestrator: Claude Code hooks for worker events" ;;
    esac
}
orchestrator_setup || echo "WARN: orchestrator: setup failed." >&2
orchestrator_hooks || echo "WARN: orchestrator: hooks failed." >&2
unset -f orchestrator_setup orchestrator_hooks
