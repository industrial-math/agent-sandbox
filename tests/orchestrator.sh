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
check "task ids" "$(jq -r '[.tasks[].id] | join(" ")' "$P/.agents/state/tasks.json")" "proj-T1 proj-T2"
check "depends_on" "$(jq -r '.tasks[1].depends_on[0]' "$P/.agents/state/tasks.json")" "proj-T1"
"$A" task add "Bad" --after T9 2> /dev/null && fail "unknown dependency refused" || ok "unknown dependency refused"
"$A" task set 1 -s in_progress -m "on it" > /dev/null
check "status set (bare id)" "$(jq -r '.tasks[0].status' "$P/.agents/state/tasks.json")" "in_progress"
check "note appended" "$(jq -r '.tasks[0].notes[0].text' "$P/.agents/state/tasks.json")" "on it"
has "tasks.md rendered" "$(cat "$P/.agents/state/tasks.md")" "## in_progress"
"$A" task set T1 -s bogus 2> /dev/null && fail "bad status refused" || ok "bad status refused"
check "decision ids" "$("$A" decide "Use Python"; "$A" decide "Stdlib only" "No deps")" "proj-D1
proj-D2"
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
has "foreground run done" "$out" "\[done\] fake:m1 task=proj-T1"
rid=$(jq -r '.tasks[0].runs[0]' "$P/.agents/state/tasks.json")
o=$(cat "$P/.agents/runs/$rid.md")
has "model args" "$o" "model=m1"
has "AGENTS_TASK in the worker" "$o" "task=proj-T1"
has "prompt on stdin" "$o" "Task proj-T1: Write parser"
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
check "cancelled task back to todo" "$(jq -r '.tasks[] | select(.id == "proj-T4") | .status' "$P/.agents/state/tasks.json")" "todo"
"$A" cancel "$rid" 2> /dev/null && fail "cancel of a finished run refused" || ok "cancel of a finished run refused"
# Timeout: a worker that never exits (as claude -p did with the matrix listener)
jq '.worker_timeout_minutes = 0.02' "$P/.agents/config.json" > "$TMP/c" && mv "$TMP/c" "$P/.agents/config.json"
start=$SECONDS
"$A" run slow:hangs -t T5 > /dev/null 2>&1 && fail "a timed-out run exits non-zero" || ok "a timed-out run exits non-zero"
check "the timeout ends it" "$(( SECONDS - start < 10 ))" 1
rid=$(jq -r '.tasks[] | select(.id == "proj-T5") | .runs[-1]' "$P/.agents/state/tasks.json")
check "run status timeout" "$(jq -r .status "$P/.agents/runs/$rid.json")" "timeout"
check "timed-out task blocked" "$(jq -r '.tasks[] | select(.id == "proj-T5") | .status' "$P/.agents/state/tasks.json")" "blocked"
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
check "tools" "$tools" "list_projects use_project init_project set_project_id get_briefing list_tasks get_task add_task update_task add_decision list_decisions read_handoff write_handoff dispatch get_run cancel_run list_runs get_limits wait_runs"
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
has "add_task over MCP" "$(sed -n 2p <<< "$out" | jq -r '.result.content[0].text')" "Created proj-T13"
check "update_task over MCP" "$(jq -r '.tasks[-1].status' "$P/.agents/state/tasks.json")" "in_progress"
check "note signed with the client" "$(jq -r '.tasks[-1].notes[0].by' "$P/.agents/state/tasks.json")" "test-client"
has "add_decision over MCP" "$(sed -n 4p <<< "$out" | jq -r '.result.content[0].text')" "Recorded proj-D3"
has "handoff signed" "$(cat "$P/.agents/state/handoff.md")" "by test-client"
has "briefing over MCP" "$(sed -n 6p <<< "$out" | jq -r '.result.content[0].text')" "Handoff from MCP"
check "tool error is isError" "$(sed -n 7p <<< "$out" | jq -r '.result.isError')" "true"
rid=$(sed -n 8p <<< "$out" | jq -r '.result.content[0].text' | awk 'NR==1 {print $2}')
has "dispatch over MCP" "$rid" "^proj-T13-"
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
check "nearest project from below" "$(cd "$W/sub-a/src" && "$A" tasks)" "sub-a-T1 [todo] a task"
check "plain subfolder: the parent's project" "$(cd "$W/plain" && "$A" tasks)" "ws-T1 [todo] ws task"
check "a git repository is a boundary" "$(cd "$W/repo-b/lib" && "$A" tasks)" "No open tasks."
test -e "$W/repo-b/.agents" && fail "reading creates no state" || ok "reading creates no state"
has "brief without state says so" "$(cd "$W/repo-b" && "$A" brief)" "no orchestration state yet"
test -e "$W/repo-b/.agents" && fail "brief creates no state" || ok "brief creates no state"
check "--project by folder name" "$(cd "$W" && "$A" --project sub-c tasks)" "No open tasks."
check "--project by relative path" "$(cd "$W" && "$A" --project sub-a tasks)" "sub-a-T1 [todo] a task"
(cd "$W" && "$A" --project nosuch tasks 2> /dev/null) && fail "unknown --project refused" || ok "unknown --project refused"
check "projects lists them" "$(cd "$W" && "$A" projects | tr -s ' ' | tr '\n' '|')" "* ws $W| sub-a $W/sub-a| sub-c $W/deep/x/sub-c|"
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
has "list_projects marks the current one" "$(t 2)" "^\* ws  $W\$"
has "list_projects finds subprojects" "$(t 2)" "$W/deep/x/sub-c"
has "project argument by name" "$(t 3)" "a task"
has "use_project switches" "$(t 4)" "Using project sub-c ($W/deep/x/sub-c)"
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

# --- ids per project ------------------------------------------------------------
# Every project has an id that prefixes its task, decision and run ids, so several
# orchestrators never use the same T1
check "ids of two projects differ" "$(jq -r '.tasks[0].id' "$W/.agents/state/tasks.json") $(jq -r '.tasks[0].id' "$W/sub-a/.agents/state/tasks.json")" "ws-T1 sub-a-T1"
check "the id is stored" "$(jq -r .prefix "$W/sub-a/.agents/state/tasks.json")" "sub-a"
check "T1, 1 and ws-T1 are one task" "$(cd "$W" && for r in T1 1 ws-T1 t1 ws-1; do "$A" task show "$r" | head -1; done | sort -u | wc -l | tr -d ' ')" "1"
(cd "$W" && "$A" task show other-T1 2> "$TMP/err") && fail "an id of an unknown project is refused" || has "an id of an unknown project is refused" "$(cat "$TMP/err")" "belongs to project 'other'"
(cd "$W" && "$A" task show T9 2> /dev/null) && fail "an unknown task is refused" || ok "an unknown task is refused"
# the same folder name twice: the second project gets a distinct id
mkdir -p "$TMP/w2/a/api" "$TMP/w2/b/api" "$TMP/w2/c/api"
for d in a b c; do (cd "$TMP/w2/$d/api" && "$A" init > /dev/null); done
check "same folder names get distinct ids" "$(for d in a b c; do jq -r .prefix "$TMP/w2/$d/api/.agents/state/tasks.json"; done | tr '\n' ' ')" "api b-api c-api "
check "an explicit id" "$(cd "$W/plain" && mkdir -p z && cd z && "$A" init --id my-svc | grep -c 'project id my-svc')" "1"
(cd "$W/plain/z" && "$A" init --id "Bad Id" 2> /dev/null) && fail "a bad id is refused" || ok "a bad id is refused"
(cd "$W/plain/z" && "$A" task add "svc task" > /dev/null)
check "task id of an explicit id" "$(jq -r '.tasks[0].id' "$W/plain/z/.agents/state/tasks.json")" "my-svc-T1"
# state from before project ids: T1 becomes <id>-T1, and is written with the next change
L=$TMP/legacy && mkdir -p "$L/.agents/state" "$L/.agents/runs" && git -C "$L" init -q
cat > "$L/.agents/state/tasks.json" <<'JSON'
{"version": 1, "next_id": 3, "tasks": [
 {"id": "T1", "title": "old one", "status": "done", "depends_on": [], "notes": [], "runs": ["T1-20260101-000000-codex"]},
 {"id": "T2", "title": "old two", "status": "todo", "depends_on": ["T1"], "notes": [], "runs": []}]}
JSON
printf '# Decisions\n\nAppend-only. Newest last.\n\n## D1 · 2026-01-01 · Old decision\n\nbody\n' > "$L/.agents/state/decisions.md"
echo '{"id": "T1-20260101-000000-codex", "task": "T1", "backend": "codex", "model": "", "status": "done", "started": "x"}' > "$L/.agents/runs/T1-20260101-000000-codex.json"
out=$(cd "$L" && "$A" tasks -s all)
has "legacy ids are shown with the id" "$out" "legacy-T1 \[done\] old one"
has "and their dependencies" "$out" "after=legacy-T1"
has "legacy decisions too" "$(cd "$L" && "$A" decisions)" "## legacy-D1 · 2026-01-01 · Old decision"
has "legacy runs name the new task id" "$(cd "$L" && "$A" runs)" "task=legacy-T1"
check "a legacy task is found by its old id" "$(cd "$L" && "$A" task show T2 | head -1)" "legacy-T2 [todo] old two  (after=legacy-T1)"
check "reading doesn't rewrite the file" "$(jq -r '.tasks[0].id' "$L/.agents/state/tasks.json")" "T1"
(cd "$L" && "$A" task add "new" > /dev/null)
check "the next change writes the new ids" "$(jq -r '[.tasks[].id] | join(" ")' "$L/.agents/state/tasks.json")" "legacy-T1 legacy-T2 legacy-T3"
check "and the id" "$(jq -r .prefix "$L/.agents/state/tasks.json")" "legacy"
(cd "$L" && "$A" decide "New decision" > /dev/null)
check "decisions are numbered on" "$(grep -c '^## legacy-D' "$L/.agents/state/decisions.md")" "2"
# set-id renames tasks, dependencies, decisions and the run files' task; run ids stay
(cd "$L" && "$A" set-id acme > /dev/null)
check "set-id renames tasks" "$(jq -r '[.tasks[].id] | join(" ")' "$L/.agents/state/tasks.json")" "acme-T1 acme-T2 acme-T3"
check "and dependencies" "$(jq -r '.tasks[1].depends_on[0]' "$L/.agents/state/tasks.json")" "acme-T1"
check "and decisions" "$(grep -c '^## acme-D' "$L/.agents/state/decisions.md")" "2"
check "and the task of a run" "$(jq -r .task "$L/.agents/runs/T1-20260101-000000-codex.json")" "acme-T1"
test -f "$L/.agents/runs/T1-20260101-000000-codex.json" && ok "run files keep their names" || fail "run files keep their names"
(cd "$L" && "$A" set-id api 2> "$TMP/err") && fail "set-id to an id in use is refused" || has "set-id to an id in use is refused" "$(cat "$TMP/err")" "is used by"
(cd "$L" && "$A" set-id "-x" 2> /dev/null) && fail "set-id with a bad id is refused" || ok "set-id with a bad id is refused"
# runs of a project carry its id
cp "$P/.agents/config.json" "$W/.agents/config.json"
out=$(cd "$W" && "$A" run worker -p "adhoc job")
has "an ad-hoc run carries the project id" "$out" "^ws-adhoc-"
# tasks of other projects, by their id, from anywhere
has "task show routes to the project of the id" "$(cd "$W/plain" && "$A" task show sub-a-T1 | head -1)" "^sub-a-T1 \[review\] a task"
(cd "$W/plain" && "$A" task set sub-a-T1 -s blocked -m "routed" > /dev/null)
check "task set routes too" "$(jq -r '.tasks[0].status' "$W/sub-a/.agents/state/tasks.json")" "blocked"
check "and not to the current project" "$(jq -r '.tasks[0].status' "$W/.agents/state/tasks.json")" "todo"
(cd "$W/plain" && AGENTS_PROJECT=$W "$A" task show sub-a-T1 2> "$TMP/err") && fail "a pinned project does not route" || has "a pinned project does not route" "$(cat "$TMP/err")" "belongs to project 'sub-a'"
(cd "$W/sub-a" && "$A" task set ws-T1 -s in_progress > /dev/null)
check "routing works upwards" "$(jq -r '.tasks[0].status' "$W/.agents/state/tasks.json")" "in_progress"
(cd "$W/sub-a" && "$A" task set ws-T1 -s todo > /dev/null)
(cd "$W/sub-a" && "$A" task set sub-a-T1 -s todo > /dev/null)
# MCP: ids route to their project; set_project_id; use_project by id
out=$(wmcp "$INIT" \
    "$(call 2 get_task '{"id":"sub-a-T1"}')" \
    "$(call 3 update_task '{"id":"sub-a-T1","note":"from ws"}')" \
    "$(call 4 get_task '{"id":"nosuch-T1"}')" \
    "$(call 5 use_project '{"project":"sub-a"}')" \
    "$(call 6 get_task '{"id":"T1"}')" \
    "$(call 7 get_task '{"id":"ws-T1"}')" \
    "$(call 8 get_briefing '{}')" \
    "$(call 9 set_project_id '{"id":"suba"}')" \
    "$(call 10 get_task '{"id":"1"}')")
has "MCP get_task routes by the id" "$(t 2)" "sub-a-T1 \[todo\] a task"
check "MCP update_task routes by the id" "$(jq -r '.tasks[0].notes[-1].text' "$W/sub-a/.agents/state/tasks.json")" "from ws"
check "an unknown project id is an error" "$(sed -n 4p <<< "$out" | jq -r '.result.isError')" "true"
has "use_project by id" "$(t 5)" "Using project sub-a"
has "T1 is the chosen project's" "$(t 6)" "sub-a-T1"
has "an id of another project still routes" "$(t 7)" "ws-T1"
has "the briefing says the project id" "$(t 8)" "Project id: sub-a"
has "set_project_id over MCP" "$(t 9)" "id sub-a -> suba"
has "the old number works after set-id" "$(t 10)" "suba-T1"
(cd "$W/sub-a" && "$A" set-id sub-a > /dev/null)
# Two projects with the same id: ambiguous
mkdir -p "$W/dup" && (cd "$W/dup" && "$A" init --id sub-a 2> "$TMP/err") && fail "init --id of another project is refused" || has "init --id of another project is refused" "$(cat "$TMP/err")" "is used by"
cp -r "$W/sub-a/.agents" "$W/dup/.agents"
out=$(wmcp "$INIT" "$(call 2 get_task '{"id":"sub-a-T1"}')")
check "ids of two projects with one id are refused" "$(sed -n 2p <<< "$out" | jq -r '.result.isError')" "true"
has "and the error says so" "$(t 2)" "several projects have the id"

# --- worker events: the orchestrator is told, it doesn't have to ask --------------
E=$TMP/ev && mkdir -p "$E" && git -C "$E" init -q
(cd "$E" && "$A" init --id ev > /dev/null)
cat > "$E/.agents/config.json" <<'JSON'
{
  "aliases": {"worker": "fake"},
  "backends": {
    "fake":   {"command": ["sh", "-c", "echo did it; echo https://github.com/o/r/pull/7; cat > /dev/null"]},
    "slow":   {"command": ["sh", "-c", "sleep 300 # agents-test-$1", "slow"], "model_args": ["{model}"]},
    "nap":    {"command": ["sh", "-c", "sleep 2; echo napped"]},
    "broken": {"command": ["sh", "-c", "echo oops; exit 3"]}
  }
}
JSON
ev() { (cd "$E" && "$A" "$@"); }
evmcp() { printf '%s\n' "$@" | (cd "$E" && "$A" mcp); }
wait_ev() { local i; for i in $(seq 100); do [ "$(jq -r .status "$E/.agents/runs/$1.json")" != running ] && return 0; sleep 0.1; done; }
for n in 1 2 3 4 5 6; do ev task add "task $n" > /dev/null; done
check "no events yet" "$(ev events)" "No worker events."
ev run worker -t T1 > /dev/null
ev run broken -t T2 > /dev/null
out=$(ev events --peek)
has "a finished run is an event" "$out" "run ev-T1-.* finished after 0 min, task ev-T1"
has "the event says what to do next" "$out" "Next: review it"
has "a failed run is an event" "$out" "FAILED (exit 3).*task ev-T2"
has "the event quotes the last line" "$out" 'last line: "oops"'
has "events list what needs attention" "$out" "needs attention: ev-T1 is in review"
has "and blocked tasks" "$out" "needs attention: ev-T2 is blocked"
has "--peek keeps them" "$(ev events)" "FAILED"
check "shown events are not shown again" "$(ev events)" "No worker events."
# A lost worker (wrapper killed): an event, and its task is blocked instead of in_progress forever
out=$(ev run slow:lostone -t T3 --bg); rid=$(awk '{print $1}' <<< "$out")
for _ in $(seq 50); do [ -e "$E/.agents/runs/$rid.alive" ] && break; sleep 0.1; done
test -e "$E/.agents/runs/$rid.alive" && ok "the wrapper writes a heartbeat" || fail "the wrapper writes a heartbeat"
kill -9 "$(jq -r .pid "$E/.agents/runs/$rid.json")"; sleep 0.3
pkill -f "agents-test-lostone"
has "a killed wrapper is lost" "$(ev events)" "run $rid .* LOST .*its process is gone"
check "the lost run's task is blocked" "$(jq -r '.tasks[2].status' "$E/.agents/state/tasks.json")" "blocked"
# A stale heartbeat (container restart: the pid may belong to someone else now)
out=$(ev run slow:stale -t T4 --bg); rid=$(awk '{print $1}' <<< "$out")
for _ in $(seq 50); do [ -e "$E/.agents/runs/$rid.alive" ] && break; sleep 0.1; done
touch -d '-10 minutes' "$E/.agents/runs/$rid.alive"
has "a stale heartbeat is lost" "$(ev runs)" "$rid \[lost\]"
has "with the reason" "$(ev events)" "no heartbeat for"
kill "$(jq -r .pid "$E/.agents/runs/$rid.json")" 2> /dev/null; sleep 0.5; pkill -f "agents-test-stale"
# A run that never started
jq -n '{id: "ev-adhoc-20200101-000000-fake", task: null, backend: "fake", model: "", spec: "fake",
        status: "running", started: "2020-01-01T00:00:00+00:00", pid: null, output: "x"}' > "$E/.agents/runs/ev-adhoc-20200101-000000-fake.json"
has "a run that never started is lost" "$(ev events)" "LOST .*it never started"
# Check-ins for long runs, once per interval
jq '.worker_checkin_minutes = 0.001' "$E/.agents/config.json" > "$TMP/c" && mv "$TMP/c" "$E/.agents/config.json"
out=$(ev run slow:checkin -t T5 --bg); rid=$(awk '{print $1}' <<< "$out")
sleep 0.5
has "a long run checks in" "$(ev events)" "run $rid .* is still running"
jq 'del(.worker_checkin_minutes)' "$E/.agents/config.json" > "$TMP/c" && mv "$TMP/c" "$E/.agents/config.json"
# Guards: no second worker on a task, no done while its worker runs
ev run worker -t T5 2> "$TMP/err" > /dev/null && fail "a second worker on a task is refused" || has "a second worker on a task is refused" "$(cat "$TMP/err")" "already has a running worker"
ev task set T5 -s "done" 2> "$TMP/err" > /dev/null && fail "done while a worker runs is refused" || has "done while a worker runs is refused" "$(cat "$TMP/err")" "still has a running worker"
ev cancel "$rid" > /dev/null
has "a cancel is an event too" "$(ev events)" "run $rid .* was cancelled"
# The PR check is a reminder, not a gate
has "done reminds of the PR description" "$(ev task set T1 -s "done")" "github.com/o/r/pull/7 has a description"
check "and the task is done" "$(jq -r '.tasks[0].status' "$E/.agents/state/tasks.json")" "done"
# An earlier run doesn't move a task that was dispatched again: the first run of T7
# "dies" while the second one is the task's latest
ev task add "redo" > /dev/null
ev run worker -t T7 > /dev/null; first=$(jq -r '.tasks[6].runs[0]' "$E/.agents/state/tasks.json")
ev task set T7 -s todo > /dev/null; ev run broken -t T7 > /dev/null
jq '.status = "running" | .pid = 999999' "$E/.agents/runs/$first.json" > "$TMP/r" && mv "$TMP/r" "$E/.agents/runs/$first.json"
ev task set T7 -s in_progress > /dev/null
ev runs > /dev/null
check "an earlier run leaves the task alone" "$(jq -r '.tasks[6].status' "$E/.agents/state/tasks.json")" "in_progress"
has "and only adds a note" "$(jq -r '.tasks[6].notes[-1].text' "$E/.agents/state/tasks.json")" "the task stays in_progress"
ev events > /dev/null
# The briefing: running workers and what needs attention first, the checklist last
out=$(ev run slow:brief -t T6 --bg); rid=$(awk '{print $1}' <<< "$out")
b=$(ev brief)
has "brief: running workers" "$b" "## Running workers (1)"
has "brief: with their age" "$b" "$rid (slow:brief, task ev-T6) running for 0 min"
has "brief: needs attention" "$b" "## Needs your attention"
has "brief: an in_progress task without a worker" "$b" "ev-T7 is in_progress, but no worker runs it"
has "brief: the checklist" "$b" "## Orchestrator checklist"
before=$(grep -n "## Running workers" <<< "$b" | cut -d: -f1); after=$(grep -n "^# Handoff" <<< "$b" | cut -d: -f1)
check "brief: workers before the handoff" "$(( before < after ))" 1
has "the takeover prompt has the checklist" "$(ev prompt)" "Orchestrator checklist"
has "the checklist: reports are a summary and the artifact's link" "$b" "only a short summary and the artifact's link"
has "and so is AGENTS.md" "$(cat "$E/AGENTS.md")" "only a short summary and the artifact's link"
ev cancel "$rid" > /dev/null
# MCP: events come with every tool result, once; wait_runs waits for the next one
ev events > /dev/null
ev task add "mcp task" > /dev/null
out=$(evmcp "$INIT" \
    "$(call 2 dispatch '{"model":"nap","task_id":"T8"}')" \
    "$(call 3 wait_runs '{"timeout_seconds":20}')" \
    "$(call 4 list_tasks '{}')")
t() { sed -n "${1}p" <<< "$out" | jq -r '.result.content[0].text'; }
has "dispatch says an event will come" "$(t 2)" "You get an event when it ends"
has "wait_runs returns when the run ends" "$(t 3)" "run ev-T8-.* finished"
has "wait_runs says what needs attention" "$(t 3)" "needs attention: ev-T8 is in review"
if grep -q "Worker events" <<< "$(t 4)"; then fail "an event is shown once"; else ok "an event is shown once"; fi
ev run broken -t T8 > /dev/null 2>&1
out=$(evmcp "$INIT" "$(call 2 list_tasks '{}')" "$(call 3 list_tasks '{}')")
has "a new event comes with the next tool result" "$(t 2)" "Worker events"
has "with the run" "$(t 2)" "FAILED (exit 3).*task ev-T8"
if grep -q "Worker events" <<< "$(t 3)"; then fail "and only once"; else ok "and only once"; fi
out=$(evmcp "$INIT" "$(call 2 wait_runs '{"timeout_seconds":5}')")
has "wait_runs without workers returns at once" "$(t 2)" "No worker is running"
out=$(AGENTS_RUN_ID=x evmcp "$INIT" "$(call 2 wait_runs '{}')")
check "workers can't wait_runs" "$(sed -n 2p <<< "$out" | jq -r .result.isError)" "true"
# Claude Code hooks
hk() { (cd "$E" && "$A" hook "$@"); }
hin() { jq -nc --arg e "$1" --arg c "$E" --arg t "${2:-Bash}" '{hook_event_name: $e, cwd: $c, session_id: "s1", tool_name: $t, source: "compact"}'; }
ev run broken -t T8 > /dev/null 2>&1
out=$(hin PostToolUse | hk)
check "PostToolUse hook adds the events" "$(jq -r .hookSpecificOutput.hookEventName <<< "$out")" "PostToolUse"
has "as additional context" "$(jq -r .hookSpecificOutput.additionalContext <<< "$out")" "FAILED (exit 3)"
check "nothing new, nothing added" "$(hin PostToolUse | hk)" ""
ev run broken -t T8 > /dev/null 2>&1
check "the agents tools are left to the MCP server" "$(hin PostToolUse mcp__agents__list_tasks | hk)" ""
check "a worker's hooks do nothing" "$(hin UserPromptSubmit | AGENTS_RUN_ID=x "$A" hook)" ""
has "UserPromptSubmit hook adds the events" "$(hin UserPromptSubmit | hk | jq -r .hookSpecificOutput.additionalContext)" "FAILED"
out=$(hin SessionStart | hk | jq -r .hookSpecificOutput.additionalContext)
has "SessionStart: what runs" "$out" "ev ($E): 0 worker(s) running"
has "SessionStart after a compaction: the checklist" "$out" "Orchestrator checklist"
check "hooks outside a project do nothing" "$(jq -nc --arg c "$TMP" '{hook_event_name: "UserPromptSubmit", cwd: $c}' | (cd "$TMP" && "$A" hook))" ""
# The Stop listener: nothing running, it ends at once; else it wakes Claude with the next event
start=$SECONDS; hin Stop | hk --wait; code=$?
check "Stop listener without workers ends at once" "$code $(( SECONDS - start < 3 ))" "0 1"
ev run nap -t T8 --bg > /dev/null
hin Stop | hk --wait 2> "$TMP/wake"; code=$?
check "Stop listener wakes Claude (exit 2)" "$code" "2"
has "with the event" "$(cat "$TMP/wake")" "run ev-T8-.* finished"
ev run slow:listen -t T6 --bg > /dev/null; rid=$(jq -r '.tasks[5].runs[-1]' "$E/.agents/state/tasks.json")
(hin Stop | hk --wait 2> /dev/null; echo "$?" > "$TMP/code") &
sleep 1; hin UserPromptSubmit | hk > /dev/null; sleep 2.5
check "a prompt typed in the terminal ends the listener quietly" "$(cat "$TMP/code" 2> /dev/null)" "0"
ev cancel "$rid" > /dev/null

# --- usage limits: codex app-server, agy usage, Claude's status line ------------
export XDG_CACHE_HOME=$TMP/cache
F=$TMP/fakebin && mkdir -p "$F"
cat > "$F/codex" <<'PY'
#!/usr/bin/env python3
# Stand-in for `codex app-server`: answers initialize and account/rateLimits/read
import json, sys, time
assert sys.argv[1:] == ["app-server"], sys.argv
now = int(time.time())
for line in sys.stdin:
    m = json.loads(line)
    assert "jsonrpc" not in m
    if m.get("method") == "initialize":
        print(json.dumps({"id": m["id"], "result": {"userAgent": "fake"}}), flush=True)
    elif m.get("method") == "account/rateLimits/read":
        win = lambda u, mins: {"usedPercent": u, "windowDurationMins": mins, "resetsAt": now + 3600}
        print(json.dumps({"method": "account/updated", "params": {}}), flush=True)
        print(json.dumps({"id": m["id"], "result": {"ordinaryUsageAllowed": True, "rateLimits": {},
              "rateLimitsByLimitId": {
                  "codex": {"limitId": "codex", "primary": win(12, 300), "secondary": win(85, 10080)},
                  "spark": {"limitId": "spark", "limitName": "Spark", "primary": win(3, 300), "secondary": None}}}}),
              flush=True)
PY
cat > "$F/agy" <<'SH'
#!/bin/sh
[ "$1 $2" = "usage --json" ] || exit 9
echo '{"quotas": [{"group": "Gemini Pro", "limit": "5h", "remaining": "40%", "resets": "17:00"}]}'
SH
chmod +x "$F/codex" "$F/agy"
lim() { PATH=$F:/usr/bin:/bin "$A" limits "$@"; }
out=$(lim)
has "limits: codex 5h" "$out" "codex: 5h 12 % used (resets"
has "limits: codex weekly" "$out" "weekly 85 % used"
has "limits: other codex buckets" "$out" "Spark 5h 3 % used"
has "limits: agy rows as they come" "$out" "group: Gemini Pro, limit: 5h, remaining: 40%"
has "limits: a window above 80 % is named" "$out" "At or above 80 %: codex weekly"
check "limits: no claude without claude or a record" "$(grep -c '^- claude' <<< "$out")" "0"
check "limits --json" "$(lim --json | jq -r '.[0].backend, .[0].windows[1].used' | tr '\n' ' ')" "codex 85.0 "
check "limits: nothing installed" "$(PATH=/usr/bin:/bin "$A" limits)" "No coding CLI (claude, codex, agy) is installed here."
printf '#!/bin/sh\nsleep 30\n' > "$F/codex"
has "limits: a codex that hangs times out" "$(PATH=$F:/usr/bin:/bin AGENTS_LIMIT_TIMEOUT=1 "$A" limits)" "codex: no answer"
# The status line records Claude's windows and prints a short line (or the user's own)
sl() { jq -nc --argjson f "$1" --argjson w "$2" --argjson r "$(( $(date +%s) + 7200 ))" \
    '{model: {display_name: "Opus"}, rate_limits: {five_hour: {used_percentage: $f, resets_at: $r}, seven_day: {used_percentage: $w, resets_at: ($r + 86400)}}}'; }
check "statusline: default line" "$(sl 42 10 | HOME=$TMP/nohome "$A" statusline)" "[Opus] 5h 42% 7d 10%"
check "statusline: recorded" "$(jq -r .rate_limits.five_hour.used_percentage "$XDG_CACHE_HOME/agents/claude-limits.json")" "42"
mkdir -p "$TMP/slhome/.claude" && echo '{"statusLine": {"type": "command", "command": "jq -r .model.display_name | tr a-z A-Z"}}' > "$TMP/slhome/.claude/settings.json"
check "statusline: the user's own status line" "$(sl 50 10 | HOME=$TMP/slhome "$A" statusline)" "OPUS"
check "statusline: survives junk" "$(echo nope | HOME=$TMP/nohome "$A" statusline; echo "rc=$?")" "
rc=0"
has "limits: claude from the record" "$(PATH=/usr/bin:/bin "$A" limits)" "claude: 5h 50 % used (resets .*), weekly 10 % used .*recorded by the status line 0 min ago"
# The hooks warn once per window and level
ev events > /dev/null
sl 86 10 | HOME=$TMP/nohome "$A" statusline > /dev/null
out=$(hin PostToolUse mcp__agents__list_tasks | hk | jq -r .hookSpecificOutput.additionalContext)
has "hook: a Claude window above 80 % warns" "$out" "Usage limit: Claude's 5h window 86 % used"
has "hook: and says what to do" "$out" "write_handoff"
check "hook: only once per level" "$(hin PostToolUse | hk)" ""
sl 96 10 | HOME=$TMP/nohome "$A" statusline > /dev/null
has "hook: again at 95 %" "$(hin UserPromptSubmit | hk | jq -r .hookSpecificOutput.additionalContext)" "5h window 96 % used"
out=$(evmcp "$INIT" "$(call 2 get_limits '{}')")
has "MCP get_limits" "$(sed -n 2p <<< "$out" | jq -r '.result.content[0].text')" "claude: 5h 96 % used"
has "the checklist has the limits" "$(ev brief)" "get_limits"
unset XDG_CACHE_HOME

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
