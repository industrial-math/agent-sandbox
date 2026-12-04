# matrix add-on, sourced by the entrypoint as root before it drops to `agent`.
# Installs Claude Code hooks for MATRIX_EVENTS in the managed settings
# (/etc/claude-code/managed-settings.json: root-owned, loaded in every session, the
# agent can't remove them). Other add-ons' hooks (notify) are kept. Never fails the
# container start.
matrix_setup() {
    local f=/run/agent-sandbox/addons/matrix.env content line key val
    local events="notification stop listen" timeout=3600
    local settings=/etc/claude-code/managed-settings.json tmp entries='[]' ev
    local cmd="/opt/agent-sandbox/addons/matrix/bin/matrix"
    if ! content=$(drop_to_agent cat "$f" 2>/dev/null); then
        echo "WARN: matrix: $f is not readable by agent; add-on inactive." >&2
        return 0
    fi
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?(MATRIX_EVENTS|MATRIX_LISTEN_TIMEOUT)=(.*)$ ]] || continue
        key=${BASH_REMATCH[2]} val=${BASH_REMATCH[3]}
        val=${val%%[[:space:]]#*}; val=${val#[\"\']}; val=${val%[\"\']}
        case "$key" in
            MATRIX_EVENTS)         events=$val ;;
            MATRIX_LISTEN_TIMEOUT) [[ "$val" =~ ^[0-9]+$ ]] && timeout=$val ;;
        esac
    done <<< "$content"
    add() {   # add EVENT COMMAND TIMEOUT [ASYNC_REWAKE]
        entries=$(jq -c --arg e "$1" --arg c "$2" --argjson t "$3" --argjson a "${4:-false}" \
            '. + [{event: $e, hook: ({type: "command", command: $c, timeout: $t}
                                      + if $a then {asyncRewake: true} else {} end)}]' <<< "$entries")
    }
    for ev in ${events//,/ }; do
        case "${ev,,}" in
            notification) add Notification "$cmd --hook" 20 ;;
            stop)         add Stop "$cmd --hook" 20 ;;
            listen)       add Stop "$cmd --hook-listen" $(( timeout + 60 )) true
                          add UserPromptSubmit "$cmd --hook" 10 ;;
            start)        add SessionStart "$cmd --hook" 20 ;;
            *) echo "WARN: matrix: unknown event '$ev' in MATRIX_EVENTS (notification, stop, listen, start)" >&2 ;;
        esac
    done
    install -d -m 0755 /etc/claude-code
    tmp=$(mktemp)
    [ -s "$settings" ] || echo '{}' > "$settings"
    # Drop this add-on's earlier hooks (a restarted container), then append
    jq --argjson add "$entries" --arg c "$cmd" '
        .hooks = ((.hooks // {}) | map_values(map(select(any(.hooks[]?; (.command // "") | startswith($c)) | not))))
        | reduce $add[] as $x (.; .hooks[$x.event] = ((.hooks[$x.event] // []) + [{hooks: [$x.hook]}]))
        | .hooks |= with_entries(select(.value | length > 0))' "$settings" > "$tmp"
    install -m 0644 "$tmp" "$settings"
    rm -f "$tmp"
    unset -f add
    echo "matrix: hooks for ${events:-no events}"
}
matrix_setup || echo "WARN: matrix: setup failed; add-on inactive." >&2
unset -f matrix_setup
