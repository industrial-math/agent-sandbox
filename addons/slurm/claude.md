## HPC cluster (`slurm`)

You can submit jobs to an HPC cluster through a restricted gateway (no shell there).
Run these inside the project folder:

```bash
slurm info                          # current limits: check before submitting
slurm instantiate                   # install Julia deps on the cluster: first, and after Project.toml changes
slurm run hpc/job.sh time=60 gpus=1 cpus=8 mem=16 -- <args>   # sync code + submit (after instantiate)
slurm status                        # your jobs
slurm log <jobid> 200               # last 200 lines of a job's output
slurm fetch <jobid>                 # copy the job's *.jld2 files to data/<jobid>/
slurm cancel <jobid>
```

Script arguments after `--` reach the script verbatim; quote them as usual
(`-- --label "run 2" 'f(x)=x^2' ""`). Arguments are limited to about 64 KB in total: pass
larger input as a file in the project. If `slurm` says the gateway must be reinstalled
(`unknown option 'argenc=b64'`), tell the user and meanwhile use only plain arguments
(`[A-Za-z0-9._/=:,+@-]`).

Julia environments: the root `Project.toml` plus folders `env_<name>/`, which are at the
project root unless `SLURM_ENV_PATH` (e.g. `envs`) puts them in a subfolder; check with
`echo "${SLURM_ENV_PATH:-.}"`. `slurm instantiate env_x .` takes names relative to that
folder (`.` is the root environment); a job script selects one by path, e.g.
`julia --project=envs/env_x scripts/run.jl`. If `slurm` says the gateway must be
reinstalled because of `envpath=`, tell the user.

Resources are set only through `time=` (minutes), `gpus=`, `gputype=`, `cpus=`, `mem=`
(GB), `partition=`; `#SBATCH` lines are ignored. Jobs run offline: install everything with
`slurm instantiate` first, then `slurm run`. Later syncs keep the cluster's manifests as
long as a Project.toml stays the same; after changing one (adding a package, say), run
`slurm instantiate` again before the next `slurm run`. If a job still fails with
"Package X is required but does not seem to be installed" and `slurm sync` doesn't print
`kept manifests`, the gateway is too old: tell the user it must be reinstalled. Respect
the limits from `slurm info`, and wait at least a minute between status checks. If a
command fails with a missing configuration or SSH error, report it instead of trying to
fix it.
