#!/bin/zsh
# Build a real Claude instance through the shared CLI, preserving QA artifacts.
set -eu
setopt PIPE_FAIL
readonly REPO_ROOT="${0:A:h:h}"
python3 "$REPO_ROOT/qa/claude-patch.py"
mkdir -p "$REPO_ROOT/qa/.build"
readonly WORK="$(mktemp -d "$REPO_ROOT/qa/.build/claude-engine.XXXXXXXX")"
readonly NAME="Claude Doppel Engine $$"
readonly APP="$WORK/apps/$NAME.app"
export DOPPEL_DEV=1 DOPPEL_HOME="$WORK/doppel" DOPPEL_STATE_ROOT="$WORK/engine-state"
export DOPPEL_PIN_ROOT="$WORK/pins" DOPPEL_NO_ALERT=1 DOPPEL_RELAUNCH=0
export DOPPEL_SIGN_IDENTITY_NAME="Doppel Claude QA No Identity" DOPPEL_SIGN_IDENTITY=-
print -r -- "QA artifacts retained at $WORK"
"$REPO_ROOT/bin/doppel" --app claude create --name "$NAME" --original-icon \
    --profile-root "$WORK/profile" --claude-config-dir "$WORK/code" --install-to "$WORK/apps"
[[ -x "$APP/Contents/MacOS/Claude.real" ]]
[[ "$(/usr/bin/plutil -extract CFBundleName raw "$APP/Contents/Info.plist")" == Claude ]]
[[ "$(/usr/bin/plutil -extract CFBundleDisplayName raw "$APP/Contents/Info.plist")" == "$NAME" ]]
/usr/bin/codesign --verify --deep --strict "$APP"
/usr/bin/python3 "$REPO_ROOT/engine/patch-deep-link.py" --app claude verify "$APP/Contents/Resources/app.asar"
"$APP/Contents/MacOS/Claude" --doppel-verify
"$REPO_ROOT/bin/doppel" --app claude list --porcelain
# Exercise the official engine using only the newly created disposable account.
claude_cli() { "$REPO_ROOT/bin/doppel" --app claude "$@"; }
claude_cli engine assign "$NAME"
[[ "$(claude_cli engine status --porcelain)" == assigned$'\t'*$'\t'stopped$'\t'valid$'\t'* ]]
claude_cli launch "$NAME"
first_slug="$(claude_cli list --porcelain | cut -f1)"
IFS=$'\t' read -r official_slug official_pid official_start official_build < "$DOPPEL_HOME/instances/$first_slug/official-engine-runtime"
[[ "$official_pid" == <1-> && "$(/bin/ps -p "$official_pid" -o comm=)" == /Applications/Claude.app/Contents/MacOS/Claude ]]
[[ "$(/bin/ps -p "$official_pid" -o command=)" == *"--user-data-dir=$WORK/profile" ]]
[[ "$(claude_cli engine status --porcelain)" == assigned$'\t'*$'\t'running$'\t'valid$'\t'* ]]
[[ "$(claude_cli launch "$NAME")" == "already running with official engine: $NAME" ]]
if claude_cli engine release; then print -u2 -- "Released a running profile"; exit 1; fi
/bin/kill -TERM "$official_pid"
for attempt in {1..80}; do /bin/kill -0 "$official_pid" 2>/dev/null || break; sleep .25; done
claude_cli engine release
[[ "$(claude_cli engine status --porcelain)" == unassigned* ]]
# A Doppel update leaves the clone carrying the previous CLI. The menu then
# rebuilds without reopening the clone and assigns; check the CLI supports that.
print -r -- "# previous Doppel CLI" >> "$APP/Contents/Resources/Doppel/bin/doppel"
if assign_output="$(claude_cli engine assign "$NAME" 2>&1)"; then
    print -u2 -- "Assigned a profile whose clone carries another Doppel CLI"; exit 1
fi
[[ "$assign_output" == *"is not ready for transparent Official engine routing"* ]]
DOPPEL_RELAUNCH=0 claude_cli rebuild "$NAME"
claude_cli engine assign "$NAME"
claude_cli engine release
"$REPO_ROOT/bin/doppel" --app claude rebuild "$NAME"
"$REPO_ROOT/bin/doppel" --app claude edit "$NAME" --rename "$NAME Renamed"
[[ -d "$WORK/apps/$NAME Renamed.app" ]]
[[ "$(/usr/bin/plutil -extract CFBundleName raw "$WORK/apps/$NAME Renamed.app/Contents/Info.plist")" == Claude ]]
/usr/bin/codesign --verify --deep --strict "$WORK/apps/$NAME Renamed.app"
readonly SECOND="$NAME Second"
"$REPO_ROOT/bin/doppel" --app claude create --name "$SECOND" --tint 3B82F6 \
    --profile-root "$WORK/profile-b" --claude-config-dir "$WORK/code-b" --install-to "$WORK/apps"
readonly FIRST_APP="$WORK/apps/$NAME Renamed.app"
readonly SECOND_APP="$WORK/apps/$SECOND.app"
if /usr/bin/cmp -s "$FIRST_APP/Contents/Resources/electron.icns" "$SECOND_APP/Contents/Resources/electron.icns"; then
    print -u2 -- "The tinted Claude icon did not change"
    exit 1
fi
readonly HELPER="$DOPPEL_HOME/build/doppel-url-handler"
typeset -a TEST_PIDS=()
restore_callback() {
    "$HELPER" set claude /Applications/Claude.app com.anthropic.claudefordesktop >/dev/null 2>&1 || true
    for pid in $TEST_PIDS; do /bin/kill "$pid" 2>/dev/null || true; done
}
trap restore_callback EXIT
# An existing release left a single assignment on disk. Keep that profile
# running while assigning and opening a second from its own app launcher.
print -r -- "$first_slug" > "$DOPPEL_HOME/state/iab-engine-slot"
claude_cli launch "$NAME Renamed"
IFS=$'\t' read -r _ first_official_pid _ _ < "$DOPPEL_HOME/state/iab-engine-runtime"
TEST_PIDS+=("$first_official_pid")
claude_cli engine assign "$SECOND"
"$SECOND_APP/Contents/MacOS/Claude"
second_slug="$(claude_cli list --porcelain | awk -F '\t' -v name="$SECOND" '$2==name {print $1}')"
IFS=$'\t' read -r _ second_official_pid _ _ < "$DOPPEL_HOME/instances/$second_slug/official-engine-runtime"
TEST_PIDS+=("$second_official_pid")
[[ "$first_official_pid" != "$second_official_pid" ]]
[[ "$(/bin/ps -p "$second_official_pid" -o command=)" == *"--user-data-dir=$WORK/profile-b" ]]
engine_status="$(claude_cli engine status --porcelain)"
[[ "$engine_status" == *$'assigned\t'"$first_slug"$'\t'"$NAME Renamed"$'\trunning\tvalid\t'* ]]
[[ "$engine_status" == *$'assigned\t'"$second_slug"$'\t'"$SECOND"$'\trunning\tvalid\t'* ]]
[[ "$(claude_cli launch "$NAME Renamed")" == "already running with official engine: $NAME Renamed" ]]
[[ "$(claude_cli launch "$SECOND")" == "already running with official engine: $SECOND" ]]
# Installing a newer manager does not rebuild the assigned launchers.
# A different digest reproduces that boundary with the same release code.
mkdir -p "$WORK/new-manager/bin"
ln -s "$REPO_ROOT/engine" "$WORK/new-manager/engine"
cp "$REPO_ROOT/bin/doppel" "$WORK/new-manager/bin/doppel"
print -r -- "# next Doppel release" >> "$WORK/new-manager/bin/doppel"
updated_cli() { "$WORK/new-manager/bin/doppel" --app claude "$@"; }
[[ "$(updated_cli launch "$SECOND")" == "already running with official engine: $SECOND" ]]
# Only existing Claude resources are eligible for explicit profile routing.
link_helper="$DOPPEL_HOME/build/doppel-url-handler"
test_project="https://claude.ai/epitaxy/project/chan_DoppelFixture?thread=cmsg_DoppelThread"
expected_thread="claude://claude.ai/code/project/chan_DoppelFixture?thread=cmsg_DoppelThread"
[[ "$("$link_helper" claude-link "$test_project")" == "$expected_thread" ]]
[[ "$("$link_helper" claude-link "$expected_thread")" == "$expected_thread" ]]
[[ "$("$link_helper" claude-link "https://claude.ai/epitaxy/project/chan_DoppelFixture?overviewTab=threads")" == "claude://claude.ai/code/project/chan_DoppelFixture" ]]
for invalid_link in "https://other.example/project" "claude://claude.ai/new?q=test" \
    "claude://claude.ai/magic-link" "https://claude.ai/epitaxy/project/chan_DoppelFixture?thread=cmsg_A&thread=cmsg_B"; do
    if "$link_helper" claude-link "$invalid_link"; then
        print -u2 -- "Accepted an invalid Claude destination"
        exit 1
    fi
done
claude_cli open-link "$SECOND" "$test_project"
if claude_cli open-link "$SECOND" "claude://claude.ai/login"; then
    print -u2 -- "Accepted a sign-in URL as a project link"
    exit 1
fi
if claude_cli engine release; then print -u2 -- "Released an ambiguous assignment"; exit 1; fi
if claude_cli engine release "$SECOND"; then print -u2 -- "Released a running profile"; exit 1; fi
/bin/kill -TERM "$second_official_pid"
for attempt in {1..80}; do /bin/kill -0 "$second_official_pid" 2>/dev/null || break; sleep .25; done
[[ "$(updated_cli launch "$SECOND")" == "launched with official engine: $SECOND" ]]
IFS=$'\t' read -r _ second_official_pid _ _ < "$DOPPEL_HOME/instances/$second_slug/official-engine-runtime"
TEST_PIDS+=("$second_official_pid")
[[ "$(/bin/ps -p "$second_official_pid" -o command=)" == *"--user-data-dir=$WORK/profile-b" ]]
/bin/kill -TERM "$second_official_pid"
for attempt in {1..80}; do /bin/kill -0 "$second_official_pid" 2>/dev/null || break; sleep .25; done
claude_cli engine release "$SECOND"
[[ "$(claude_cli engine status --porcelain)" == $'assigned\t'"$first_slug"$'\t'"$NAME Renamed"$'\trunning\tvalid\t'* ]]
/bin/kill -TERM "$first_official_pid"
for attempt in {1..80}; do /bin/kill -0 "$first_official_pid" 2>/dev/null || break; sleep .25; done
claude_cli engine release "$NAME Renamed"
[[ "$(claude_cli engine status --porcelain)" == unassigned ]]
TEST_PIDS=()
wait_for_runtime() {
    local pid="$1" app="$2" profile="$3" attempt
    for attempt in {1..120}; do
        if [[ "$(/bin/ps -p "$pid" -o comm= 2>/dev/null)" == "$app/Contents/MacOS/Claude.real" && ! -d "$DOPPEL_HOME/state/IABCoordinator.lock" ]] &&
           /usr/bin/grep -q 'at app-ready:' "$profile/Logs/main.log" 2>/dev/null; then
            return 0
        fi
        /bin/kill -0 "$pid" 2>/dev/null || { print -u2 -- "Claude runtime exited before adoption"; return 1; }
        sleep .25
    done
    print -u2 -- "Claude runtime adoption timed out"
    return 1
}
# Use only disposable credentials and wait for Electron startup before exercising sign-in.
"$FIRST_APP/Contents/MacOS/Claude" --use-mock-keychain > "$WORK/first-launch.log" 2>&1 &
FIRST_PID=$!
TEST_PIDS+=($FIRST_PID)
wait_for_runtime "$FIRST_PID" "$FIRST_APP" "$WORK/profile"
"$SECOND_APP/Contents/MacOS/Claude" --use-mock-keychain > "$WORK/second-launch.log" 2>&1 &
SECOND_PID=$!
TEST_PIDS+=($SECOND_PID)
wait_for_runtime "$SECOND_PID" "$SECOND_APP" "$WORK/profile-b"
FIRST_SLUG="$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["slug"])' "$FIRST_APP/Contents/Resources/Doppel/claude.json")"
SECOND_SLUG="$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["slug"])' "$SECOND_APP/Contents/Resources/Doppel/claude.json")"
"$REPO_ROOT/bin/doppel" --app claude __auth-claim "$FIRST_SLUG" "$FIRST_PID"
[[ "$("$HELPER" get claude)" == "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$FIRST_APP/Contents/Info.plist")" ]]
if "$REPO_ROOT/bin/doppel" --app claude rebuild "$SECOND_SLUG" > "$WORK/rebuild-during-login.log" 2>&1; then
    print -u2 -- "A rebuild was allowed to reset an active sign-in callback"
    exit 1
fi
/usr/bin/grep -q 'Finish the active Claude sign-in' "$WORK/rebuild-during-login.log"
if "$REPO_ROOT/bin/doppel" --app claude __auth-idle >/dev/null 2>&1; then
    print -u2 -- "Self-healing was allowed during an active sign-in"
    exit 1
fi
[[ "$("$HELPER" get claude)" == "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$FIRST_APP/Contents/Info.plist")" ]]
if "$REPO_ROOT/bin/doppel" --app claude __auth-claim "$SECOND_SLUG" "$SECOND_PID" > "$WORK/competing-login.log" 2>&1; then
    print -u2 -- "A competing sign-in stole the callback"
    exit 1
fi
/usr/bin/grep -q 'another Claude instance is signing in' "$WORK/competing-login.log"
[[ "$("$HELPER" get claude)" == "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$FIRST_APP/Contents/Info.plist")" ]]
"$REPO_ROOT/bin/doppel" --app claude __auth-release "$FIRST_SLUG" "$FIRST_PID"
[[ "$("$HELPER" get claude)" == com.anthropic.claudefordesktop ]]
"$REPO_ROOT/bin/doppel" --app claude __auth-claim "$SECOND_SLUG" "$SECOND_PID"
"$REPO_ROOT/bin/doppel" --app claude __auth-release "$SECOND_SLUG" "$SECOND_PID"
[[ "$("$HELPER" get claude)" == com.anthropic.claudefordesktop ]]
mkdir -p "$WORK/profile"
print -r -- retained > "$WORK/profile/qa-data-sentinel"
"$REPO_ROOT/bin/doppel" --app claude remove "$NAME Renamed"
"$REPO_ROOT/bin/doppel" --app claude remove "$SECOND"
TEST_PIDS=()
[[ "$(cat "$WORK/profile/qa-data-sentinel")" == retained ]]
print -r -- "Shared Claude lifecycle, two live runtimes, exclusive callback ownership and data-preserving removal passed. No account sign-in performed."
