#!/bin/zsh
# Contract test for carrying the primary app's loopback MCP servers into a clone.
#
# Every clone has its own CODEX_HOME, so a local HTTP MCP server another app
# registered in ~/.codex/config.toml (a browser endpoint, for example) is
# invisible in the clone and its tools silently go missing. The engine copies
# loopback HTTP servers across on launch, never stdio servers and never URLs
# that leave the machine, and it must stay idempotent across relaunches.
set -eu
setopt PIPE_FAIL

readonly REPO_ROOT="${0:A:h:h}"
readonly ENGINE="$REPO_ROOT/engine/doppel-engine.zsh"
readonly FIXTURE="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/doppel-local-mcp-qa.XXXXXXXX")"
trap '[[ -n "$FIXTURE" && "$FIXTURE" == */doppel-local-mcp-qa.* ]] && /bin/rm -rf "$FIXTURE"' EXIT

typeset -i PASSED=0 FAILED=0
pass() { print -r -- "  ✓ $1"; (( PASSED += 1 )); return 0 }
fail() { print -r -- "  ✗ $1"; print -r -- "      $2"; (( FAILED += 1 )); return 0 }

# Extract only the two functions under test; sourcing the whole engine would
# run its launcher.
readonly FUNCTIONS="$FIXTURE/functions.zsh"
/usr/bin/awk '
    /^clone_local_mcp_sections\(\) \{/ { copy = 1 }
    copy { print }
    /^exec_clone_binary\(\) \{/ { exit }
' "$ENGINE" | /usr/bin/sed '$d' > "$FUNCTIONS"
print -r -- 'log_message() { :; }' >> "$FUNCTIONS"
source "$FUNCTIONS"

typeset -g CASE_HOME CASE_AGENT
reset_fixture() {
    CASE_HOME="$FIXTURE/home"
    CASE_AGENT="$FIXTURE/agent"
    /bin/mkdir -p "$CASE_HOME/.codex" "$CASE_AGENT"
    print -r -- 'model = "primary"' > "$CASE_HOME/.codex/config.toml"
}

sync() {
    HOME="$CASE_HOME" AGENT_HOME="$CASE_AGENT" DOPPEL_APP_KIND=codex \
        sync_clone_local_mcp_servers
}

print -r -- "local MCP sections → clone"

# A fresh clone config: only the loopback server is seeded. The stdio server
# and the off-machine URL stay behind.
reset_fixture
print -r -- '[mcp_servers.node_repl]
command = "node"

[mcp_servers.browseros-neo]
url = "http://127.0.0.1:9010/mcp"

[mcp_servers.cloud]
url = "https://example.com/mcp"' >> "$CASE_HOME/.codex/config.toml"
sync
target="$CASE_AGENT/config.toml"
if [[ -f "$target" ]] && /usr/bin/grep -q '^\[mcp_servers\.browseros-neo\]$' "$target"; then
    pass "seeds a loopback HTTP server into a new clone config"
else
    fail "seeds a loopback HTTP server into a new clone config" "missing browseros-neo table in $target"
fi
if /usr/bin/grep -q 'node_repl\|example.com\|model = "primary"' "$target"; then
    fail "leaves stdio and off-machine servers behind" "$(/bin/cat "$target")"
else
    pass "leaves stdio and off-machine servers behind"
fi

# An existing clone config keeps its contents, gains the section once, and a
# second launch does not append it again.
reset_fixture
print -r -- 'model = "clone"

[mcp_servers.local]' > "$CASE_AGENT/config.toml"
print -r -- 'command = "true"' >> "$CASE_AGENT/config.toml"
print -r -- '[mcp_servers.browseros-neo]
url = "http://127.0.0.1:9010/mcp"' >> "$CASE_HOME/.codex/config.toml"
sync
first="$(/usr/bin/shasum -a 256 "$CASE_AGENT/config.toml")"
sync
second="$(/usr/bin/shasum -a 256 "$CASE_AGENT/config.toml")"
if [[ "$first" == "$second" ]] && (( $(/usr/bin/grep -c '^\[mcp_servers\.browseros-neo\]$' "$CASE_AGENT/config.toml") == 1 )); then
    pass "appends once and is idempotent on relaunch"
else
    fail "appends once and is idempotent on relaunch" "$(/bin/cat "$CASE_AGENT/config.toml")"
fi
if /usr/bin/grep -q 'model = "clone"' "$CASE_AGENT/config.toml" && /usr/bin/grep -q '^\[mcp_servers\.local\]$' "$CASE_AGENT/config.toml"; then
    pass "preserves the clone's existing config"
else
    fail "preserves the clone's existing config" "$(/bin/cat "$CASE_AGENT/config.toml")"
fi

# CRLF configs are valid TOML; a relaunch must still recognize the section.
reset_fixture
print -r -- 'model = "clone"' > "$CASE_AGENT/config.toml"
/usr/bin/printf '[mcp_servers.browseros-neo]\r\nurl = "http://127.0.0.1:9010/mcp"\r\n' >> "$CASE_AGENT/config.toml"
/usr/bin/printf '[mcp_servers.browseros-neo]\r\nurl = "http://127.0.0.1:9010/mcp"\r\n' > "$CASE_HOME/.codex/config.toml"
sync
if (( $(/usr/bin/grep -c '^\[mcp_servers\.browseros-neo\]' "$CASE_AGENT/config.toml") == 1 )); then
    pass "recognizes a CRLF section on relaunch"
else
    fail "recognizes a CRLF section on relaunch" "$(/bin/cat "$CASE_AGENT/config.toml")"
fi

print -r -- ""
print -r -- "local MCP sections: $PASSED passed, $FAILED failed"
(( FAILED == 0 ))
