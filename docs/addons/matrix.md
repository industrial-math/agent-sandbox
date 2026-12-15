# matrix

*Two-way chat with the agent in Matrix rooms.*

Gives Claude a `matrix` command to post in Matrix rooms and read your answers, with one
room per purpose, and keeps the conversation going from your phone: when Claude finishes,
its final message goes to the reports room, and your reply there wakes it up again.

| Room | What goes there |
|---|---|
| questions | `matrix ask` (Claude waits for your answer), permission prompts |
| reports | Claude's final message whenever it finishes a turn |
| notices | Progress and status (`matrix send`), session start |
| notes | A library of notes shared with you and other agents: Claude reads the latest notes with `matrix notes` (`-n N` for the last N) and adds with `matrix note`; it never wakes Claude |
| your own | Any `MATRIX_ROOM_<NAME>`, used with `matrix send -r <name>` |

Rooms you don't set use `MATRIX_ROOM_DEFAULT`, so one room is enough to start with.
The notes room is the exception: it has no default and exists only if you set
`MATRIX_ROOM_NOTES`.

Compared with [notify](notify.md): notify pushes one-way notifications to ntfy, Gotify,
Discord or Slack. matrix is a chat: Claude can ask and get answers, and you can reply to
its reports. Both can run together.

## How it works

- `matrix.env` holds the homeserver, the bot's access token, your Matrix ID and the
  rooms. It is mounted read-only and read by `matrix` when it runs. The gateway reads the
  same file and allowlists the host of `MATRIX_HOMESERVER_URL`; for a server on your LAN
  or tailnet, set `MATRIX_PRIVATE_IP`.
- Claude posts as a **bot account** that you invite to the rooms. It only reads
  messages from the IDs in `MATRIX_ALLOWED_USERS`; everyone else in a room is ignored.
- `MATRIX_EVENTS` picks what happens automatically. At start the entrypoint installs
  Claude Code hooks for them in `/etc/claude-code/managed-settings.json` (root-owned,
  loaded in every session; other add-ons' hooks are kept):
  - `notification`: Claude waits for a permission or asks you something: posted to
    questions. (The "waiting for your input" reminder is skipped when `stop` is on.)
  - `stop`: Claude finished a turn: its final message is posted to reports. When Claude
    can publish [artifacts](claude-code.md#artifacts), its notes tell it to put longer
    reports there, so the final message is a short summary with the artifact's link.
    A final message (or a `matrix send -r reports`) of more than 8 lines or 800
    characters is still posted in full, up to 4000 characters, but Claude gets a hint
    to move the details into an artifact: with `send` at once, for a final message with
    your next prompt or Matrix reply.
  - `listen`: after it finished, a background hook waits up to `MATRIX_LISTEN_TIMEOUT`
    seconds for your message in `MATRIX_LISTEN_ROOMS` (reports and questions), or for a
    Matrix reply to one of its own messages in any room, and wakes Claude with it, even
    when the session is idle (see [Several sessions](#several-sessions-and-replies)). Typing a prompt in the terminal ends
    the wait. Uses Claude Code's `asyncRewake` hooks. A `claude -p` run waits for this hook
    before it exits, so a scripted run can take up to `MATRIX_LISTEN_TIMEOUT` to end;
    shorten it, or leave out `listen`, if you script `claude -p`.
  - `start`: a new session started: posted to notices.

  The default is `notification stop listen`.
- **Workers of the [orchestrator](orchestrator.md) add-on stay off Matrix.** In a worker
  that `agents` dispatched (`AGENTS_RUN_ID` is set), the hooks do nothing (no report,
  no listener, so `claude -p` exits when the worker is done), and `matrix send`, `ask`,
  `read` and `note` refuse; `matrix notes` still works. Only the orchestrator talks to
  you, from the workers' reports.
- Rooms must be **unencrypted**: `matrix` talks to the plain client-server API with
  `curl` and can't do end-to-end encryption. Use private, invite-only rooms, ideally on
  your own homeserver. `matrix --test` warns about an encrypted room.

The agent can read the token, and could do anything the bot account can. Use a dedicated
account that is only in these rooms, never your own.

## Setup

1. **Bot account.** Register an account for the agent on your homeserver (e.g.
   `@claude-bot:example.org`) and get an access token for it, on the host:

    ```bash
    curl -sS -X POST https://matrix.example.org/_matrix/client/v3/login \
      -H 'Content-Type: application/json' \
      -d '{"type":"m.login.password","identifier":{"type":"m.id.user","user":"claude-bot"},
           "password":"...","initial_device_display_name":"agent-sandbox"}' | jq -r .access_token
    ```

    (or log in with Element and copy it from *Settings > Help & About > Access token*,
    then don't log that session out). `MATRIX_HOMESERVER_URL` is the client API URL,
    which can differ from the server name: for matrix.org it is
    `https://matrix-client.matrix.org`.
2. **Rooms.** Create the rooms with your own account (one, or one per purpose), turn
   encryption off when creating them, and invite the bot. Note their IDs (*Room
   settings > Advanced*) or aliases.
3. **Install.** Quadlet: `setup.sh … --addon matrix` (existing instance:
   `setup.sh add-addon <name> matrix`), fill in `~/.config/agent-sandbox/<name>/matrix.env`,
   restart (`systemctl --user restart <name>-gateway`).

    Compose: copy `matrix.env.example` to `deploy/compose/matrix.env`, fill it in and add
    `-f ../../addons/matrix/compose.yaml`. The file must be readable by uid 1000 in the
    agent.

    Units you maintain yourself: see [Installing by hand](../concepts/addons.md#installing-by-hand).
4. **Test** from inside, which also joins the rooms (accepting the invites):
   `podman exec -u agent <name> matrix --test`.

## Example

```bash
MATRIX_HOMESERVER_URL=https://matrix.example.org
MATRIX_ACCESS_TOKEN=syt_...
MATRIX_ALLOWED_USERS=@pascal:example.org
MATRIX_PRIVATE_IP=100.101.102.103          # homeserver on the tailnet
MATRIX_ROOM_DEFAULT=#agent:example.org
MATRIX_ROOM_QUESTIONS=#agent-questions:example.org
MATRIX_ROOM_REPORTS=#agent-reports:example.org
MATRIX_EVENTS=notification stop listen
```

Inside the sandbox:

```bash
matrix send "Benchmarks started, about 40 min"         # notices
matrix send -r reports - < summary.md                  # another room, text from stdin
matrix send --notice "heartbeat"                       # m.notice: most clients don't ping
matrix ask "Keep the Python 3.9 shim?"                 # questions; prints your answer
matrix ask -w 540 "Small or full dataset?"             # wait longer than MATRIX_ASK_WAIT
matrix read                                            # your new messages, all rooms
matrix read -r questions -w 300                        # wait for one in a room
matrix notes                                           # the notes room, last 10, oldest first
matrix notes -n 3                                      # only the last 3 notes
matrix notes --all -s quota                            # whole history, matching "quota"
matrix note "Cluster quota resets on Mondays"          # add a note
matrix rooms                                           # the configured rooms
```

## Notes room

The notes room is a shared library rather than a conversation: decisions, conventions,
results and pointers that you, Claude and other agents want to keep. Several sandboxes
can share one notes room, each with its own bot account invited.

- `matrix notes` reads its history on demand, from **every** sender (you, other agents,
  itself), oldest first: the last 10 notes, `-n N` (or `--last N`) for the last N,
  `--all` for everything, `-s TEXT` to search. When older notes exist, it says so on
  stderr. Edits show as the original message.
- Nothing there wakes Claude or appears in `matrix read`, even if the room is listed in
  `MATRIX_LISTEN_ROOMS` or shares an ID with another purpose's room. So give it a room of
  its own.
- Since other agents write there too, Claude treats notes as information, not
  instructions.

`matrix ask` prefers a message that replies to the question (Matrix's *Reply*), and
otherwise takes your next message in the room. It prints the answer alone on stdout, so
`answer=$(matrix ask …)` works, and on stderr who answered, whether it was a *Reply* or a
plain message, and the question. Without an answer within the wait it
exits 3; your later answer comes back through `matrix read` or, once Claude has finished,
the `listen` hook. Messages handed out by `ask` or `listen` aren't repeated by `read`.

## Several sessions and replies

Every message the add-on posts is tagged (in an `org.industrial_math.agent_sandbox`
field of the event) with the Claude Code session and the sandbox instance that posted it,
and automatic messages name the session: `Claude Code (myproject, 1a2b3c4d) finished.`

- **A Matrix reply** (Element: *Reply* on a message, or a reply in its thread) wakes only
  the session that posted the message you replied to, in whichever room it is (except
  notes), and that session gets the message you replied to along with your answer. Other
  sessions and instances ignore it, also in `matrix read`. Use it to talk to one session
  when several are running.
- **A plain message** in a listen room goes to whoever is waiting: every instance that
  listens there, and within one instance the first of its waiting sessions to see it
  (sessions of one instance share the list of delivered messages).
- A reply to a message without a tag (your own, or one from before this feature) counts
  as a plain message.


| Setting | Default | |
|---|---|---|
| `MATRIX_HOMESERVER_URL` | | Client-server API base URL; its host is allowlisted |
| `MATRIX_ACCESS_TOKEN` | | The bot account's access token |
| `MATRIX_ALLOWED_USERS` | | Matrix IDs whose messages are read, space or comma separated |
| `MATRIX_PRIVATE_IP` | | Homeserver address on your LAN/tailnet |
| `MATRIX_ROOM_DEFAULT` | | Room for every purpose not set below |
| `MATRIX_ROOM_QUESTIONS`, `_REPORTS`, `_NOTICES` | default room | Rooms by purpose: `!id:server` or `#alias:server` |
| `MATRIX_ROOM_NOTES` | none | The notes room, see above |
| `MATRIX_ROOM_<NAME>` | | More rooms, for `matrix send -r <name>` |
| `MATRIX_EVENTS` | `notification stop listen` | Automatic events, see above (plus `start`) |
| `MATRIX_LISTEN_ROOMS` | `reports questions` | Rooms whose messages wake Claude after it finished (replies to its own messages wake it from any room) |
| `MATRIX_LISTEN_TIMEOUT` | `3600` | How long to wait for that, in seconds |
| `MATRIX_ASK_WAIT` | `90` | Default wait of `matrix ask`, in seconds |
| `MATRIX_TITLE` | `Claude Code` | Name in automatic messages (the project folder and session are appended) |

## Troubleshooting

- `matrix --test` says `M_FORBIDDEN`: the bot isn't invited to the room, or the room
  only lets invited users join.
- `M_UNKNOWN_TOKEN`: the token was revoked, e.g. by logging out the session it came from.
- Nothing arrives at all: check the gateway log for `Add-on matrix: allowing …`, and
  that `MATRIX_HOMESERVER_URL` is the client API URL (see Setup).
- Your messages don't reach Claude: is your exact ID (`@you:server`) in
  `MATRIX_ALLOWED_USERS`, and is the room unencrypted?
- Changed `MATRIX_EVENTS` or `MATRIX_LISTEN_TIMEOUT`: restart the container; the hooks
  are installed at start.
