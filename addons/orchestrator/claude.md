## Orchestration state (agents)

Orchestration state is shared by every coding agent here (Claude Code, Codex, the
Antigravity CLI) and lives in plain files in the project, not in any agent's memory:
`.agents/state/` (tasks.json, decisions.md, handoff.md) and `.agents/runs/` (worker
output). Use the `agents` MCP server (tools `get_briefing`, `list_tasks`, `add_task`,
`update_task`, `add_decision`, `write_handoff`, `dispatch`, `get_run`, ...) or the
`agents` command (`agents help`); don't edit the state files by hand. Your own memory
or todo system is a cache: where it disagrees with `.agents/state/`, the files win.

Each project has its own `.agents/`, also in subfolders: the nearest folder with
`.agents/state/` or a git repository is the project. The MCP server starts with the
project of the folder the CLI started in; `list_projects` shows the others and
`use_project` switches to one. Every project has an id that prefixes its task, decision and run ids (`parser-T3`,
`parser-D2`), so ids of several projects never clash; always write the full id in
handoffs and to the user. An id of another project works in any tool and goes to that
project. When you orchestrate: start with `get_briefing` and follow the checklist at its end,
route work instead of doing it (`dispatch` a task to an alias from `.agents/config.json`
or to `claude[:model]`, `codex[:model]`, `gemini[:model]`), review finished runs and set
the task to done, record decisions with `add_decision`, and call `write_handoff` before
you stop, so that any other model can take over. Reports to the user (your final
message, the Matrix reports room) are a short summary and the artifact's link only;
details, tables, logs and reviews go into an artifact. `get_limits` shows how much of each CLI's 5-hour and weekly usage window is used: check
it before a batch of work, route work away from a CLI close to its limit, and hand over
early (`write_handoff`) when it is your own. You are told when a worker ends,
fails, is lost or still runs after a while: these worker events come after the results
of the `agents` tools and, in Claude Code, from hooks that also wake you when you have
stopped; handle them first. `wait_runs` waits for the next one; don't poll `get_run`. A new project starts with `agents init`
(AGENTS.md, with CLAUDE.md and GEMINI.md linked to it). When you are a worker
(`AGENTS_RUN_ID` is set), do the task you were given, don't change task status and
don't contact the user (matrix, notify): everything goes into your final report.
