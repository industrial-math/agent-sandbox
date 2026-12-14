#!/usr/bin/env bash
# Tests of the orchestrator add-on's `agents` command (addons/orchestrator/bin/agents):
# state files, dispatch with stand-in backends, the MCP server over stdio and the
# registration in the CLIs' configs. Needs bash, git, jq and python3; no containers.
#
#   tests/orchestrator.sh [PATH_TO_AGENTS]     (default: addons/orchestrator/bin/agents)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
A=${1:-$HERE/../addons/orchestrator/bin/agents}
A=$(cd "$(dirname "$A")" && pwd)/$(basename "$A")
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
P=$TMP/proj
mkdir -p "$P/sub" && git -C "$P" init -q
cd "$P/sub" || exit 1
unset AGENTS_PROJECT AGENTS_RUN_ID AGENTS_TASK CLAUDE_CONFIG_DIR CODEX_HOME

fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1${2:+: $2}"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "expected '$3', got '$2'"; fi; }
has()   { if grep -q -- "$3" <<< "$2"; then ok "$1"; else fail "$1" "no '$3' in: $(head -c 300 <<< "$2")"; fi; }
wait_run() {   # wait_run RUN_ID: until it is no longer running
    local i
    for i in $(seq 100); do
        [ "$(jq -r .status "$P/.agents/runs/$1.json")" != running ] && return 0
        sleep 0.1
    done
}

# --- init: from a subfolder, the git top level is the project ------------------
out=$("$A" init)
has "init creates AGENTS.md" "$out" "created AGENTS.md"
check "CLAUDE.md links to AGENTS.md" "$(readlink "$P/CLAUDE.md")" "AGENTS.md"
check "GEMINI.md links to AGENTS.md" "$(readlink "$P/GEMINI.md")" "AGENTS.md"
check "state files" "$(cd "$P/.agents/state" && ls | tr '\n' ' ')" "decisions.md handoff.md tasks.json tasks.md "
check "config.json is valid" "$(jq -r .aliases.worker "$P/.agents/config.json")" "codex"
has "init is idempotent" "$("$A" init)" "Project: $P"

# An existing CLAUDE.md becomes AGENTS.md
Q=$TMP/q && mkdir -p "$Q" && echo "# Mine" > "$Q/CLAUDE.md"
AGENTS_PROJECT=$Q "$A" init > /dev/null
check "own CLAUDE.md kept as AGENTS.md" "$(head -1 "$Q/AGENTS.md")" "# Mine"
check "and linked" "$(readlink "$Q/CLAUDE.md")" "AGENTS.md"

# --- tasks, decisions, handoff --------------------------------------------------
"$A" task add "Write parser" -d "Parse it" -n "read the spec" > /dev/null
"$A" task add "Test parser" --after T1 > /dev/null
check "task ids" "$(jq -r '[.tasks[].id] | join(" ")' "$P/.agents/state/tasks.json")" "T1 T2"
check "depends_on" "$(jq -r '.tasks[1].depends_on[0]' "$P/.agents/state/tasks.json")" "T1"
"$A" task add "Bad" --after T9 2> /dev/null && fail "unknown dependency refused" || ok "unknown dependency refused"
"$A" task set 1 -s in_progress -m "on it" > /dev/null
check "status set (bare id)" "$(jq -r '.tasks[0].status' "$P/.agents/state/tasks.json")" "in_progress"
check "note appended" "$(jq -r '.tasks[0].notes[0].text' "$P/.agents/state/tasks.json")" "on it"
has "tasks.md rendered" "$(cat "$P/.agents/state/tasks.md")" "## in_progress"
"$A" task set T1 -s bogus 2> /dev/null && fail "bad status refused" || ok "bad status refused"
check "decision ids" "$("$A" decide "Use Python"; "$A" decide "Stdlib only" "No deps")" "D1
D2"
has "decisions listed" "$("$A" decisions -n 1)" "D2 .* Stdlib only"
echo "Parser half done" | "$A" handoff write
has "handoff written" "$("$A" handoff)" "Parser half done"
b=$("$A" brief)
has "brief: handoff" "$b" "Parser half done"
has "brief: open tasks" "$b" "T2 \[todo\] Test parser"
has "brief: decisions" "$b" "Stdlib only"

# Parallel writers don't lose tasks (file lock)
for i in $(seq 10); do "$A" task add "parallel $i" > /dev/null & done; wait
check "10 parallel adds" "$(jq '[.tasks[] | select(.title | startswith("parallel"))] | length' "$P/.agents/state/tasks.json")" "10"
check "unique ids" "$(jq '[.tasks[].id] | unique | length' "$P/.agents/state/tasks.json")" "12"

# --- dispatch with stand-in backends --------------------------------------------
cat > "$P/.agents/config.json" <<'JSON'
{
  "aliases": {"worker": "fake:m1", "argy": "fakearg"},
  "backends": {
    "fake":    {"command": ["sh", "-c", "echo model=$1; echo task=$AGENTS_TASK; echo run=$AGENTS_RUN_ID; cat", "fake"], "model_args": ["{model}"]},
    "slow":    {"command": ["sh", "-c", "sleep 300 # agents-test-$1; echo never", "slow"], "model_args": ["{model}"]},
    "fakearg": {"command": ["printf", "%s\\n", "{prompt}"]},
    "broken":  {"command": ["sh", "-c", "echo oops; exit 3"]}
  }
}
JSON
out=$("$A" run worker -t T1 -p "Be quick")
has "foreground run done" "$out" "\[done\] fake:m1 task=T1"
rid=$(jq -r '.tasks[0].runs[0]' "$P/.agents/state/tasks.json")
o=$(cat "$P/.agents/runs/$rid.md")
has "model args" "$o" "model=m1"
has "AGENTS_TASK in the worker" "$o" "task=T1"
has "prompt on stdin" "$o" "Task T1: Write parser"
has "AGENTS_RUN_ID marks the worker" "$o" "run=$rid"
has "workers are told not to contact the user" "$o" "Don't contact the user"
has "orchestrator's instructions" "$o" "Be quick"
check "task to review" "$(jq -r '.tasks[0].status' "$P/.agents/state/tasks.json")" "review"
check "owner set" "$(jq -r '.tasks[0].owner' "$P/.agents/state/tasks.json")" "fake:m1"
out=$("$A" run argy -p "hello as argument")
has "prompt as argument" "$(cat "$P/.agents/runs/$(jq -r .id <<< "$(ls -t "$P"/.agents/runs/*.json | head -1 | xargs cat)").md")" "hello as argument"
"$A" run broken -t T2 > /dev/null && fail "failed run exits non-zero" || ok "failed run exits non-zero"
check "task to blocked" "$(jq -r '.tasks[1].status' "$P/.agents/state/tasks.json")" "blocked"
has "failure note" "$(jq -r '.tasks[1].notes[-1].text' "$P/.agents/state/tasks.json")" "exit 3"
"$A" run nosuch -p x 2> /dev/null && fail "unknown backend refused" || ok "unknown backend refused"
"$A" run worker 2> /dev/null && fail "run needs task or prompt" || ok "run needs task or prompt"
out=$("$A" run worker -t T3 --bg)
rid=$(awk '{print $1}' <<< "$out")
has "background run starts" "$out" "\[running\]"
wait_run "$rid"
check "background run ends" "$(jq -r .status "$P/.agents/runs/$rid.json")" "done"
# A worker that died without recording its end
jq '.status = "running" | .pid = 999999' "$P/.agents/runs/$rid.json" > "$TMP/r" && mv "$TMP/r" "$P/.agents/runs/$rid.json"
has "dead worker shows as lost" "$("$A" run-show "$rid")" "\[lost\]"

# Cancel: the CLI and what it started end, the task goes back to todo
out=$("$A" run slow:cancelme -t T4 --bg); rid=$(awk '{print $1}' <<< "$out")
for _ in $(seq 50); do pgrep -f "agents-test-cancelme" > /dev/null && break; sleep 0.1; done
has "cancel" "$("$A" cancel "$rid")" "\[cancelled\]"
sleep 0.3
pgrep -f "agents-test-cancelme" > /dev/null && fail "cancel ends the CLI's processes" || ok "cancel ends the CLI's processes"
check "cancelled task back to todo" "$(jq -r '.tasks[] | select(.id == "T4") | .status' "$P/.agents/state/tasks.json")" "todo"
"$A" cancel "$rid" 2> /dev/null && fail "cancel of a finished run refused" || ok "cancel of a finished run refused"
# Timeout: a worker that never exits (as claude -p did with the matrix listener)
jq '.worker_timeout_minutes = 0.02' "$P/.agents/config.json" > "$TMP/c" && mv "$TMP/c" "$P/.agents/config.json"
start=$SECONDS
"$A" run slow:hangs -t T5 > /dev/null 2>&1 && fail "a timed-out run exits non-zero" || ok "a timed-out run exits non-zero"
check "the timeout ends it" "$(( SECONDS - start < 10 ))" 1
rid=$(jq -r '.tasks[] | select(.id == "T5") | .runs[-1]' "$P/.agents/state/tasks.json")
check "run status timeout" "$(jq -r .status "$P/.agents/runs/$rid.json")" "timeout"
check "timed-out task blocked" "$(jq -r '.tasks[] | select(.id == "T5") | .status' "$P/.agents/state/tasks.json")" "blocked"
pgrep -f "agents-test-hangs" > /dev/null && fail "timeout ends the CLI's processes" || ok "timeout ends the CLI's processes"
jq 'del(.worker_timeout_minutes)' "$P/.agents/config.json" > "$TMP/c" && mv "$TMP/c" "$P/.agents/config.json"

# --- MCP server -----------------------------------------------------------------
mcp() {   # mcp JSON-LINES...: the server's answers, one per line
    printf '%s\n' "$@" | (cd "$P/sub" && "$A" mcp)
}
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test-client","version":"1"}}}'
INITED='{"jsonrpc":"2.0","method":"notifications/initialized"}'
call() {   # call ID TOOL ARGS-JSON
    jq -nc --argjson id "$1" --arg n "$2" --argjson a "$3" '{jsonrpc: "2.0", id: $id, method: "tools/call", params: {name: $n, arguments: $a}}'
}
out=$(mcp "$INIT" "$INITED" '{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
check "initialize: server name" "$(head -1 <<< "$out" | jq -r .result.serverInfo.name)" "agents"
check "initialize: protocol echoed" "$(head -1 <<< "$out" | jq -r .result.protocolVersion)" "2025-06-18"
check "no answer to notifications" "$(wc -l <<< "$out" | tr -d ' ')" "2"
tools=$(sed -n 2p <<< "$out" | jq -r '[.result.tools[].name] | join(" ")')
check "tools" "$tools" "list_projects use_project init_project get_briefing list_tasks get_task add_task update_task add_decision list_decisions read_handoff write_handoff dispatch get_run cancel_run list_runs"
out=$(mcp "$INIT" \
    "$(call 2 add_task '{"title":"From MCP","next_step":"go"}')" \
    "$(call 3 update_task '{"id":"T13","status":"done","note":"finished"}')" \
    "$(call 4 add_decision '{"title":"MCP first","body":"files back it"}')" \
    "$(call 5 write_handoff '{"text":"Handoff from MCP"}')" \
    "$(call 6 get_briefing '{}')" \
    "$(call 7 get_task '{"id":"T99"}')" \
    "$(call 8 dispatch '{"model":"worker","task_id":"T13"}')" \
    '{"jsonrpc":"2.0","id":9,"method":"nosuch"}' \
    'not json')
has "add_task over MCP" "$(sed -n 2p <<< "$out" | jq -r '.result.content[0].text')" "Created T13"
check "update_task over MCP" "$(jq -r '.tasks[-1].status' "$P/.agents/state/tasks.json")" "in_progress"
check "note signed with the client" "$(jq -r '.tasks[-1].notes[0].by' "$P/.agents/state/tasks.json")" "test-client"
has "add_decision over MCP" "$(sed -n 4p <<< "$out" | jq -r '.result.content[0].text')" "Recorded D3"
has "handoff signed" "$(cat "$P/.agents/state/handoff.md")" "by test-client"
has "briefing over MCP" "$(sed -n 6p <<< "$out" | jq -r '.result.content[0].text')" "Handoff from MCP"
check "tool error is isError" "$(sed -n 7p <<< "$out" | jq -r '.result.isError')" "true"
rid=$(sed -n 8p <<< "$out" | jq -r '.result.content[0].text' | awk 'NR==1 {print $2}')
has "dispatch over MCP" "$rid" "^T13-"
check "unknown method" "$(sed -n 9p <<< "$out" | jq -r '.error.code')" "-32601"
check "parse error" "$(sed -n 10p <<< "$out" | jq -r '.error.code')" "-32700"
wait_run "$rid"
out=$(mcp "$INIT" "$(call 2 get_run "$(jq -nc --arg r "$rid" '{run_id: $r}')")" "$(call 3 list_runs '{"task_id":"T13"}')")
has "get_run over MCP" "$(sed -n 2p <<< "$out" | jq -r '.result.content[0].text')" "\[done\]"
has "list_runs over MCP" "$(sed -n 3p <<< "$out" | jq -r '.result.content[0].text')" "$rid"

# MCP roots: a server started outside any project asks the client for its folders
R=$TMP/elsewhere && mkdir -p "$R"
INITR='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{"roots":{}},"clientInfo":{"name":"rooty","version":"1"}}}'
out=$(cd "$R" && { printf '%s\n' "$INITR" "$(call 2 list_tasks '{"status":"all"}')"; sleep 0.5
      printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":\"agents-1\",\"result\":{\"roots\":[{\"uri\":\"file://$P\"}]}}"; } | "$A" mcp)
check "asks for roots" "$(sed -n 2p <<< "$out" | jq -r .method)" "roots/list"
has "uses the client's root" "$(sed -n 3p <<< "$out" | jq -r '.result.content[0].text')" "T1 \[review\] Write parser"

# --- several projects -----------------------------------------------------------
# /ws has state; ws/plain is a plain subfolder; ws/sub-a has state of its own (no git);
# ws/repo-b is a git repository without state; ws/deep/x/sub-c has state
W=$TMP/ws && mkdir -p "$W/plain" "$W/sub-a/src" "$W/repo-b/lib" "$W/deep/x/sub-c"
git -C "$W/repo-b" init -q
(cd "$W" && "$A" init > /dev/null && "$A" task add "ws task" > /dev/null)
check "init in a subfolder starts a project there" "$(cd "$W/sub-a" && "$A" init | tail -1)" "Project: $W/sub-a"
(cd "$W/deep/x/sub-c" && "$A" init > /dev/null)
(cd "$W/sub-a/src" && "$A" task add "a task" > /dev/null)
check "a subfolder project's own state" "$(jq -r '.tasks[0].title' "$W/sub-a/.agents/state/tasks.json")" "a task"
check "nearest project from below" "$(cd "$W/sub-a/src" && "$A" tasks)" "T1 [todo] a task"
check "plain subfolder: the parent's project" "$(cd "$W/plain" && "$A" tasks)" "T1 [todo] ws task"
check "a git repository is a boundary" "$(cd "$W/repo-b/lib" && "$A" tasks)" "No open tasks."
test -e "$W/repo-b/.agents" && fail "reading creates no state" || ok "reading creates no state"
has "brief without state says so" "$(cd "$W/repo-b" && "$A" brief)" "no orchestration state yet"
test -e "$W/repo-b/.agents" && fail "brief creates no state" || ok "brief creates no state"
check "--project by folder name" "$(cd "$W" && "$A" --project sub-c tasks)" "No open tasks."
check "--project by relative path" "$(cd "$W" && "$A" --project sub-a tasks)" "T1 [todo] a task"
(cd "$W" && "$A" --project nosuch tasks 2> /dev/null) && fail "unknown --project refused" || ok "unknown --project refused"
check "projects lists them" "$(cd "$W" && "$A" projects | tr -s ' ' | tr '\n' '|')" "* $W| $W/sub-a| $W/deep/x/sub-c|"
has "brief lists the subprojects" "$(cd "$W" && "$A" brief)" "$W/deep/x/sub-c"
has "prompt names the project" "$(cd "$W/sub-a/src" && "$A" prompt)" "use_project.*\"$W/sub-a\""
# MCP: the server starts in /ws (as when the CLI starts there) and switches projects
wmcp() { printf '%s\n' "$@" | (cd "$W" && "$A" mcp); }
out=$(wmcp "$INIT" \
    "$(call 2 list_projects '{}')" \
    "$(call 3 list_tasks '{"project":"sub-a"}')" \
    "$(call 4 use_project '{"project":"deep/x/sub-c"}')" \
    "$(call 5 add_task '{"title":"c task"}')" \
    "$(call 6 get_briefing '{}')" \
    "$(call 7 use_project '{"project":"repo-b"}')" \
    "$(call 8 init_project '{}')" \
    "$(call 9 use_project '{"project":"/nonexistent"}')")
t() { sed -n "${1}p" <<< "$out" | jq -r '.result.content[0].text'; }
has "list_projects marks the current one" "$(t 2)" "^\* $W\$"
has "list_projects finds subprojects" "$(t 2)" "$W/deep/x/sub-c"
has "project argument by name" "$(t 3)" "a task"
has "use_project switches" "$(t 4)" "Using project $W/deep/x/sub-c"
check "tasks go to the chosen project" "$(jq -r '.tasks[0].title' "$W/deep/x/sub-c/.agents/state/tasks.json")" "c task"
check "not to the server's folder" "$(jq '.tasks | length' "$W/.agents/state/tasks.json")" "1"
has "briefing of the chosen project" "$(t 6)" "briefing: $W/deep/x/sub-c"
has "use_project warns about missing state" "$(t 7)" "no orchestration state yet"
has "init_project starts it" "$(t 8)" "created AGENTS.md"
test -d "$W/repo-b/.agents/state" && ok "init_project in the chosen project" || fail "init_project in the chosen project"
check "unknown project is an error" "$(sed -n 9p <<< "$out" | jq -r '.result.isError')" "true"
# Ambiguous names
mkdir -p "$W/two/sub-c" && (cd "$W/two/sub-c" && "$A" init > /dev/null)
out=$(wmcp "$INIT" "$(call 2 use_project '{"project":"sub-c"}')")
has "an ambiguous name is refused" "$(t 2)" "several projects"
# Dispatch from a switched session runs the worker in that project
cp "$P/.agents/config.json" "$W/sub-a/.agents/config.json"
out=$(wmcp "$INIT" "$(call 2 use_project '{"project":"sub-a"}')" "$(call 3 dispatch '{"model":"worker","task_id":"T1"}')")
rid=$(t 3 | awk 'NR==1 {print $2}')
has "dispatch says where" "$(t 3)" "in $W/sub-a"
for _ in $(seq 100); do [ "$(jq -r .status "$W/sub-a/.agents/runs/$rid.json" 2>/dev/null)" = "done" ] && break; sleep 0.1; done
check "worker ran in the chosen project" "$(jq -r .status "$W/sub-a/.agents/runs/$rid.json")" "done"
check "its task moved there" "$(jq -r '.tasks[0].status' "$W/sub-a/.agents/state/tasks.json")" "review"

# --- registration in the CLIs' configs ------------------------------------------
H=$TMP/home && mkdir -p "$H/.claude"
echo '{"numStartups": 3, "mcpServers": {"other": {"command": "x"}}}' > "$H/.claude/.claude.json"
printf 'sandbox_mode = "danger-full-access"\n' > "$TMP/codex.toml"
reg() { HOME=$H CLAUDE_CONFIG_DIR=$H/.claude "$A" register --command /opt/agent-sandbox/bin/agents --codex-config "$TMP/codex.toml" "$@"; }
out=$(reg claude codex agy)
has "claude registered" "$out" "claude: registered"
check "claude: server entry" "$(jq -c .mcpServers.agents "$H/.claude/.claude.json")" '{"type":"stdio","env":{},"command":"/opt/agent-sandbox/bin/agents","args":["mcp"]}'
check "claude: other keys kept" "$(jq -r '.numStartups, .mcpServers.other.command' "$H/.claude/.claude.json" | tr '\n' ' ')" "3 x "
check "claude: mode 600" "$(stat -c %a "$H/.claude/.claude.json")" "600"
check "agy: server entry" "$(jq -c .mcpServers.agents "$H/.gemini/config/mcp_config.json")" '{"command":"/opt/agent-sandbox/bin/agents","args":["mcp"]}'
has "codex: table" "$(cat "$TMP/codex.toml")" '^\[mcp_servers.agents\]'
has "codex: earlier keys kept" "$(cat "$TMP/codex.toml")" '^sandbox_mode'
python3 -c 'import sys, tomllib; tomllib.load(open(sys.argv[1], "rb"))' "$TMP/codex.toml" && ok "codex: valid TOML" || fail "codex: valid TOML"
out=$(reg claude codex agy)
check "registration is idempotent" "$(grep -c 'already in' <<< "$out")" "3"
check "codex: one table" "$(grep -c '^\[mcp_servers.agents\]' "$TMP/codex.toml")" "1"
echo '{broken' > "$H/.gemini/config/mcp_config.json"
has "a broken config is left alone" "$(reg agy)" "agy: could not register"
check "and not overwritten" "$(cat "$H/.gemini/config/mcp_config.json")" "{broken"

echo
if [ "$fails" = 0 ]; then echo "All orchestrator tests passed."; else echo "$fails failed."; exit 1; fi
