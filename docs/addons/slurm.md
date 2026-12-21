# slurm

*Jobs on an HPC cluster.*

`server/claude-slurm-gateway` lets the sandbox submit Slurm jobs without having a shell
on the cluster. The SSH key is pinned to the gateway in `authorized_keys` (forced
command). Claude can only `sync` a project, `instantiate` its Julia deps, `submit` a
script with capped resources, and `status`/`log`/`cancel` **its own** jobs. Your other
jobs are invisible to it.

- Claude's script is never submitted directly. The gateway writes a wrapper job.
  Resources come only from checked `key=value` options (`#SBATCH` lines are ignored).
  Each job runs on a snapshot of the code (`RUNS_DIR`, default `~/claude-jobs/runs/`),
  so a later `sync` can't change it. The job's results are written there too.
- Limits (time, GPUs, CPUs, memory, partitions, concurrent jobs) live in
  `~/.config/claude-slurm/config` on the cluster, out of Claude's reach.
- **Set `APPTAINER_IMAGE`.** Without it, the job code runs with your account's full
  rights on the compute node (home directory, network, even further `sbatch`).
  With it, the job only sees the project and the depot.

## Setup

The files mentioned below (`server/`, the env example) are in [`addons/slurm/`](https://github.com/industrial-math/agent-sandbox/tree/main/addons/slurm) of the repository.

Paths are for the Quadlet setup with instance name `agent`; for Compose, put the same
files next to `deploy/compose/compose.yaml` (`slurm-ssh/`, `slurm.env`).

1. Key + pinned host key (as the sandbox user):
   ```bash
   d=~/.config/agent-sandbox/agent/slurm-ssh; mkdir -p "$d"
   ssh-keygen -t ed25519 -N "" -C agent-sandbox -f "$d/id_ed25519"
   ssh-keyscan -t ed25519 login.cluster.example.org > "$d/known_hosts"
   ```
2. On the cluster login node: copy `server/` there and run
   `./install-slurm.sh "<contents of id_ed25519.pub>"`, then add the printed line to
   `~/.ssh/authorized_keys`.
3. Enable the add-on: `setup.sh … --addon slurm` or, for an existing instance, `setup.sh add-addon <name> slurm` (Quadlet) or
   `-f ../../addons/slurm/compose.yaml` (Compose). Fill in `slurm.env` (`SLURM_HOST`,
   `SLURM_USER`) and restart. The gateway allowlists `SLURM_HOST` by itself (set
   `SLURM_PRIVATE_IP` too if the login node has a private address). Optionally set
   `SLURM_ENV_PATH` (see [Julia environments](#julia-environments-and-manifests)).

### Runs on scratch

The job snapshots and everything the jobs write go to `RUNS_DIR`. If your home quota is
small, point it at a scratch or work filesystem in `~/.config/claude-slurm/config`, while
the Julia depot, logs and `jobs.tsv` stay in `BASE`:

```bash
RUNS_DIR=/scratch/$USER/claude-runs   # default: $BASE/runs
RUNS_KEEP_DAYS=14                     # snapshots older than this are deleted
```

- Use a directory of its own: the gateway deletes every subdirectory older than
  `RUNS_KEEP_DAYS` in it. It must be visible on the compute nodes (not node-local).
- `RUNS_DIR` may be a symlink. Prefer the setting over symlinking `BASE/runs`.
- After moving `RUNS_DIR` away from `$BASE/runs`, jobs submitted before the change
  are still found (and cleaned up) in `$BASE/runs`. Moving it from one custom path to
  another is not tracked: move the old run dirs over yourself if you still need them.

## Use (inside the sandbox)

```bash
cd /workspace/MyProject.jl
slurm instantiate
slurm run scripts/gpu-test.sh time=30 gpus=1 cpus=8 mem=16
slurm run scripts/gpu-test.sh time=30 gpus=1 gputype=a100   # specific GPU model (GPU_TYPES in config)
slurm status ; slurm log <jobid>
slurm fetch <jobid>                  # *.jld2 from the job's run folder -> data/<jobid>/
```

### Julia environments and manifests

Jobs run offline (`JULIA_PKG_OFFLINE=true`), so the packages must already be in the
gateway's depot: run `slurm instantiate` first, then `slurm run`/`submit`.

A project has its root environment (`./Project.toml`) and any number of extra ones in
folders named `env_<name>`. These live at the project root by default. To keep the root
tidy, put them into a folder and set `SLURM_ENV_PATH` in `slurm.env` (a path relative to
the project root, default `.`):

```bash
SLURM_ENV_PATH=envs      # envs/env_cuda/Project.toml, envs/env_plots/Project.toml, ...
```

- `slurm instantiate` sets up the root environment plus every `env_*` with a
  `Project.toml` in that folder. `slurm instantiate env_cuda .` takes names relative to
  the folder (`env_cuda`, not `envs/env_cuda`); `.` is always the root environment.
- A job script picks its environment by path, e.g.
  `julia --project=envs/env_cuda scripts/run.jl`.
- The value must be a folder inside the project: parts of `[A-Za-z0-9._-]` separated by
  `/`, no `.` or `..` parts, not starting with `-` or `/`. `slurm` rejects anything else
  before contacting the cluster. The gateway checks it again and never follows a
  symlink in the path or in an environment folder.
- With the default, `slurm` sends exactly the same requests as before. Otherwise it
  sends `instantiate <project> envpath=<path> [names...]`, which needs a gateway from
  the same release (`slurm info` shows `Features: ... envpath`); an older one rejects it
  (`'envpath=envs' is not . or env_<name>`) and `slurm` points to the reinstall.

`slurm sync` uploads the git-tracked and untracked files plus the manifests
(`Manifest.toml`, `Manifest-v*.toml`, `JuliaManifest.toml`) of `.`, `env_*` (in
`SLURM_ENV_PATH`), `test` and `docs` if they exist locally, even when `.gitignore`
excludes them. Package repos usually
have no manifest, so `instantiate` resolves one on the cluster and writes it into the
gateway's copy of the project. Each sync replaces that copy, and the gateway carries
those manifests over into the new upload, for every folder with a `Project.toml` (at any
depth, so `envs/env_x` too), when:

- the upload has no manifest of its own in that folder (an uploaded manifest always
  wins), and
- the folder's `Project.toml` is byte-identical to the old one. A changed `Project.toml`
  makes the manifest stale: it is dropped (`slurm sync` says so), and the next
  `slurm instantiate` resolves again.

`slurm sync` lists what it kept (`kept manifests: Manifest.toml env_a/Manifest.toml`).
Only regular files are copied, never through symlinks (in the folder or on the way to it). Each job's snapshot is a copy of
the project at submit time, manifests included.

### Script arguments

Everything after `--` goes to the script as its arguments, verbatim: spaces, quotes,
`$`, `*`, empty strings and newlines included. Quote them as usual in your shell:

```bash
slurm run scripts/sweep.sh time=30 -- --label "run 2" --expr 'f(x) = x^2' ""
```

The gateway reads a single command line of simple tokens (`[A-Za-z0-9._/=:,+@-]`), so
`slurm` sends each argument outside that set (and empty ones, and ones starting with
`b64:`) as `b64:<base64url without padding>`, adding the option `argenc=b64`. The
gateway decodes them and writes them into the job only quoted (`printf %q`), never
evaluated. Plain arguments are sent unchanged. An argument can't contain a NUL byte,
and all arguments together are limited to about 64 KB; pass larger input as a file in
the project.

!!! warning "Reinstall the gateway after updating"
    Quoted arguments need the gateway from the same release (`slurm info` shows
    `Features: argenc=b64`). Copy the new `server/` to the login node and run
    `./install-slurm.sh "<contents of id_ed25519.pub>"` again: it replaces
    `~/.local/bin/claude-slurm-gateway` and keeps your config. An older gateway still
    accepts plain arguments; with quoted ones it fails with
    `unknown option 'argenc=b64'`, and `slurm` points to the reinstall.

    Gateways before the manifest fix lose the manifests `instantiate` wrote at the next
    sync, so `slurm run` right after `slurm instantiate` fails offline with "Package X is
    required but does not seem to be installed". Reinstalling fixes that; `slurm sync`
    then reports `kept manifests: ...`.

    `SLURM_ENV_PATH` (anything but `.`) also needs the current gateway: an older one
    rejects `envpath=` and doesn't keep the manifests below `envs/env_*` across syncs.

`example-project-CLAUDE.md` is a project `CLAUDE.md` for a "run simulations and check
results" workspace that decides between local runs and the cluster.
