#!/usr/bin/env bash
# Tests of the slurm add-on's cluster side (addons/slurm/server/claude-slurm-gateway),
# driven through the real client (addons/slurm/bin/slurm) with a stand-in `ssh` that
# runs the gateway locally, as the forced command would. Stand-ins for sbatch, squeue,
# sacct and apptainer; the generated job script is then run to check which arguments
# the user's script receives. Needs bash, git, tar, base64; no cluster.
#
#   tests/slurm-gateway.sh [PATH_TO_GATEWAY] [PATH_TO_SLURM]
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
G=${1:-$HERE/../addons/slurm/server/claude-slurm-gateway}
S=${2:-$HERE/../addons/slurm/bin/slurm}
G=$(cd "$(dirname "$G")" && pwd)/$(basename "$G")
S=$(cd "$(dirname "$S")" && pwd)/$(basename "$S")
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home"

# ssh: the remote command follows user@host; ssh joins it with spaces, the gateway
# gets it in SSH_ORIGINAL_COMMAND (stdin passed through for sync).
cat > "$TMP/bin/ssh" <<'SSH'
#!/usr/bin/env bash
while [ $# -gt 0 ] && [[ "$1" != *@* ]]; do shift; done
shift
echo "$*" >> "$STUB_DIR/ssh.log"
SSH_ORIGINAL_COMMAND="$*" exec "$GATEWAY"
SSH
# sbatch: records the submitted job script (last argument), answers with a job id
cat > "$TMP/bin/sbatch" <<'SB'
#!/usr/bin/env bash
for a; do :; done
echo "$a" > "$STUB_DIR/wrapper"
echo "4242"
SB
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/squeue"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/sacct"
# apptainer exec [opts] --bind RUN:/work ... --pwd /work IMAGE CMD...: runs CMD in RUN,
# with /work/<script> mapped to RUN/<script> (enough to see the arguments)
cat > "$TMP/bin/apptainer" <<'AP'
#!/usr/bin/env bash
shift   # exec
work=
while [ $# -gt 0 ]; do
    case "$1" in
        --bind) [[ "$2" == *:/work ]] && work=${2%:/work}; shift 2 ;;
        --pwd)  shift 3; break ;;   # --pwd /work IMAGE
        *)      shift ;;
    esac
done
cd "$work" || exit 1
cmd=()
for a; do [[ "$a" == /work/* ]] && a=$work/${a#/work/}; cmd+=("$a"); done
echo apptainer >> "$STUB_DIR/apptainer.log"
exec "${cmd[@]}"
AP
chmod +x "$TMP/bin/"*
export PATH=$TMP/bin:$PATH STUB_DIR=$TMP GATEWAY=$G HOME=$TMP/home USER=tester
export SLURM_HOST=cluster.test SLURM_USER=tester SLURM_SSH_DIR=$TMP/keys SLURM_PROJECT=proj
export CLAUDE_SLURM_CONFIG=$TMP/config

fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1${2:+: $2}"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "expected '$3', got '$2'"; fi; }
contains() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else fail "$1" "no '$3' in: $2"; fi; }

# The project: job.sh writes each argument NUL-terminated to args.bin in its cwd
P=$TMP/proj
mkdir -p "$P"
git -C "$P" init -q
cat > "$P/job.sh" <<'JOB'
for a in "$@"; do printf '%s\0' "$a"; done > args.bin
JOB
export SLURM_WORKSPACE=$P

PWN=$TMP/pwned
ARGS=('a b' "it's" '"q"' '$HOME' "\$(touch $PWN)" '`touch '"$PWN"'`' '*' '' $'line1\nline2' $'trail\n'
      'b64:literal' plain-1.0 'x;y|z&' $'tab\there' 'ümlaut')

# config MODE: writes the gateway config (BASE in TMP), resets state
config() {
    rm -rf "$TMP/base" "$TMP/wrapper" "$TMP/apptainer.log" "$TMP/ssh.log"
    { echo "BASE=$TMP/base"
      [ "$1" = apptainer ] && { echo "APPTAINER_IMAGE=$TMP/fake.sif"; echo "APPTAINER_FLAGS="; }
    } > "$CLAUDE_SLURM_CONFIG"
}
# run_job: runs the generated job script like Slurm would; RUN = its run dir
run_job() {
    local w; w=$(cat "$TMP/wrapper" 2>/dev/null) || { RUN=; return 1; }
    RUN=$(ls -d "$TMP/base/runs/$SLURM_PROJECT"-* | tail -n 1)
    rm -f "$RUN/args.bin"
    (cd "$TMP" && SLURM_JOB_ID=4242 bash "$w")
}
# got_args: the arguments job.sh received, one check per argument
check_args() {
    local mode=$1 got=() i
    [ -f "$RUN/args.bin" ] || { fail "$mode: job.sh ran" "no args.bin"; return; }
    while IFS= read -r -d '' a; do got+=("$a"); done < "$RUN/args.bin"
    check "$mode: number of arguments" "${#got[@]}" "${#ARGS[@]}"
    for i in "${!ARGS[@]}"; do
        check "$mode: argument $i $(printf %q "${ARGS[$i]}") verbatim" "$(printf %q "${got[$i]-<missing>}")" "$(printf %q "${ARGS[$i]}")"
    done
}

for mode in plain apptainer; do
    config "$mode"
    rm -f "$PWN"
    OUT=$("$S" run job.sh time=5 -- "${ARGS[@]}" 2>&1); RC=$?
    check "$mode: slurm run exit 0" "$RC" 0
    contains "$mode: submitted" "$OUT" "Submitted job 4242"
    contains "$mode: argenc=b64 on the wire" "$(cat "$TMP/ssh.log")" "submit proj job.sh time=5 argenc=b64 -- b64:"
    run_job; check "$mode: job script exit 0" "$?" 0
    check_args "$mode"
    if [ -e "$PWN" ]; then fail "$mode: no command substitution ran"; else ok "$mode: no command substitution ran"; fi
    if [ "$mode" = apptainer ]; then
        check "$mode: job ran through apptainer" "$(cat "$TMP/apptainer.log" 2>/dev/null)" apptainer
    fi
    # only plain arguments: no argenc, unchanged command line (works with old gateways)
    config "$mode"
    OUT=$("$S" run job.sh -- a plain-1.0 x=y 2>&1); RC=$?
    check "$mode: plain args: exit 0" "$RC" 0
    check "$mode: plain args: command line unchanged" "$(tail -n 1 "$TMP/ssh.log")" "submit proj job.sh -- a plain-1.0 x=y"
    run_job
    check "$mode: plain args arrive" "$(tr '\0' ' ' < "$RUN/args.bin")" "a plain-1.0 x=y "
done

# --- gateway directly: decoding rules
config plain
"$S" sync >/dev/null 2>&1
gwd() { OUT=$(SSH_ORIGINAL_COMMAND="$*" "$G" 2>&1); RC=$?; }
b64() { printf '%s' "$1" | base64 -w0 | tr '/+' '_-' | tr -d '='; }

gwd submit proj job.sh -- b64:YSBi
check "without argenc=b64: exit 0" "$RC" 0
run_job
check "without argenc=b64: b64: token stays literal" "$(tr '\0' ' ' < "$RUN/args.bin")" "b64:YSBi "

for bad in 'b64:YSBi=' 'b64:Y' 'b64:YR' 'b64:YSBiZ' 'b64:YQ=='; do
    rm -f "$TMP/wrapper"
    gwd submit proj job.sh argenc=b64 -- "$bad"
    check "invalid $bad: rejected" "$RC" 2
    contains "invalid $bad: message" "$OUT" "invalid b64: argument"
    [ -f "$TMP/wrapper" ] && fail "invalid $bad: nothing submitted" || ok "invalid $bad: nothing submitted"
done
gwd submit proj job.sh argenc=b64 -- "b64:$(printf 'a\0b' | base64 -w0 | tr -d '=')"
check "NUL byte: rejected" "$RC" 2
contains "NUL byte: message" "$OUT" "NUL byte"
gwd submit proj job.sh argenc=b64 b64:dGltZT0x -- x
check "b64: before --: rejected as unknown option" "$RC" 2
gwd submit proj job.sh argenc=hex -- x
check "argenc=hex: rejected" "$RC" 2
gwd submit proj job.sh argenc=b64 -- "b64:$(b64 'a b')" "b64:$(b64 '')" plain
check "argenc=b64 with mixed args: exit 0" "$RC" 0
run_job
check "argenc=b64 with mixed args: decoded" "$(tr '\0' '|' < "$RUN/args.bin")" "a b||plain|"
gwd info
contains "info advertises argenc=b64" "$OUT" "Features: argenc=b64"

# --- Manifests written by `instantiate` survive the next `sync`
# The project has no Manifest locally (gitignored, as in package repos); `instantiate`
# on the cluster writes one (stub julia, plain mode); `run` syncs again and the job
# (offline) needs it in its snapshot.
cat > "$TMP/bin/julia-stub" <<'JL'
#!/usr/bin/env bash
# julia --project=. -e CODE [env...]: writes <env>/Manifest.toml like Pkg.instantiate,
# env_* relative to $CLAUDE_SLURM_ENV_PATH (default .), . = the project root
while [ $# -gt 0 ] && [ "$1" != -e ]; do shift; done; shift 2
ep=${CLAUDE_SLURM_ENV_PATH:-.}
echo "ep=${CLAUDE_SLURM_ENV_PATH-<unset>} args=$*" >> "$STUB_DIR/julia.log"
envs=()
for e; do if [ "$e" = . ] || [ "$ep" = . ]; then envs+=("$e"); else envs+=("$ep/$e"); fi; done
if [ $# -eq 0 ]; then
    [ -f Project.toml ] && envs+=(.)
    for d in "$ep"/env_*; do [ -f "$d/Project.toml" ] && envs+=("${d#./}"); done
fi
for e in "${envs[@]}"; do
    echo "# resolved by stub for $e" > "$e/Manifest.toml"
    [ "$e" = . ] && [ -f test/Project.toml ] && echo "# resolved by stub for test" > test/Manifest.toml
done
echo "==== ok: ${envs[*]}"
JL
chmod +x "$TMP/bin/julia-stub"
M=$TMP/mproj
mkdir -p "$M/env_a" "$M/test" "$M/docs"
git -C "$M" init -q
printf 'Manifest.toml\n' > "$M/.gitignore"
printf 'name = "M"\n[deps]\nA = "1"\n' > "$M/Project.toml"
printf '[deps]\nB = "1"\n' > "$M/env_a/Project.toml"
printf '[deps]\nT = "1"\n' > "$M/test/Project.toml"
printf '[deps]\nD = "1"\n' > "$M/docs/Project.toml"
printf 'ls -R > files.txt\n' > "$M/job.sh"
export SLURM_WORKSPACE=$M
mconfig() { config plain; echo "JULIA=$TMP/bin/julia-stub" >> "$CLAUDE_SLURM_CONFIG"; }
PD=$TMP/base/projects/proj
has() {   # has NAME FILE CONTENT-SUBSTRING
    if [ -f "$2" ] && [ ! -L "$2" ] && grep -q -- "$3" "$2"; then ok "$1"; else fail "$1" "$2: $(cat "$2" 2>&1)"; fi
}
hasnt() { if [ -e "$2" ] || [ -L "$2" ]; then fail "$1" "$2 exists"; else ok "$1"; fi; }

mconfig
OUT=$("$S" sync 2>&1); RC=$?
check "manifest: first sync (no old project dir): exit 0" "$RC" 0
hasnt "manifest: first sync: no manifest" "$PD/Manifest.toml"
OUT=$("$S" instantiate 2>&1); RC=$?
check "manifest: instantiate exit 0" "$RC" 0
has "manifest: instantiate wrote the root manifest" "$PD/Manifest.toml" "stub for ."
OUT=$("$S" run job.sh time=5 2>&1); RC=$?
check "manifest: run exit 0" "$RC" 0
contains "manifest: sync says which manifests were kept" "$OUT" "kept manifests: Manifest.toml env_a/Manifest.toml test/Manifest.toml"
run_job; check "manifest: job exit 0" "$?" 0
has "manifest: run snapshot has the root manifest" "$RUN/Manifest.toml" "stub for ."
has "manifest: run snapshot has env_a's manifest" "$RUN/env_a/Manifest.toml" "stub for env_a"
has "manifest: run snapshot has test's manifest" "$RUN/test/Manifest.toml" "stub for test"
hasnt "manifest: none appears where instantiate wrote none (docs)" "$RUN/docs/Manifest.toml"

# Project.toml changed: its manifest is stale and dropped; the others stay
printf 'name = "M"\n[deps]\nA = "1"\nC = "2"\n' > "$M/Project.toml"
OUT=$("$S" sync 2>&1); RC=$?
check "manifest: changed Project.toml: sync exit 0" "$RC" 0
hasnt "manifest: changed Project.toml: root manifest dropped" "$PD/Manifest.toml"
has "manifest: changed Project.toml: env_a manifest kept" "$PD/env_a/Manifest.toml" "stub for env_a"
contains "manifest: changed Project.toml: says so" "$OUT" "Project.toml changed"
# ... and stays dropped on the next sync (no resurrection from an older copy)
"$S" sync >/dev/null 2>&1
hasnt "manifest: changed Project.toml: still dropped after another sync" "$PD/Manifest.toml"
"$S" instantiate >/dev/null 2>&1
has "manifest: re-instantiate writes it again" "$PD/Manifest.toml" "stub for ."

# A manifest the client uploads wins (even when Project.toml is unchanged)
printf '# from the client\n' > "$M/env_a/Manifest.toml"
OUT=$("$S" sync 2>&1); RC=$?
check "manifest: client manifest: sync exit 0" "$RC" 0
has "manifest: client manifest wins" "$PD/env_a/Manifest.toml" "from the client"
has "manifest: root manifest still kept" "$PD/Manifest.toml" "stub for ."
rm -f "$M/env_a/Manifest.toml"
# a versioned client manifest also counts: nothing carried over next to it
printf '# versioned from the client\n' > "$M/Manifest-v1.11.toml"
"$S" sync >/dev/null 2>&1
has "manifest: versioned client manifest uploaded" "$PD/Manifest-v1.11.toml" "versioned from the client"
hasnt "manifest: versioned client manifest: old Manifest.toml not mixed in" "$PD/Manifest.toml"
rm -f "$M/Manifest-v1.11.toml"

# env dir removed from the project: nothing carried into a recreated empty dir
mconfig; "$S" instantiate >/dev/null 2>&1
mv "$M/env_a" "$M/env_b"
"$S" sync >/dev/null 2>&1
hasnt "manifest: renamed env dir: old manifest not carried" "$PD/env_b/Manifest.toml"
hasnt "manifest: renamed env dir: old dir gone" "$PD/env_a"
mv "$M/env_b" "$M/env_a"

# Symlinks are never followed or copied: an old Manifest.toml that is a symlink, and an
# env dir that is a symlink, are not carried over
mconfig; "$S" instantiate >/dev/null 2>&1
rm -f "$PD/Manifest.toml"; ln -s "$TMP/secret" "$PD/Manifest.toml"; echo secret > "$TMP/secret"
mkdir -p "$TMP/elsewhere"; echo outside > "$TMP/elsewhere/Manifest.toml"; cp "$M/env_a/Project.toml" "$TMP/elsewhere/"
rm -rf "$PD/env_a"; ln -s "$TMP/elsewhere" "$PD/env_a"
OUT=$("$S" sync 2>&1); RC=$?
check "manifest: symlinks: sync exit 0" "$RC" 0
hasnt "manifest: symlinked old manifest not carried" "$PD/Manifest.toml"
hasnt "manifest: manifest behind a symlinked old dir not carried" "$PD/env_a/Manifest.toml"
has "manifest: test manifest still kept" "$PD/test/Manifest.toml" "stub for test"

# --- SLURM_ENV_PATH: env_* folders in envs/ (instantiate envpath=envs)
cp "$TMP/bin/julia-stub" "$TMP/bin/julia"   # apptainer mode runs `julia` inside the image
E=$TMP/eproj
mkdir -p "$E/envs/env_a" "$E/envs/env_b" "$E/env_c" "$E/test"
git -C "$E" init -q
printf 'Manifest.toml\n' > "$E/.gitignore"
printf 'name = "E"\n[deps]\nA = "1"\n' > "$E/Project.toml"
printf '[deps]\nB = "1"\n' > "$E/envs/env_a/Project.toml"
printf '[deps]\nC = "1"\n' > "$E/envs/env_b/Project.toml"
printf '[deps]\nD = "1"\n' > "$E/env_c/Project.toml"
printf '[deps]\nT = "1"\n' > "$E/test/Project.toml"
printf 'ls -R > files.txt\n' > "$E/job.sh"
export SLURM_WORKSPACE=$E SLURM_PROJECT=eproj
PE=$TMP/base/projects/eproj
econfig() {   # MODE
    config "$1"; rm -f "$TMP/julia.log"
    [ "$1" = plain ] && echo "JULIA=$TMP/bin/julia-stub" >> "$CLAUDE_SLURM_CONFIG"
    return 0
}
manifests() { (cd "$PE" && find . -name Manifest.toml | sed 's|^\./||' | LC_ALL=C sort | paste -sd' ' -); }
for mode in plain apptainer; do
    econfig "$mode"
    OUT=$(SLURM_ENV_PATH=envs "$S" instantiate 2>&1); RC=$?
    check "envpath $mode: default instantiate exit 0" "$RC" 0
    check "envpath $mode: envpath=envs on the wire" "$(tail -n 1 "$TMP/ssh.log")" "instantiate eproj envpath=envs"
    check "envpath $mode: julia gets the path, no names" "$(cat "$TMP/julia.log" 2>/dev/null)" "ep=envs args="
    contains "envpath $mode: root + envs/env_* discovered" "$OUT" "==== ok: . envs/env_a envs/env_b"
    check "envpath $mode: manifests written" "$(manifests)" \
        "Manifest.toml envs/env_a/Manifest.toml envs/env_b/Manifest.toml test/Manifest.toml"
    if [ "$mode" = apptainer ]; then
        contains "envpath $mode: ran through apptainer" "$(cat "$TMP/apptainer.log" 2>/dev/null)" apptainer
    fi
    econfig "$mode"
    OUT=$(SLURM_ENV_PATH=envs "$S" instantiate env_b . 2>&1); RC=$?
    check "envpath $mode: explicit names exit 0" "$RC" 0
    check "envpath $mode: explicit names relative to the path" "$(cat "$TMP/julia.log" 2>/dev/null)" "ep=envs args=env_b ."
    check "envpath $mode: only those instantiated" "$(manifests)" "Manifest.toml envs/env_b/Manifest.toml test/Manifest.toml"
    econfig "$mode"
    OUT=$("$S" instantiate env_c 2>&1); RC=$?
    check "envpath $mode: default path: exit 0" "$RC" 0
    check "envpath $mode: default path: request unchanged" "$(tail -n 1 "$TMP/ssh.log")" "instantiate eproj env_c"
    check "envpath $mode: default path: env_c at the root" "$(manifests)" "env_c/Manifest.toml"
done

# manifests under envs/ survive the next sync, and reach the job
econfig plain
SLURM_ENV_PATH=envs "$S" instantiate >/dev/null 2>&1
OUT=$(SLURM_ENV_PATH=envs "$S" run job.sh time=5 2>&1); RC=$?
check "envpath: run exit 0" "$RC" 0
contains "envpath: sync keeps the manifests under envs/" "$OUT" \
    "kept manifests: Manifest.toml envs/env_a/Manifest.toml envs/env_b/Manifest.toml test/Manifest.toml"
run_job; check "envpath: job exit 0" "$?" 0
has "envpath: run snapshot has envs/env_a's manifest" "$RUN/envs/env_a/Manifest.toml" "stub for envs/env_a"
printf '[deps]\nB = "1"\nX = "2"\n' > "$E/envs/env_a/Project.toml"
OUT=$("$S" sync 2>&1)
contains "envpath: changed envs/env_a/Project.toml: dropped" "$OUT" "dropped envs/env_a/Manifest.toml"
hasnt "envpath: changed envs/env_a/Project.toml: manifest gone" "$PE/envs/env_a/Manifest.toml"
has "envpath: envs/env_b manifest kept" "$PE/envs/env_b/Manifest.toml" "stub for envs/env_b"
printf '[deps]\nB = "1"\n' > "$E/envs/env_a/Project.toml"
# a symlinked folder on the way in the old copy: nothing carried through it
SLURM_ENV_PATH=envs "$S" instantiate >/dev/null 2>&1
mkdir -p "$TMP/outside/env_a"; cp "$E/envs/env_a/Project.toml" "$TMP/outside/env_a/"
echo outside > "$TMP/outside/env_a/Manifest.toml"
rm -rf "$PE/envs"; ln -s "$TMP/outside" "$PE/envs"
OUT=$("$S" sync 2>&1); RC=$?
check "envpath: symlinked old envs/: sync exit 0" "$RC" 0
hasnt "envpath: symlinked old envs/: nothing carried" "$PE/envs/env_a/Manifest.toml"

# gateway directly: envpath= validation and symlinks
econfig plain
"$S" sync >/dev/null 2>&1
for bad in /abs ../x envs/.. envs/../envs a//b ./envs envs/. -x envs/-x '' .. ; do
    rm -f "$TMP/julia.log"
    gwd instantiate eproj "envpath=$bad"
    check "envpath '$bad': rejected" "$RC" 2
    contains "envpath '$bad': message" "$OUT" "invalid envpath"
    [ -f "$TMP/julia.log" ] && fail "envpath '$bad': julia not run" || ok "envpath '$bad': julia not run"
done
gwd instantiate eproj env_a envpath=envs
check "envpath after a name: rejected" "$RC" 2
gwd instantiate eproj envpath=envs envpath=envs
check "envpath twice: rejected" "$RC" 2
gwd instantiate eproj envpath=envs envs/env_a
check "name with the path: rejected" "$RC" 2
contains "name with the path: message names the path" "$OUT" "relative to envs"
gwd instantiate eproj envpath=envs env_zz
check "missing env: rejected" "$RC" 2
contains "missing env: message names the path" "$OUT" "envs/env_zz"
gwd instantiate eproj envpath=nope
check "missing envpath folder: root only, exit 0" "$RC" 0
contains "missing envpath folder: root instantiated" "$OUT" "==== ok: ."
gwd instantiate eproj envpath=. env_c
check "envpath=. is the default" "$RC" 0
check "envpath=. : julia gets ." "$(tail -n 1 "$TMP/julia.log")" "ep=. args=env_c"
gwd info
contains "info advertises envpath" "$OUT" "envpath"
# symlinks: the path itself, a part of it, or an env folder pointing outside
rm -f "$TMP/julia.log"
ln -s "$TMP/outside" "$PE/out"
gwd instantiate eproj envpath=out
check "symlinked envpath (outside): rejected" "$RC" 2
contains "symlinked envpath: message" "$OUT" "symlink"
ln -s envs "$PE/inside"
gwd instantiate eproj envpath=inside
check "symlinked envpath (inside): rejected" "$RC" 2
mkdir -p "$PE/sub"; ln -s "$TMP/outside" "$PE/sub/deep"
gwd instantiate eproj envpath=sub/deep
check "symlinked envpath part: rejected" "$RC" 2
ln -s "$TMP/outside/env_a" "$PE/envs/env_x"
gwd instantiate eproj envpath=envs env_x
check "env folder symlinked outside: rejected" "$RC" 2
ln -s "$TMP/outside/env_a" "$PE/env_y"
gwd instantiate eproj env_y
check "root env folder symlinked outside: rejected" "$RC" 2
[ -f "$TMP/julia.log" ] && fail "symlinks: julia never ran" "$(cat "$TMP/julia.log")" || ok "symlinks: julia never ran"
check "symlinks: outside manifest untouched" "$(cat "$TMP/outside/env_a/Manifest.toml")" outside
export SLURM_PROJECT=proj

echo
if [ "$fails" -eq 0 ]; then echo "all slurm gateway tests passed"; else echo "$fails slurm gateway test(s) failed"; fi
[ "$fails" -eq 0 ]
