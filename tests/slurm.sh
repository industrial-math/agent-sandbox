#!/usr/bin/env bash
# Tests of the slurm add-on's client (addons/slurm/bin/slurm) with a stand-in `ssh`
# on PATH that records the gateway command and the uploaded archive. Needs bash, git
# and tar; no containers, no cluster.
#
#   tests/slurm.sh [PATH_TO_SLURM]     (default: addons/slurm/bin/slurm)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
S=${1:-$HERE/../addons/slurm/bin/slurm}
S=$(cd "$(dirname "$S")" && pwd)/$(basename "$S")
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Stand-in ssh: the remote command follows the user@host argument. `sync` reads the
# archive from stdin; everything is logged to $TMP/ssh.log.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/ssh" <<'SSH'
#!/usr/bin/env bash
while [ $# -gt 0 ] && [[ "$1" != *@* ]]; do shift; done
shift
echo "$*" >> "$STUB_DIR/ssh.log"
if [ "${1:-}" = sync ]; then cat > "$STUB_DIR/upload.tgz"; fi
exit 0
SSH
chmod +x "$TMP/bin/ssh"
export PATH=$TMP/bin:$PATH STUB_DIR=$TMP
export SLURM_HOST=cluster.test SLURM_USER=tester SLURM_SSH_DIR=$TMP/keys SLURM_PROJECT=proj

fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1${2:+: $2}"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "expected '$3', got '$2'"; fi; }
has()   { if grep -qx -- "$3" <<< "$2"; then ok "$1"; else fail "$1" "no '$3' in: $(tr '\n' ' ' <<< "$2")"; fi; }
contains() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else fail "$1" "no '$3' in: $2"; fi; }
hasnt() { if grep -qx -- "$3" <<< "$2"; then fail "$1" "unexpected '$3'"; else ok "$1"; fi; }
git_() { git -c user.name=test -c user.email=test@test -c commit.gpgsign=false "$@"; }

# new_repo NAME: a git project with Julia environments in . and docs/
new_repo() {
    P=$TMP/$1
    mkdir -p "$P/docs" "$P/src"
    git -C "$P" init -q
    printf 'Manifest.toml\nLocalPreferences.toml\n' > "$P/.gitignore"   # as often in practice
    echo 'name = "Proj"' > "$P/Project.toml"
    echo '[deps]' > "$P/docs/Project.toml"
    echo 'x = 1' > "$P/src/main.jl"
    export SLURM_WORKSPACE=$P
}
# run_slurm ARGS...: runs the client, sets RC, OUT (stdout+stderr), FILES (archive)
run_slurm() {
    rm -f "$TMP/ssh.log" "$TMP/upload.tgz"
    OUT=$("$S" "$@" 2>&1); RC=$?
    FILES=$( [ -f "$TMP/upload.tgz" ] && tar -tzf "$TMP/upload.tgz" | sort)
    CALLS=$( [ -f "$TMP/ssh.log" ] && cat "$TMP/ssh.log")
}

# --- docs/ (the last environment) without Manifest or LocalPreferences: the
#     inner loop's last test fails, which used to make `slurm sync` exit 1 silently
new_repo a
echo m > "$P/Manifest.toml"
echo p > "$P/LocalPreferences.toml"
run_slurm sync
check "sync: docs/ without env files: exit 0" "$RC" 0
check "sync: no output" "$OUT" ""
has   "sync: root Manifest uploaded although ignored" "$FILES" Manifest.toml
has   "sync: root LocalPreferences uploaded"          "$FILES" LocalPreferences.toml
has   "sync: docs/Project.toml uploaded"              "$FILES" docs/Project.toml
has   "sync: tracked/untracked source uploaded"       "$FILES" src/main.jl
check "sync: gateway call" "$CALLS" "sync proj"

run_slurm instantiate env_a
check "instantiate: exit 0" "$RC" 0
check "instantiate: syncs, then instantiates" "$CALLS" "sync proj
instantiate proj env_a"

run_slurm run job.sh time=5
check "run: exit 0" "$RC" 0
check "run: syncs, then submits" "$CALLS" "sync proj
submit proj job.sh time=5"

# --- every combination of Manifest/LocalPreferences in . and docs/
for combo in 0000 0001 0010 0011 0100 0101 0110 0111 1000 1001 1010 1011 1100 1101 1110 1111; do
    new_repo "c$combo"
    [ "${combo:0:1}" = 1 ] && echo m > "$P/Manifest.toml"
    [ "${combo:1:1}" = 1 ] && echo p > "$P/LocalPreferences.toml"
    [ "${combo:2:1}" = 1 ] && echo m > "$P/docs/Manifest.toml"
    [ "${combo:3:1}" = 1 ] && echo p > "$P/docs/LocalPreferences.toml"
    run_slurm run job.sh
    expect="sync proj
submit proj job.sh"
    check "run with env files $combo (./M ./LP docs/M docs/LP): exit 0" "$RC" 0
    check "run with env files $combo: syncs and submits" "$CALLS" "$expect"
    n=$(grep -cE '(^|/)(Manifest|LocalPreferences)\.toml$' <<< "$FILES")
    check "run with env files $combo: uploads exactly the present ones" "$n" \
        "$(( ${combo:0:1} + ${combo:1:1} + ${combo:2:1} + ${combo:3:1} ))"
done

# --- a tracked file deleted in the work tree, sorted last: the filter loop's last
#     test fails, which must not fail the sync either
new_repo deleted
echo m > "$P/docs/Manifest.toml"; echo p > "$P/docs/LocalPreferences.toml"   # isolate this case
echo z > "$P/zz_last.jl"
git_ -C "$P" add -A && git_ -C "$P" commit -qm init
rm "$P/zz_last.jl"
run_slurm sync
check "sync: deleted tracked file last: exit 0" "$RC" 0
hasnt "sync: deleted file not uploaded" "$FILES" zz_last.jl
has   "sync: other files still uploaded" "$FILES" src/main.jl

# --- results fetched back (data/<jobid>/) are never uploaded
new_repo data
mkdir -p "$P/data/123"
echo r > "$P/data/123/out.jld2"
run_slurm sync
check "sync: with data/<jobid>/: exit 0" "$RC" 0
hasnt "sync: data/<jobid>/ not uploaded" "$FILES" data/123/out.jld2

# --- script arguments: plain ones unchanged, others as b64:<base64url> after argenc=b64
new_repo args
b64url() { printf '%s' "$1" | base64 -w0 | tr '/+' '_-' | tr -d '='; }
run_slurm submit job.sh time=5 -- a plain-1.0 x=y,z:1+2@h/p
check "submit: plain args: exit 0" "$RC" 0
check "submit: plain args sent unchanged, no argenc" "$CALLS" "submit proj job.sh time=5 -- a plain-1.0 x=y,z:1+2@h/p"
run_slurm submit job.sh time=5 -- a 'a b' '' "it's" $'x\ny' b64:lit '$HOME' $'\xfb\xff'
check "submit: quoted args: exit 0" "$RC" 0
check "submit: quoted args encoded, argenc=b64 before --" "$CALLS" \
    "submit proj job.sh time=5 argenc=b64 -- a b64:YSBi b64: b64:$(b64url "it's") b64:$(b64url $'x\ny') b64:$(b64url b64:lit) b64:$(b64url '$HOME') b64:-_8"
run_slurm submit job.sh -- b64:lit
check "submit: a literal b64: argument alone is encoded too" "$CALLS" "submit proj job.sh argenc=b64 -- b64:$(b64url b64:lit)"
run_slurm run job.sh -- 'a b'
check "run: syncs, then submits encoded" "$CALLS" "sync proj
submit proj job.sh argenc=b64 -- b64:YSBi"
run_slurm submit job.sh time=5 -- x -- 'a b'
check "submit: only the first -- starts script args" "$CALLS" "submit proj job.sh time=5 argenc=b64 -- x -- b64:YSBi"
run_slurm submit job.sh -- "$(head -c 60000 /dev/zero | tr '\0' ' ')"
check "submit: too long: exit 2" "$RC" 2
contains "submit: too long: message" "$OUT" "script arguments too long"
check "submit: too long: nothing sent" "$CALLS" ""

# --- SLURM_ENV_PATH: env_* folders below a subfolder (envs/), root project stays at .
new_repo envpath
mkdir -p "$P/envs/env_a" "$P/envs/env_b" "$P/env_c"
echo '[deps]' > "$P/envs/env_a/Project.toml"
echo m > "$P/envs/env_a/Manifest.toml"; echo p > "$P/envs/env_a/LocalPreferences.toml"
echo '[deps]' > "$P/envs/env_b/Project.toml"   # no env files, sorted last in envs/
echo '[deps]' > "$P/env_c/Project.toml"; echo m > "$P/env_c/Manifest.toml"
echo m > "$P/Manifest.toml"
for ep in envs envs/ envs//; do
    export SLURM_ENV_PATH=$ep
    run_slurm sync
    check "env path '$ep': sync exit 0" "$RC" 0
    check "env path '$ep': no output" "$OUT" ""
    has   "env path '$ep': envs/env_a Manifest uploaded"         "$FILES" envs/env_a/Manifest.toml
    has   "env path '$ep': envs/env_a LocalPreferences uploaded" "$FILES" envs/env_a/LocalPreferences.toml
    has   "env path '$ep': envs/env_b Project uploaded"          "$FILES" envs/env_b/Project.toml
    hasnt "env path '$ep': no envs/env_b Manifest"               "$FILES" envs/env_b/Manifest.toml
    has   "env path '$ep': root Manifest still uploaded"         "$FILES" Manifest.toml
    hasnt "env path '$ep': ignored env_c/ at the root not added" "$FILES" env_c/Manifest.toml
    run_slurm instantiate env_a env_b
    check "env path '$ep': instantiate exit 0" "$RC" 0
    check "env path '$ep': envpath= before the names" "$CALLS" "sync proj
instantiate proj envpath=envs env_a env_b"
done
run_slurm instantiate
check "env path envs: instantiate without names" "$CALLS" "sync proj
instantiate proj envpath=envs"
run_slurm run job.sh time=5
check "env path envs: run unchanged" "$CALLS" "sync proj
submit proj job.sh time=5"
# default (unset, empty or "."): env_* at the root, byte-identical requests
for ep in unset '' . ./; do
    if [ "$ep" = unset ]; then unset SLURM_ENV_PATH; else export SLURM_ENV_PATH=$ep; fi
    run_slurm instantiate env_c
    check "env path '$ep': instantiate exit 0" "$RC" 0
    check "env path '$ep': request unchanged" "$CALLS" "sync proj
instantiate proj env_c"
    has   "env path '$ep': env_c Manifest uploaded"      "$FILES" env_c/Manifest.toml
    hasnt "env path '$ep': envs/env_a Manifest not added" "$FILES" envs/env_a/Manifest.toml
done
# a folder that doesn't exist (yet): a warning, not an error
export SLURM_ENV_PATH=nope
run_slurm sync
check "env path nope: sync exit 0" "$RC" 0
contains "env path nope: warns" "$OUT" "SLURM_ENV_PATH=nope"
# invalid values: clear error, nothing sent (no sync either)
for bad in /abs ../x envs/.. a/../b ./envs envs/./x 'a b' -x envs/-x 'a;b' '*' $'a\nb'; do
    export SLURM_ENV_PATH=$bad
    run_slurm instantiate env_a
    check "env path $(printf %q "$bad"): exit 2" "$RC" 2
    contains "env path $(printf %q "$bad"): message" "$OUT" "SLURM_ENV_PATH"
    check "env path $(printf %q "$bad"): nothing sent" "$CALLS" ""
done
export SLURM_ENV_PATH=../x
run_slurm run job.sh
check "invalid env path: run fails before sync" "$RC" 2
check "invalid env path: run sends nothing" "$CALLS" ""
run_slurm status
check "invalid env path: status unaffected" "$RC" 0
unset SLURM_ENV_PATH

# --- a failing gateway still fails the command
cat > "$TMP/bin/ssh" <<'SSH'
#!/usr/bin/env bash
cat > /dev/null; echo "gateway: refused" >&2; exit 5
SSH
new_repo gwfail
run_slurm sync
check "sync: gateway failure is passed on" "$RC" 5
run_slurm run job.sh
check "run: gateway failure on sync stops before submit" "$RC" 5
# an old gateway rejecting argenc=b64: status passed on, with a hint
cat > "$TMP/bin/ssh" <<'SSH'
#!/usr/bin/env bash
echo "gateway: unknown option 'argenc=b64' (use key=value, script args after --)" >&2; exit 2
SSH
run_slurm submit job.sh -- 'a b'
check "submit: old gateway: exit 2" "$RC" 2
contains "submit: old gateway: reinstall hint" "$OUT" "must be reinstalled on the cluster"
run_slurm submit job.sh -- plain
if [[ "$OUT" == *reinstalled* ]]; then fail "submit: plain args failing: no hint"; else ok "submit: plain args failing: no hint"; fi
# an old gateway rejecting envpath=: status passed on, with a hint
cat > "$TMP/bin/ssh" <<'SSH'
#!/usr/bin/env bash
while [ $# -gt 0 ] && [[ "$1" != *@* ]]; do shift; done; shift
[ "$1" = sync ] && { cat > /dev/null; echo "gateway: synced 3 files to proj"; exit 0; }
echo "gateway: instantiate: '$3' is not . or env_<name>" >&2; exit 2
SSH
SLURM_ENV_PATH=envs run_slurm instantiate env_a
check "instantiate: old gateway: exit 2" "$RC" 2
contains "instantiate: old gateway: reinstall hint" "$OUT" "must be reinstalled on the cluster"
contains "instantiate: old gateway: names the setting" "$OUT" "SLURM_ENV_PATH"
run_slurm instantiate env_a
if [[ "$OUT" == *reinstalled* ]]; then fail "instantiate: default path failing: no hint"; else ok "instantiate: default path failing: no hint"; fi

echo
if [ "$fails" -eq 0 ]; then echo "all slurm tests passed"; else echo "$fails slurm test(s) failed"; fi
[ "$fails" -eq 0 ]
