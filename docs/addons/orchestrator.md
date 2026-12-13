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

It creates `.agents/` and `AGENTS.md`, and links `CLAUDE.md` and `GEMINI.md` to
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
    decisions.md             decisions, append-only (D1, D2, ...)
    handoff.md               the note the current orchestrator leaves for the next one
  runs/
    <run>.json  <run>.md     one worker run: status, exit code; prompt and output
```

Commit `AGENTS.md`, `.agents/config.json` and `.agents/state/`: then the state also
moves with the repository, and git keeps the history of every handoff. `.agents/runs/`
is ignored by the `.gitignore` that `init` writes into `.agents/`. Antigravity also reads
a workspace's `.agents/` folder (`mcp_config.json`, skills); that's fine, the add-on only
uses `state/`, `runs/` and `config.json` in it.

A task has an id (`T1`, ...), a title, a status (`todo`, `in_progress`, `blocked`,
`review`, `done`, `cancelled`), an owner, a suggested model, the next step, dependencies,
notes and its runs. Writes take a lock and replace the file atomically, so several
agents can work at the same time.

The project is found from the folder the server or command runs in: the nearest folder
with `.agents/state/`, else the git top level, else the folder itself. An MCP server
started outside a project asks its client for its workspace folders (MCP roots).
`AGENTS_PROJECT` or a tool's `project` argument names it explicitly.

## MCP tools

| Tool | |
|---|---|
| `get_briefing` | Everything a new orchestrator needs in one text: the handoff, open tasks, running and finished workers, the latest decisions and the aliases |
| `list_tasks`, `get_task` | Tasks (open ones by default) and one task with notes and runs |
| `add_task`, `update_task` | Create a task; change status, owner, next step, ... or append a note |
| `add_decision`, `list_decisions` | Record a decision; read the latest ones |
| `read_handoff`, `write_handoff` | The handoff note |
| `dispatch` | Start a worker in the background on a task and/or a prompt |
| `get_run`, `list_runs` | A run's status and the end of its output; all runs |

Notes, decisions and handoffs are signed with the client's name (`claude-code`,
`codex-mcp-client`, ...), so you can see which model wrote what.

## Dispatching workers

`dispatch(model, task_id, prompt)` or `agents run MODEL -t T3 [-p "extra instructions"] [--bg]`.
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
calls time out); `get_run` shows how far it is. A worker that died without recording its
end, for example on a container restart, shows as `lost`.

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

`agents prompt` tells the model to call `get_briefing`, continue from the handoff,
dispatch instead of implementing, record decisions and write a handoff before it stops.
The same rules are in the sandbox's environment notes, so every CLI here knows them.

## Without MCP

Every tool has a command, for scripts, for CLIs without MCP and for you:

```bash
agents brief                                   # the briefing
agents tasks [-s all|todo|review|...]          # tasks
agents task add "Parse the config" -d "..." -n "read spec.md" [--after T1]
agents task set T3 -s done -m "merged"
agents decide "Use TOML for config" "JSON has no comments"
agents handoff write - < notes.md
agents run cheap -t T3                         # worker in the foreground
agents runs; agents run-show <run>
```

## Troubleshooting

- **A CLI doesn't list the `agents` server:** look for `orchestrator:` lines in the agent
  log. A config file that isn't valid JSON is left alone (`could not register`). Run
  `agents register claude` (or `agy`, or `codex`) as `agent` after fixing it. If your Codex
  release ignores servers in `/etc/codex/config.toml`, add it to your own config:
  `codex mcp add agents -- agents mcp`.
- **The tools work on the wrong project:** the server runs in the folder its CLI was
  started in. Start the CLI in the project, or pass `project` to the tool, or set
  `AGENTS_PROJECT`.
- **`dispatch` says a CLI is not installed:** its coding-agent add-on is missing or its
  install failed (agent log).
- **A worker hangs:** it's a normal process (`ps`, `kill`); its run then shows as `lost`.
