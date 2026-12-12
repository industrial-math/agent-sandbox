## Antigravity CLI

Google's Antigravity CLI (`agy`, Gemini models) is installed and updated by the
container at start (root-owned); don't try to install or update it, and don't run
`agy update`. Its login, settings, rules and conversations live in `~/.gemini`, which
persists. `~/.gemini/AGENTS.md` links to these notes. Only Google's Antigravity,
Gemini and sign-in hosts are allowlisted for it, not general Google Cloud APIs.
