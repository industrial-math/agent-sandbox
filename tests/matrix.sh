#!/usr/bin/env bash
# Tests of the matrix add-on's client (addons/matrix/bin/matrix) against a mock
# homeserver (tests/matrix-mock.py) that caches /sync answers like Synapse does.
# Needs bash, curl, jq and python3; no containers.
#
#   tests/matrix.sh [PATH_TO_MATRIX]     (default: addons/matrix/bin/matrix)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
M=${1:-$HERE/../addons/matrix/bin/matrix}
PORT=${MATRIX_MOCK_PORT:-18448}
HS=http://127.0.0.1:$PORT
TMP=$(mktemp -d)
python3 -I "$HERE/matrix-mock.py" "$PORT" & MOCK=$!
cleanup() { kill "$MOCK" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
for _ in $(seq 50); do curl -s "$HS/test/sent" > /dev/null && break; sleep 0.1; done

Q='!questions:test' R='!reports:test' N='!notices:test' NOTES='!notes:test'
cat > "$TMP/matrix.env" <<ENV
MATRIX_HOMESERVER_URL=$HS
MATRIX_ACCESS_TOKEN=bot
MATRIX_ALLOWED_USERS=@user:test
MATRIX_ROOM_QUESTIONS=$Q
MATRIX_ROOM_REPORTS=$R
MATRIX_ROOM_NOTICES=$N
MATRIX_ROOM_NOTES=$NOTES
MATRIX_EVENTS=notification stop listen
MATRIX_LISTEN_TIMEOUT=3
ENV
export MATRIX_ENV_FILE=$TMP/matrix.env MATRIX_STATE_DIR=$TMP/state

fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1${2:+: $2}"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "expected '$3', got '$2'"; fi; }
has()   { if grep -q -- "$3" <<< "$2"; then ok "$1"; else fail "$1" "no '$3' in: $(head -c 300 <<< "$2")"; fi; }
post() {   # post ROOM BODY [REPLY_TO] [SENDER]: a message from the user (or agent2)
    jq -nc --arg r "$1" --arg b "$2" --arg t "${3:-}" --arg a "${4:-}" '{room: $r, body: $b, reply_to: $t, as: $a}' \
        | curl -s -X POST --data-binary @- "$HS/test/post" | jq -r .event_id
}
sent_count() { curl -s "$HS/test/sent" | jq --arg r "$1" '[.[] | select(.room == $r)] | length'; }
# One Claude Code Stop: the report hook and the background listener (asyncRewake),
# as Claude Code runs them. Prints the listener's exit code; its stderr goes to $TMP/wake.
stop() {
    local in
    in=$(jq -nc --arg s "${1:-s1}" '{hook_event_name: "Stop", session_id: $s, cwd: "/workspace/proj", last_assistant_message: "done"}')
    "$M" --hook <<< "$in" &
    "$M" --hook-listen <<< "$in" 2> "$TMP/wake" &
    local l=$!
    [ -z "${2:-}" ] || { sleep 1; post "$R" "$2" > /dev/null; }
    wait "$l"; echo $?
    wait
}

"$M" --test > /dev/null && ok "--test joins and posts" || fail "--test joins and posts"
"$M" send "hello" && check "send goes to notices" "$(curl -s "$HS/test/sent" | jq -r 'last | "\(.room) \(.body)"')" "$N hello"

# One reply wakes Claude once: Claude answers, stops again, and the next listener must
# not hand out the same message (Synapse's cached initial sync gave it an old token).
check "a reply after a stop wakes Claude" "$(stop s1 "Message received")" 2
grep -q "Message received" "$TMP/wake" && ok "the wake carries the reply" || fail "the wake carries the reply" "$(cat "$TMP/wake")"
check "the next stop doesn't wake again" "$(stop s1)" 0
check "nor the one after" "$(stop s1)" 0
check "every stop posted a report" "$(sent_count "$R")" 4   # --test + 3 stops

# read: not what a wake already delivered, new messages once
check "read doesn't repeat a delivered reply" "$("$M" read -r reports)" "(no new messages)"
post "$R" "second note" > /dev/null
"$M" read -r reports | grep -q "second note" && ok "read shows a new message" || fail "read shows a new message"
check "read shows it only once" "$("$M" read -r reports)" "(no new messages)"
check "nor does a later stop wake with it" "$(stop s1)" 0

# ask: a message from before the question is no answer, a reply to it is
post "$Q" "older chatter" > /dev/null
check "ask ignores messages from before the question" "$("$M" ask -w 2 "Q1?" 2>/dev/null; echo "rc=$?")" "rc=3"
( sleep 1; ev=$(curl -s "$HS/test/sent" | jq -r 'last.event_id')
  post "$Q" "about something else" '$ev1'; sleep 0.3; post "$Q" "yes" "$ev"; ) > /dev/null & bg=$!
check "ask takes the reply to the question, not one to another message" "$("$M" ask -w 5 "Q2?" 2> "$TMP/ask-err")" "yes"
wait "$bg"
check "ask says on stderr it was a reply, quoting the question" "$(tr '\n' '|' < "$TMP/ask-err")" \
    "matrix: answer from @user:test, a Matrix reply to your question:|> Q2?|"
( sleep 1; post "$Q" "plain answer" ) > /dev/null & bg=$!
"$M" ask -w 5 "Q3?" > /dev/null 2> "$TMP/ask-err"; wait "$bg"
check "ask says on stderr when the answer was a plain message" "$(head -n 1 "$TMP/ask-err")" \
    "matrix: answer from @user:test, a plain message after your question:"

# A prompt typed in the terminal ends the wait
( sleep 1; "$M" --hook <<< '{"hook_event_name":"UserPromptSubmit","session_id":"s2"}'; sleep 0.5; post "$R" "late" > /dev/null ) & bg=$!
check "a terminal prompt cancels the listener" "$(stop s2)" 0
wait "$bg"

# The notes room: a library read in full on demand, never a wake
"$M" read > /dev/null   # what earlier tests left unread
"$M" note "Benchmark baseline: 41.2 s on main" \
    && check "note goes to the notes room" "$(curl -s "$HS/test/sent" | jq -r 'last.room')" "$NOTES"
post "$NOTES" "Use the full dataset from now on" > /dev/null
post "$NOTES" "Cluster quota resets on Mondays" "" agent2 > /dev/null
sed -i 's/^MATRIX_LISTEN_ROOMS=.*//; $a MATRIX_LISTEN_ROOMS=reports questions notes' "$TMP/matrix.env"
check "a note never wakes Claude, even in MATRIX_LISTEN_ROOMS" "$(stop s3 "" & sleep 1; post "$NOTES" "another note" > /dev/null; wait)" 0
check "read skips the notes room" "$("$M" read)" "(no new messages)"
"$M" read -r notes > /dev/null 2>&1 && fail "read -r notes points to matrix notes" || ok "read -r notes points to matrix notes"
notes=$("$M" notes)
check "notes lists every sender, oldest first" "$(grep -o '@[a-z0-9]*:test' <<< "$notes" | tr '\n' ' ')" "@bot:test @bot:test @user:test @agent2:test @user:test "
check "notes -n keeps the newest" "$("$M" notes -n 1 2>/dev/null | sed -n 2p)" "another note"
check "notes -s searches" "$("$M" notes -s QUOTA | sed -n 2p)" "Cluster quota resets on Mondays"
for i in $(seq 120); do post "$NOTES" "bulk $i" > /dev/null; done
check "notes --all pages through the whole history" "$("$M" notes --all | grep -c '^bulk ')" 120
check "notes shows 10 by default" "$("$M" notes 2>/dev/null | grep -c '^\[')" 10
check "notes -n 5 shows the last 5" "$("$M" notes -n 5 2>/dev/null | grep '^bulk ' | tr '\n' ' ')" "bulk 116 bulk 117 bulk 118 bulk 119 bulk 120 "
check "notes N and --last N are -n N" "$("$M" notes 3 2>/dev/null | grep -c '^\['),$("$M" notes --last 2 2>/dev/null | grep -c '^\[')" "3,2"
check "notes says when there are older ones" "$("$M" notes -n 5 2>&1 >/dev/null)" "(the last 5 notes; older ones: matrix notes -n N, --all, -s TEXT)"
check "notes is quiet when it shows everything" "$("$M" notes --all 2>&1 >/dev/null; "$M" notes -s 'quota resets' 2>&1 >/dev/null)" ""

# The reports room gets a short summary and the artifact's link: a long report is still
# posted, with a hint; other rooms and short reports get none
long=$(seq 1 20 | sed 's/^/detail line /')
err=$("$M" send -r reports "$long" 2>&1 >/dev/null)
check "a long report is still posted" "$(curl -s "$HS/test/sent" | jq -r 'last | "\(.room) \(.body | length)"')" "$R ${#long}"
has "with a hint to use an artifact" "$err" "the artifact's link"
has "that says how long it was" "$err" "20 lines"
check "a short report gets no hint" "$("$M" send -r reports "Done: https://claude.ai/code/artifact/x" 2>&1 >/dev/null)" ""
check "a long notice gets no hint" "$("$M" send "$long" 2>&1 >/dev/null)" ""
check "the help says so" "$("$M" --help | grep -c "artifact's link")" 1
hk_in() { jq -nc --arg e "$1" --arg m "${2:-}" '{hook_event_name: $e, session_id: "lr", last_assistant_message: $m}'; }
"$M" --hook <<< "$(hk_in Stop "$long")"
out=$("$M" --hook <<< "$(hk_in UserPromptSubmit)")
has "a long final message: a hint with the next prompt" "$out" "the artifact's link"
check "only once" "$("$M" --hook <<< "$(hk_in UserPromptSubmit)")" ""
"$M" --hook <<< "$(hk_in Stop "$long")"; "$M" --hook <<< "$(hk_in Stop "All done, see the artifact")"
check "a short final message clears it" "$("$M" --hook <<< "$(hk_in UserPromptSubmit)")" ""
"$M" --hook <<< "$(hk_in Stop "$long")"
hk_in Stop "$long" | "$M" --hook-listen 2> "$TMP/wake-lr" & p1=$!; sleep 1
post "$R" "thanks" > /dev/null; wait $p1
has "and with a Matrix reply that wakes the session" "$(cat "$TMP/wake-lr")" "had 20 lines"

# Matrix replies wake only the session whose message they answer, in any room, and
# carry the message replied to. Several sessions (and instances) listen at once.
"$M" read > /dev/null
sed -i 's/^MATRIX_LISTEN_ROOMS=.*/MATRIX_LISTEN_ROOMS=reports/' "$TMP/matrix.env"
listen() {   # listen SESSION [INSTANCE]: a Stop listener; exit code -> $TMP/rc-SESSION
    jq -nc --arg s "$1" '{hook_event_name: "Stop", session_id: $s}' \
        | MATRIX_INSTANCE=${2:-} "$M" --hook-listen 2> "$TMP/wake-$1"
    echo $? > "$TMP/rc-$1"
}
report() {   # report SESSION: its finish report; prints the event ID
    jq -nc --arg s "$1" '{hook_event_name: "Stop", session_id: $s, last_assistant_message: ("work of " + $s)}' | "$M" --hook
    curl -s "$HS/test/sent" | jq -r 'last.event_id'
}
ev_a=$(report sa); report sb > /dev/null
listen sa & p1=$!; listen sb & p2=$!; listen sc & p3=$!; sleep 1
post "$R" "go on with step 2" "$ev_a" > /dev/null
wait $p1 $p2 $p3
check "a reply wakes the session it answers" "$(cat "$TMP/rc-sa")" 2
check "and no other session" "$(cat "$TMP/rc-sb") $(cat "$TMP/rc-sc")" "0 0"
grep -q "> .*work of sa" "$TMP/wake-sa" && grep -q "go on with step 2" "$TMP/wake-sa" \
    && ok "the wake quotes the message replied to" || fail "the wake quotes the message replied to" "$(cat "$TMP/wake-sa")"
ev_n=$(CLAUDE_CODE_SESSION_ID=sb "$M" send "halfway there" && curl -s "$HS/test/sent" | jq -r 'last.event_id')
listen sa & p1=$!; listen sb & p2=$!; sleep 1
post "$N" "nice, skip the plots" "$ev_n" > /dev/null
wait $p1 $p2
check "a reply in a room outside MATRIX_LISTEN_ROOMS still wakes its session" "$(cat "$TMP/rc-sb") $(cat "$TMP/rc-sa")" "2 0"
ev_x=$(report sx)
listen sx elsewhere & p1=$!; sleep 1
post "$R" "for the other instance" "$ev_x" > /dev/null
wait $p1
check "a reply to another instance's message doesn't wake this one" "$(cat "$TMP/rc-sx")" 0
check "read leaves a reply to another session alone" "$(CLAUDE_CODE_SESSION_ID=sa "$M" read)" "(no new messages)"
ev_q=$(CLAUDE_CODE_SESSION_ID=sa "$M" send -r reports "which variant?" && curl -s "$HS/test/sent" | jq -r 'last.event_id')
post "$R" "variant B" "$ev_q" > /dev/null
check "read shows a reply to its own message with the message" \
    "$(CLAUDE_CODE_SESSION_ID=sa "$M" read | sed -n 2,3p | tr '\n' '|')" "(in reply to)|> which variant?|"
CLAUDE_CODE_SESSION_ID=sa "$M" note "a note of sa" && ev_note=$(curl -s "$HS/test/sent" | jq -r 'last.event_id')
listen sa & p1=$!; sleep 1
post "$NOTES" "thanks" "$ev_note" > /dev/null
wait $p1
check "a reply to a note doesn't wake its author" "$(cat "$TMP/rc-sa")" 0

# A worker of the orchestrator add-on (AGENTS_RUN_ID) never talks to the user: its Stop
# posts nothing, its listener returns at once (claude -p can exit), its commands refuse
before=$(curl -s "$HS/test/sent" | jq length)
start=$SECONDS
check "a worker's stop doesn't wake" "$(AGENTS_RUN_ID=T1-run stop w1 "a reply")" 0
check "a worker's listener returns at once" "$(( SECONDS - start < 3 ))" 1
for ev in Stop Notification SessionStart; do
    AGENTS_RUN_ID=T1-run "$M" --hook <<< "{\"hook_event_name\":\"$ev\",\"session_id\":\"w1\",\"source\":\"startup\"}"
done
check "a worker's hooks post nothing" "$(curl -s "$HS/test/sent" | jq length)" "$before"
for c in send ask read note; do
    AGENTS_RUN_ID=T1-run "$M" "$c" "x" 2> /dev/null && fail "a worker can't $c" || ok "a worker can't $c"
done
check "a worker still reads the notes" "$(AGENTS_RUN_ID=T1-run "$M" notes -n 1 >/dev/null 2>&1 && echo ok)" ok
check "and posted nothing" "$(curl -s "$HS/test/sent" | jq length)" "$before"

echo
[ "$fails" = 0 ] && echo "All matrix tests passed." || { echo "$fails matrix test(s) failed."; exit 1; }
