# slurm

Jobs on an HPC cluster.

The documentation for this add-on (setup, settings, use, troubleshooting) is on the docs
site: [slurm](https://www.industrial-mathematics.org/agent-sandbox/addons/slurm/) (source:
[docs/addons/slurm.md](../../docs/addons/slurm.md)).

After updating the add-on, reinstall the gateway on the cluster (`server/install-slurm.sh`,
it keeps the config): script arguments with spaces or quotes, and `SLURM_ENV_PATH` (env_*
folders in a subfolder such as `envs/`), need the current gateway.
