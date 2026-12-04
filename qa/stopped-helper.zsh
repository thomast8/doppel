#!/bin/zsh
# A helper that macOS stops and resumes mid-run still exits normally, but zsh
# reports a command substitution that saw the stop as status 17 (SIGSTOP),
# which made a good ASAR patch read as "Patching the instance OAuth callback
# routing failed." The engine and CLI run long helpers through run_to_file;
# this checks that it reports the helper's real exit status.
set -eu
setopt PIPE_FAIL
readonly REPO_ROOT="${0:A:h:h}"
readonly WORK="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/doppel-stopped-helper.XXXXXXXX")"
trap '/bin/rm -rf "$WORK"' EXIT

# Stops itself, gets resumed half a second later, prints, then exits with $1.
cat > "$WORK/stops.py" <<'EOF'
import os, signal, subprocess, sys
subprocess.Popen(["/bin/sh", "-c", "sleep 0.5; kill -CONT %d 2>/dev/null" % os.getpid()])
os.kill(os.getpid(), signal.SIGSTOP)
print("resumed")
sys.exit(int(sys.argv[1]))
EOF

check() {
    local source="$1" got
    ( eval "$(/usr/bin/sed -n '/^run_to_file() {/,/^}/p' "$REPO_ROOT/$source")"
      typeset -f run_to_file >/dev/null || { print -u2 -- "$source has no run_to_file"; exit 1; }
      run_to_file "$WORK/out" /usr/bin/python3 "$WORK/stops.py" 0 || {
          print -u2 -- "$source: a stopped and resumed helper that exited 0 was reported as $?"; exit 1; }
      [[ "$(<"$WORK/out")" == resumed ]] || { print -u2 -- "$source: lost the helper's output"; exit 1; }
      got=0
      run_to_file "$WORK/out" /usr/bin/python3 "$WORK/stops.py" 3 || got=$?
      (( got == 3 )) || { print -u2 -- "$source: a failing helper was reported as $got, not 3"; exit 1; } )
}

check engine/doppel-engine.zsh
check bin/doppel
print -r -- "stopped-helper QA passed"
