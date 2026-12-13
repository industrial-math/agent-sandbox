# agent-sandbox

[![AI generation](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/industrial-math/agent-sandbox/badges/ai-generation.json)](https://www.industrial-mathematics.org/aisignoff/levels/#generation-g0-to-g3)
[![Human review](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/industrial-math/agent-sandbox/badges/ai-human-review.json)](https://www.industrial-mathematics.org/aisignoff/levels/#human-review-h0-to-h3)
[![AI review](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/industrial-math/agent-sandbox/badges/ai-review.json)](https://www.industrial-mathematics.org/aisignoff/levels/#ai-review-a0-to-a3)

Sandboxed containers for running Claude Code, OpenAI Codex or Google's Antigravity CLI (and similar coding agents)
with `--dangerously-skip-permissions` / `--yolo`, without handing them your machine or your
network.

**Documentation: https://www.industrial-mathematics.org/agent-sandbox/**

- **Small images per language:** `minimal`, `node`, `julia`, `octave` or `full`, all with
  Python (uv). Each comes headless or as `-utils` with a virtual display and headless
  Chromium.
- **Network through a gateway:** the agent container has no network of its own. It
  shares the namespace of a gateway sidecar that runs the firewall and a filtering
  proxy, so the agent can't change the rules. Only allowlisted hosts get through; LAN,
  cloud metadata and IPv6 are blocked. Optionally all traffic leaves only through a
  Tailscale exit node.
- **The coding agent is an add-on:** Claude Code, Codex and the Antigravity CLI (Gemini)
  are installed at container start, any of them. The orchestrator add-on gives them one
  shared task, decision and handoff state behind an MCP server, so any of them can
  orchestrate the others. More add-ons for GitHub (as a GitHub App) or another Git host,
  push notifications, local GPUs, a remote GPU server, Slurm clusters and LaTeX
  (a shared TeX Live).
- **Runs on** rootless Podman with Quadlet (systemd user services, recommended on Linux)
  or Docker / Podman Compose.

```
┌─ network namespace of the gateway ──────────────────────────────────────────┐
│  agent container (no network caps, joins this namespace)                    │
│        │ HTTPS_PROXY=127.0.0.1:3128                                         │
│        ▼                                                                    │
│  proxy (tinyproxy): allowlist by hostname ──▶ firewall: only the proxy may  │
│                                               connect out, public IPs only  │
│                                               (or only via tailscale0)      │
└─────────────────────────────────────────────────────────────────────────────┘
```

## Quick start: Podman Quadlet (Linux, recommended)

Needs Podman >= 5.0. The containers run as systemd user services under a dedicated user.

```bash
sudo useradd -m agent-sandbox                     # once
cd deploy/quadlet
./setup.sh --flavor node-utils --name web --workspace /var/srv/agent-sandbox/web --port 5173
# or let it ask for image, add-ons, limits and network:  ./setup.sh -i
```

Then, as the sandbox user (`sudo machinectl shell agent-sandbox@`):

```bash
systemctl --user daemon-reload
systemctl --user start web-gateway web
systemctl --user enable --now podman-auto-update.timer
podman exec -it -u agent web claude               # first time: log in
```

Details: [Quick start with Quadlet](https://www.industrial-mathematics.org/agent-sandbox/getting-started/quadlet/).

## Quick start: Docker / Podman Compose

```bash
cd deploy/compose
cp .env.example .env                      # REGISTRY, FLAVOR, WORKSPACE, ports
cp gateway.env.example gateway.env        # mode, allowlist profiles
cp sandbox.env.example sandbox.env        # visible to the agent: no secrets
cp ../../addons/claude-code/claude-code.env.example claude-code.env
touch extra.list                          # your own allowed hosts
docker compose up -d
docker compose exec -u agent agent claude # first time: log in
```

Details: [Quick start with Compose](https://www.industrial-mathematics.org/agent-sandbox/getting-started/compose/).

## Documentation

| | |
|---|---|
| [Getting started](https://www.industrial-mathematics.org/agent-sandbox/getting-started/) | Choosing a deployment, an image and a coding agent |
| [Concepts](https://www.industrial-mathematics.org/agent-sandbox/concepts/) | Images and layers, the gateway, add-ons, what's isolated |
| [Deployment](https://www.industrial-mathematics.org/agent-sandbox/deployment/) | Quadlet, Compose, Tailscale exit node, updates |
| [Add-ons](https://www.industrial-mathematics.org/agent-sandbox/addons/) | claude-code, codex, antigravity, orchestrator, github-app, git-remote, notify, matrix, gpu-local, gpu-remote, slurm, texlive |
| [Reference](https://www.industrial-mathematics.org/agent-sandbox/reference/) | `setup.sh`, `build.sh`, env files, allowlists, paths and volumes |
| [Troubleshooting](https://www.industrial-mathematics.org/agent-sandbox/guides/troubleshooting/) | Common errors and their fixes |

The sources are in [`docs/`](docs/); `zensical serve` previews them locally.

The design is inspired by Anthropic's reference devcontainer (no files copied). Not an
Anthropic, OpenAI or Google product. None of the coding agents is part of the images: the
add-ons download them when a container starts.

## License

The files in this repository are MIT licensed ([LICENSE](LICENSE)). The images contain
third-party software under its own licenses, and the coding agents are downloaded at
runtime under their vendors' terms; see [NOTICE](NOTICE).
