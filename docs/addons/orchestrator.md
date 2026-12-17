# orchestrator

*One orchestration state for every coding agent, so any model can take over.*

Claude Code, Codex and the Antigravity CLI can all start each other from the command
line, so a cheap model can do most of the work while an expensive one plans. What keeps
you from switching the *orchestrator* is that each CLI keeps its own memory, todo list and
session history. This add-on moves that state out of the CLIs into plain files in the
project and gives all three the same interface to it:

- **State in the project, owned by no tool:** tasks, decisions and the handoff note live
  in `.agents/state/`, worker output in `.agents/runs/`. Each CLI's own memory is only a
  cache.
- **An MCP server, `agents`, registered with every CLI:** typed tools (`get_briefing`,
  `add_task`, `update_task`, `dispatch`, ...) over the files. It is the primary interface,
  and it is the same for Claude, Codex and Gemini.
- **One dispatch wrapper:** `dispatch` (or `agents run`) starts a worker on
  `claude[:model]`, `codex[:model]` or `gemini[:model]`, records its output and moves the
  task along. The orchestrator never needs to know a vendor's flags.
- **One instruction file:** `agents init` writes `AGENTS.md` and links `CLAUDE.md` and
  `GEMINI.md` to it.
- **The orchestrator is told, it doesn't have to ask:** when a worker ends, fails, times
  out, is cancelled or dies, the orchestrator gets an event with the next step, and the
  briefing lists what runs and what needs a decision first. See
  [Worker events](#worker-events).

`agents` is a single Python script (standard library only) in `bin/`, on `PATH` in the
sandbox. Nothing is downloaded and no hosts are allowlisted: workers use the hosts of the
coding-agent add-ons.

## Setup

Use it together with one or more coding agents.

Quadlet: `setup.sh … --addon claude-code --addon codex --addon antigravity --addon orchestrator`,
or on an existing instance `setup.sh add-addon <name> orchestrator`, then restart it.

Compose, in `deploy/compose`: add `../../addons/orchestrator/compose.yaml` to the `-f`
list (or `COMPOSE_FILE` in `.env`) next to the coding agents.

At start, the add-on's hook registers the MCP server with each coding-agent add-on that
is mounted. The agent log shows one line per CLI:

| CLI | Where | Scope |
|---|---|---|
| Claude Code | `~/.claude/.claude.json`, `mcpServers.agents` | user (all projects) |
| Antigravity (`agy`) | `~/.gemini/config/mcp_config.json`, `mcpServers.agents` | user (all projects) |
| Codex | `/etc/codex/config.toml`, `[mcp_servers.agents]` (rewritten by the codex add-on at each start) | system |

An entry that is already there stays, and other servers are not touched.
`AGENTS_MCP_CLIENTS` in `sandbox.env` limits the CLIs (`claude codex agy` by default,
`none` for no registration). Check with `claude mcp list`, `codex mcp list` or
`agy mcp list`. To register by hand: `agents register claude codex agy`.

Then, once per project:

```bash
cd /workspace/myproject
agents init
```

It starts the project in the current git repository, or in the current folder outside
one (never in a parent's project). It creates `.agents/` and `AGENTS.md`, and links `CLAUDE.md` and `GEMINI.md` to
`AGENTS.md` (Codex reads `AGENTS.md` itself). An existing `CLAUDE.md` becomes
`AGENTS.md`, with an Orchestration section added; an existing `GEMINI.md` is left alone
and `init` tells you how to link it.

## The files

```
AGENTS.md                    instructions for every agent; CLAUDE.md, GEMINI.md -> AGENTS.md
.agents/
  config.json                worker aliases and backend commands
  state/
    tasks.json               tasks (source of truth)
    tasks.md                 the same, rendered for reading (generated)
    decisions.md             decisions, append-only (parser-D1, parser-D2, ...)
    handoff.md               the note the current orchestrator leaves for the next one
  runs/
    <run>.json  <run>.md     one worker run: status, exit code; prompt and output
                             (parser-T3-20261214-101500-codex)
    <run>.alive              the heartbeat of a running worker
    events.jsonl             worker events; events.cursor: how far the orchestrator has seen them
```

Commit `AGENTS.md`, `.agents/config.json` and `.agents/state/`: then the state also
moves with the repository, and git keeps the history of every handoff. `.agents/runs/`
is ignored by the `.gitignore` that `init` writes into `.agents/`. Antigravity also reads
a workspace's `.agents/` folder (`mcp_config.json`, skills); that's fine, the add-on only
uses `state/`, `runs/` and `config.json` in it.

A task has an id (`parser-T1`, ...; see [Ids](#ids-per-project)), a title, a status (`todo`, `in_progress`, `blocked`,
`review`, `done`, `cancelled`), an owner, a suggested model, the next step, dependencies,
notes and its runs. Writes take a lock and replace the file atomically, so several
agents can work at the same time.

## Several projects

Each project keeps its own `.agents/`, and projects can sit in subfolders of each other
(`/workspace` and `/workspace/tools/parser`, say). The project of a folder is the
nearest folder at or above it that has `.agents/state/` **or is a git repository**. So a
command in `/workspace/tools/parser/src` uses `parser`'s state, and a repository below
`/workspace` that has no state yet doesn't fall through to `/workspace`'s. A plain
subfolder without either belongs to its parent's project. Reading (`brief`, `tasks`,
`get_briefing`) never creates state; the first write, `init` or `init_project` does.

Choosing a project explicitly:

- **Command:** run it in the project, or `agents --project PATH|NAME ...`, where `NAME` is
  a project's folder name below the current folder (`agents --project parser tasks`).
  `agents projects` lists the projects in and below the current folder, `*` marking the
  one that a command here would use.
- **MCP:** a server starts with the project of the folder its CLI started in (or, outside
  any project, the CLI's workspace folders, MCP roots). `list_projects` shows the projects
  in and below it; `use_project` switches every later call of the session to another one;
  a tool's `project` argument applies to that call only. Both take an absolute path, a
  relative path or a project's folder name; a name that fits several projects is refused.
  `get_briefing` lists the projects below the current one.
- **Workers** run in their task's project with `AGENTS_PROJECT` set, so the `agents`
  calls they make, and their own MCP server, stay in that project.
- **`AGENTS_PROJECT`** pins one project for a command or a whole CLI session.

`agents prompt` names the project of the folder it runs in and tells the new
orchestrator to call `use_project` with it first, so `podman exec -w /workspace/tools/parser`
or a session started in `/workspace` ends up in the same place.

## Ids per project

Every project has an id, and it prefixes everything the project numbers, so ids from
several orchestrators never clash:

| | Example |
|---|---|
| Task | `parser-T3` |
| Decision | `parser-D2` |
| Run | `parser-T3-20261214-101500-codex`, or `parser-adhoc-...` without a task |

The id comes from the project's folder name (`/workspace/tools/Parser` is `parser`) and
is stored in `.agents/state/tasks.json`, so renaming the folder later changes nothing. If
a project near it, below the folder two levels up, already has that id (`/w/a/api` and
`/w/b/api`), the new one gets the parent's name in front (`b-api`), or a number. Choose it
yourself with `agents init --id NAME` (lowercase letters, digits and dashes, up to 24);
`agents set-id NAME` or `set_project_id` renames it later, with the tasks and decisions;
run ids stay as they are.

- **In a project, short forms work:** `T3`, `3` and `parser-T3` are the same task. Tools
  show the full id, and the orchestrator should use it in handoffs, decisions and what it
  tells you, so that it stays unambiguous.
- **An id of another project goes to that project:** `get_task("shop-T3")`,
  `update_task`, `dispatch` and `get_run` with `shop-...` ids work from any project below
  the same folders, with no `use_project` first (it looks below the CLI's folder and two
  folders above the current project). `agents task show shop-T3` does the same. With
  `AGENTS_PROJECT` set (every worker has it) or `--project`, an id of another project is
  refused instead, so a worker can't reach into other projects.
- **`use_project` and `--project` take the id** too, next to a path or a folder name.
  `list_projects` and `agents projects` show id and folder.
- **Two projects with one id** (for example a copied `.agents/`) make ids of that
  project ambiguous; the error tells you, and `set-id` in one of them fixes it.
- **Older state** (ids `T1`, `D1`, as in the first version of this add-on) is read as
  `parser-T1`, `parser-D1` and rewritten with the project's next change. Run files keep
  their names.
- Workers get `AGENTS_PROJECT_ID` next to `AGENTS_PROJECT`, `AGENTS_TASK` and
  `AGENTS_RUN_ID`.

## MCP tools

| Tool | |
|---|---|
| `list_projects`, `use_project`, `init_project`, `set_project_id` | Projects (id and folder) in and below the CLI's folder; switch the session to one; start state in one; give a project another id |
| `get_briefing` | Everything a new orchestrator needs in one text: the handoff, open tasks, running and finished workers, the latest decisions and the aliases |
| `list_tasks`, `get_task` | Tasks (open ones by default) and one task with notes and runs |
| `add_task`, `update_task` | Create a task; change status, owner, next step, ... or append a note |
| `add_decision`, `list_decisions` | Record a decision; read the latest ones |
| `read_handoff`, `write_handoff` | The handoff note |
| `dispatch` | Start a worker in the background on a task and/or a prompt |
| `get_run`, `list_runs` | A run's status and the end of its output; all runs |
| `cancel_run` | Stop a running worker and everything it started; its task goes back to `todo` |
| `wait_runs` | Wait (up to 110 s) for the next worker event; returns at once if there are unseen events or nothing runs |
| `get_limits` | How much of each CLI's 5-hour and weekly usage window is used, with reset times (see [Usage limits](#usage-limits)) |

Notes, decisions and handoffs are signed with the client's name (`claude-code`,
`codex-mcp-client`, ...), so you can see which model wrote what.

## Dispatching workers

`dispatch(model, task_id, prompt)` or `agents run MODEL -t parser-T3 [-p "extra instructions"] [--bg]`.
`MODEL` is an alias from `.agents/config.json` or `backend[:model]`:

| Backend | Runs |
|---|---|
| `claude` | `claude -p --dangerously-skip-permissions [--model M]`, prompt on stdin |
| `codex` | `codex exec --skip-git-repo-check [-m M] -`, prompt on stdin |
| `gemini` (`agy`) | `agy -p PROMPT --dangerously-skip-permissions [--model M]` |

The worker gets the task (title, description, next step), the orchestrator's extra
instructions and a few rules: follow `AGENTS.md`, don't change task status, end with a
report. `AGENTS_PROJECT`, `AGENTS_TASK` and `AGENTS_RUN_ID` are set in its environment.
Its output goes to `.agents/runs/<run>.md`. The task moves to `in_progress` when the worker
starts, to `review` when it exits with 0 and to `blocked` otherwise; the orchestrator
reviews the result and sets `done`. `dispatch` always runs in the background (MCP tool
calls time out); `get_run` shows how far it is.

The CLI runs in a process group of its own. `cancel_run` (or `agents cancel RUN`) ends it
with everything it started; the run shows as `cancelled` and its task goes back to
`todo`. A worker that runs longer than `worker_timeout_minutes` in `.agents/config.json`
(120 by default, `0` for no limit) is stopped the same way; the run shows as `timeout` and
its task as `blocked`. A worker that died without recording its end, for example on a
container restart, shows as `lost`, and its task as `blocked` (see below).

`dispatch` refuses a task that already has a running worker, and `update_task` refuses
to set `done` while one runs: wait for it or cancel it first. A run that ends after its
task was dispatched again, or set `done` or `cancelled`, only adds a note to the task.

## Worker events

A weaker orchestrator model reliably does what it is told, but it rarely notices on its
own that a worker has finished or died. So the add-on doesn't leave that to it:

- **Every end is an event.** The worker's wrapper appends one to
  `.agents/runs/events.jsonl` however the run ends: `done`, `failed`, `timeout`,
  `cancelled`, or an error of the wrapper itself. Each event says what to do next
  ("review it: get_run, then update_task").
- **Dead workers are found.** The wrapper touches `.agents/runs/<run>.alive` every 15
  seconds. A run whose process is gone, whose heartbeat is older than 3 minutes (a frozen
  wrapper, or a container restart that gave its pid to another process) or that never
  started is marked `lost`, with an event, and its task goes to `blocked`. Before, such
  a task stayed `in_progress` forever.
- **Long runs check in.** Every `worker_checkin_minutes` (30 by default, `0` for never) a
  running worker produces a "still running" event, so the orchestrator looks at it.
- **The events come to the orchestrator.** Each event is shown once (one cursor per
  project), by whichever of these comes first:
    - the result of *any* `agents` MCP tool, with what still runs and what needs
      attention (this works for Claude Code, Codex and the Antigravity CLI alike);
    - `wait_runs`, which waits for the next event instead of polling `get_run`;
    - in Claude Code, hooks the add-on installs in the managed settings: after every
      tool call and prompt (`PostToolUse`, `UserPromptSubmit`) the new events are added
      as context, and when Claude stops while workers run, a background `Stop` hook
      (`asyncRewake`, like the matrix listener) waits and **wakes the orchestrator** with
      the next event. A prompt typed in the terminal ends that wait. At `SessionStart`
      the hook says what runs and needs attention, and after a compaction it repeats the
      checklist;
    - `get_briefing`, and `agents events` / `agents wait` on the command line
      (`agents brief` and `agents events --peek` show events without marking them seen).
- **The briefing starts with what needs a decision:** running workers with their age,
  new events and a "Needs your attention" list worked out from the state (tasks in
  `review` or `blocked`, a task `in_progress` with no worker, tasks ready to dispatch),
  before the handoff. It ends with the orchestrator checklist.
- **A light check of pull requests:** the worker prompt asks for a PR description and
  the PR's URL in the report, and setting a task `done` whose last run mentions a pull
  request reminds the orchestrator to check that the PR has a description. It never
  refuses.

The hooks do nothing in workers (`AGENTS_RUN_ID`) and in folders without orchestration
state. They watch the project of the folder Claude started in and the projects below it.
`AGENTS_HOOKS=off` in `sandbox.env` leaves them out; `AGENTS_WAIT_TIMEOUT` (14400 seconds)
limits how long the `Stop` hook waits. There is meant to be one orchestrator per project:
two sessions that both orchestrate it share the events, each seeing some of them.

### The orchestrator checklist

The takeover prompt, the end of the briefing, `AGENTS.md` (for new projects) and the
context after a compaction carry the same short checklist: worker events first; read and
review every finished run, so that no task stays in `review`; find out why runs failed or
were lost; check the result (and a PR's description) before `done`; dispatch instead of
implementing; report to the user with a short summary and the artifact's link only
(details go into an [artifact](claude-code.md#artifacts), the reports room stays short);
check the [usage limits](#usage-limits) before a batch of work and hand over early when
the orchestrator's own CLI is close to one; tell the user what still runs before ending a
turn, and `write_handoff` before stopping.

## Usage limits

When the orchestrator's own plan hits its 5-hour or weekly limit, everything stops, even
though Codex or Gemini workers could have carried on. To hand over in time, the
orchestrator has to see the limits before it hits them. `get_limits` (or
`agents limits [--json]`) shows, for each CLI installed here, how much of each window is
used and when it resets:

```text
Usage limits of the coding CLIs (5-hour and weekly windows, resets in local time):
- claude: 5h 83 % used (resets 20:45), weekly 41 % used (resets Mon 21 Dec 08:05); recorded by the status line 2 min ago
- codex: 5h 12 % used (resets 19:45), weekly 85 % used (resets Sat 19 Dec 11:00)
- agy:
    group: Gemini Pro, limit: weekly, remaining: 62%

At or above 80 %: claude 5h, codex weekly. Route new work to a CLI with headroom. ...
```

Where the numbers come from:

| CLI | Source |
|---|---|
| Codex | `codex app-server`, request `account/rateLimits/read`: the same numbers as `/status` in the TUI (primary window 5 hours, secondary weekly). Needs a ChatGPT login; an API key has no such windows. |
| Antigravity | `agy usage --json` (agy 1.5.22 or later), the same as `/usage` in the TUI. Its rows are shown as `agy` prints them. Not available with a Gemini API key. |
| Claude Code | There is no command for it outside the interactive `/usage`. Claude Code passes `rate_limits` (5 hours and 7 days, claude.ai plans only) to its status line, so the add-on makes `agents statusline` the status line in the managed settings. It records the numbers and then runs your own status line from `~/.claude/settings.json` unchanged (or prints `5h 42% 7d 10%`). The record is as fresh as the last reply of an interactive session; workers (`claude -p`) don't update it. |

The Claude Code hooks also warn the orchestrator when a Claude window reaches 80 % and
again at 95 % (once per window and level): dispatch the rest to Codex or Gemini, write
the handoff and tell you which CLI can take over. `AGENTS_LIMIT_WARN` changes the 80,
`AGENTS_LIMIT_TIMEOUT` (20 seconds) limits the wait for each CLI's answer, and
`AGENTS_STATUSLINE=off` leaves the status line alone (then `limits` has no Claude numbers).

### Workers don't talk to you

Only the orchestrator talks to you. `AGENTS_RUN_ID` marks a worker's whole process tree,
and the add-ons that reach you respect it:

- [matrix](matrix.md): the Claude Code hooks do nothing in a worker (no finish report, and
  no listener waiting up to an hour for your reply, which would keep `claude -p` from
  exiting). `matrix send`, `ask`, `read` and `note` refuse; `matrix notes` still works.
- [notify](notify.md): the hook does nothing and the `notify` command refuses.
- The worker prompt tells the worker to put everything into its final report instead.

The sandbox installs no hooks for Codex or `agy`, so their workers had nothing to skip.
Hooks or notifications of your own (in `~/.claude/settings.json`, Codex's `notify`
setting, ...) also run in workers; check `AGENTS_RUN_ID` in them to keep them quiet.

The workers run with their CLI's permission checks off, like `claude
--dangerously-skip-permissions` in this sandbox: the container and its gateway are the
sandbox. Worker logins are the coding-agent add-ons' logins.

Aliases and backends can be changed per project:

```json
{
  "aliases": {
    "worker": "codex",
    "cheap": "claude:haiku",
    "planner": "claude:opus",
    "reviewer": "gemini"
  },
  "worker_timeout_minutes": 120,
  "worker_checkin_minutes": 30,
  "backends": {
    "claude": { "command": ["claude", "-p", "--dangerously-skip-permissions"], "model_args": ["--model", "{model}"] }
  }
}
```

A backend's `command` gets the prompt on stdin, or in place of `{prompt}` if one of its
arguments contains it; `model_args` are added when a model is given. The model names are
whatever the CLI accepts (`claude --model`, `codex -m`, `agy models`).

## A cheap orchestrator by default

With the state in files, orchestrating is mostly reading the briefing, routing tasks and
checking runs. That doesn't need the strongest model. A workable split:

- **Orchestrator:** a mid-tier or cheap model (Claude Sonnet or Haiku, a small Codex
  model, Gemini Flash) runs the session and talks to you.
- **Workers:** whatever is cheapest for the task, often on another vendor's plan:
  `dispatch` to `worker`, `cheap` or `gemini`.
- **Planner and reviewer:** the expensive model, only as a worker: `dispatch(model="planner",
  prompt="Plan T5: ...")` and read its run. It never holds the session, so it spends tokens
  only on the hard part.

To hand over, the current orchestrator calls `write_handoff`. The next one, of any vendor,
starts with the takeover prompt:

```bash
claude --model sonnet "$(agents prompt)"
codex "$(agents prompt)"
agy        # then paste the output of `agents prompt`
```

`agents prompt` tells the model to switch to the project of the folder it runs in
(`use_project`), call `get_briefing`, continue from the handoff,
dispatch instead of implementing, record decisions and write a handoff before it stops.
The same rules are in the sandbox's environment notes, so every CLI here knows them.

## Without MCP

Every tool has a command, for scripts, for CLIs without MCP and for you:

```bash
agents brief                                   # the briefing
agents projects                                # projects (id, folder) in and below this folder
agents init --id parser; agents set-id parser2  # choose or change the project id
agents --project parser tasks                  # another project, by folder name or path
agents tasks [-s all|todo|review|...]          # tasks
agents task add "Parse the config" -d "..." -n "read spec.md" [--after T1]
agents task set parser-T3 -s done -m "merged"          # T3 or 3 in this project; shop-T3 routes to shop
agents decide "Use TOML for config" "JSON has no comments"
agents handoff write - < notes.md
agents run cheap -t T3                         # worker in the foreground
agents runs; agents run-show <run>; agents cancel <run>
agents events [--peek]; agents wait -t 600     # worker events; wait for the next one
agents limits [--json]                         # 5-hour and weekly usage of claude, codex, agy
```

## Troubleshooting

- **A CLI doesn't list the `agents` server:** look for `orchestrator:` lines in the agent
  log. A config file that isn't valid JSON is left alone (`could not register`). Run
  `agents register claude` (or `agy`, or `codex`) as `agent` after fixing it. If your Codex
  release ignores servers in `/etc/codex/config.toml`, add it to your own config:
  `codex mcp add agents -- agents mcp`.
- **The tools work on the wrong project:** the server starts with the project of the
  folder its CLI was started in. Call `use_project` (or start the CLI in the project, or
  set `AGENTS_PROJECT`). `list_projects` shows which one is current. A subproject that is
  neither a git repository nor has `.agents/state/` belongs to its parent's project: run
  `agents init` in it.
- **"belongs to project 'x', which is not below here":** the id names a project the server
  can't find from where it runs. `use_project` it with its path first. **"several projects
  have the id 'x'":** run `agents set-id` in one of them.
- **`dispatch` says a CLI is not installed:** its coding-agent add-on is missing or its
  install failed (agent log).
- **The orchestrator isn't woken when a worker ends (Claude Code):** look for
  `orchestrator: Claude Code hooks` in the agent log and for `agents hook` in
  `/etc/claude-code/managed-settings.json`. The hooks watch the project of the folder
  Claude started in and those below it; a project elsewhere (chosen with `use_project`)
  still gets its events with the `agents` tools' results and `wait_runs`.
- **A worker hangs:** `cancel_run` / `agents cancel RUN` stops it; `worker_timeout_minutes`
  stops it anyway after two hours by default. If a Claude worker never exits, look for a
  hook of your own that waits: hooks in `claude -p` keep the run alive until they end.
