# orchestrator

Tool-neutral orchestration state for Claude Code, Codex and the Antigravity CLI: tasks,
decisions and handoff as plain files in the project, a dispatch wrapper that runs a
worker on any of the three, and an MCP server (`agents mcp`) registered with all of them,
so that any model can take over as orchestrator.

The documentation for this add-on (setup, files, MCP tools, use) is on the docs site:
[orchestrator](https://www.industrial-mathematics.org/agent-sandbox/addons/orchestrator/)
(source: [docs/addons/orchestrator.md](../../docs/addons/orchestrator.md)).
