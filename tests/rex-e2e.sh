#!/bin/sh

# Isolated Rex + Ghostx end-to-end check. Keeps its artifact directory and
# never sends input to an existing server or user-owned terminal.
set -eu
umask 077

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d /tmp/ghostx-rex-e2e.XXXXXX)
server="unix://$test_dir/rex.sock"
test_home="$test_dir/home"
state_dir="$test_dir/state"
server_running=0
cleanup() {
  if [ "$server_running" -eq 1 ]; then
    rex --autostart=false -S "$server" server stop >/dev/null 2>&1 || true
  fi
  if [ -n "${daemon_pid:-}" ]; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT HUP INT TERM
fail() { printf 'FAIL: %s\nArtifacts: %s\n' "$1" "$test_dir" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "expected '$1' to equal '$2'"; }

mkdir -p "$test_home/.codex" "$test_dir/project" "$state_dir" "$test_dir/argv"
HOME="$test_home" ZDOTDIR="$test_home" CODEX_HOME="$test_home/.codex" XDG_DATA_HOME="$test_home/.local/share" \
  GHOSTX_STATE_DIR="$state_dir" "$repo_dir/install.sh" >"$test_dir/install.log"
runtime="$test_home/.local/share/ghostx/runtime"
matcher=$(/usr/bin/plutil -extract hooks.SessionStart.0.matcher raw -o - "$test_home/.codex/hooks.json")
assert_eq "$matcher" 'startup|resume|clear|fork'
[ -f "$runtime/libexec/rex-codex-state" ] || fail 'Rex adapter was not installed'
[ -f "$runtime/libexec/rex-restore-preview" ] || fail 'Rex preview was not installed'
codex_bin=$(command -v codex) || fail 'codex executable is required'

start_server() {
  rex -S "$server" server start --state-dir "$test_dir/server-state" --config /dev/null \
    --env "ZDOTDIR=$test_home" --env "XDG_DATA_HOME=$test_home/.local/share" \
    --env "CODEX_HOME=$test_home/.codex" --env "GHOSTX_STATE_DIR=$state_dir" \
    --env "GHOSTX_E2E_TRACE_DIR=$test_dir/argv" --env "GHOSTX_E2E_REAL_CODEX=$codex_bin" --json
  server_running=1
}
start_server >"$test_dir/server-before.json"
server_running=1
cc -O2 -o "$test_dir/codex" "$repo_dir/tests/rex-codex-fixture.c"
# Rex restores a normal login shell for every saved terminal. Put only its
# disposable Codex program first on PATH (including in the restored shells).
printf 'export PATH="%s:$PATH"\n' "$test_dir" >"$test_home/.zshenv"
printf '%s\n' 'PROMPT="ghostx-test> "' >>"$test_home/.zshrc"
first_id=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee
second_id=ffffffff-1111-4222-8333-444444444444
fork_id=99999999-1111-4222-8333-444444444444
stale_id=bbbbbbbb-1111-4222-8333-444444444444
printf '{"session_id":"%s","hook_event_name":"SessionStart","source":"startup","cwd":"%s"}\n' "$first_id" "$test_dir/project" >"$test_dir/first-payload.json"
printf '{"session_id":"%s","hook_event_name":"UserPromptSubmit","cwd":"%s"}\n' "$second_id" "$test_dir/project" >"$test_dir/second-payload.json"
rex -S "$server" new ghostx-e2e -c "$test_dir/project" --window first --json --shell=none -- "$test_dir/codex" "$runtime/libexec/bind-codex-session" "$state_dir" "$test_dir/first-payload.json" "$test_dir/first.done" foreground >"$test_dir/first.json"
session_id=$(jq -er .session_id "$test_dir/first.json")
first_block=$(jq -er '.initial_windows[0].block_ids[0]' "$test_dir/first.json")
rex -S "$server" split -s "$session_id" -b "$first_block" --focus=false -c "$test_dir/project" --json --shell=none -- "$test_dir/codex" "$runtime/libexec/bind-codex-session" "$state_dir" "$test_dir/second-payload.json" "$test_dir/second.done" foreground >"$test_dir/second.json"
second_block=$(jq -er '.block_ids[0]' "$test_dir/second.json")

invoke_hook() {
  block=$1
  agent_session=$2
  event=$3
  source=$4
  printf '{"session_id":"%s","hook_event_name":"%s","source":"%s","cwd":"%s"}\n' \
    "$agent_session" "$event" "$source" "$test_dir/project" |
    TERM_PROGRAM=rex REX_SERVER="$server" REX_SESSION="$session_id" REX_BLOCK="$block" \
    GHOSTX_STATE_DIR="$state_dir" "$runtime/libexec/bind-codex-session"
}

attempt=0
while [ ! -f "$test_dir/first.done" ] || [ ! -f "$test_dir/second.done" ]; do
  attempt=$((attempt + 1)); [ "$attempt" -lt 100 ] || fail 'foreground fixtures did not finish hooks'
  sleep 0.05
done
assert_eq "$(cat "$test_dir/first.done")" 0
assert_eq "$(cat "$test_dir/second.done")" 0
assert_eq "$(jq -r --arg b "$first_block" '.blocks[$b].session_id' "$state_dir/rex-state.json")" "$first_id"
assert_eq "$(jq -r --arg b "$second_block" '.blocks[$b].session_id' "$state_dir/rex-state.json")" "$second_id"
assert_eq "$(jq '.blocks|length' "$state_dir/rex-state.json")" 2
assert_eq "$(stat -f '%Lp' "$state_dir/rex-state.json")" 600
[ ! -e "$state_dir/state.json" ] || fail 'Rex changed Ghostty state'

# A background process that inherited Rex variables cannot claim a pane.
before=$(shasum -a 256 "$state_dir/rex-state.json")
invoke_hook "$first_block" "$fork_id" SessionStart fork
assert_eq "$(shasum -a 256 "$state_dir/rex-state.json")" "$before"

# A real Rex pane whose process spawns a detached app-server-like hook must
# not acquire the mapping, even though it inherits REX_SESSION/REX_BLOCK.
printf '{"session_id":"%s","hook_event_name":"UserPromptSubmit","cwd":"%s"}\n' "$fork_id" "$test_dir/project" >"$test_dir/background-payload.json"
rex --autostart=false -S "$server" window new -s "$session_id" background -c "$test_dir/project" --json --shell=none -- "$test_dir/codex" "$runtime/libexec/bind-codex-session" "$state_dir" "$test_dir/background-payload.json" "$test_dir/background.done" background >"$test_dir/background.json"
background_block=$(jq -er '.block_ids[0]' "$test_dir/background.json")
attempt=0
while [ ! -f "$test_dir/background.done" ]; do attempt=$((attempt + 1)); [ "$attempt" -lt 100 ] || fail 'background fixture did not finish'; sleep 0.05; done
assert_eq "$(shasum -a 256 "$state_dir/rex-state.json")" "$before"
rex --autostart=false -S "$server" block close -s "$session_id" "$background_block" >/dev/null

# Subagent-marked prompts must not replace a main session binding.
printf '{"session_id":"%s","hook_event_name":"UserPromptSubmit","cwd":"%s","agent_id":"worker"}\n' "$fork_id" "$test_dir/project" >"$test_dir/subagent-payload.json"
rex --autostart=false -S "$server" window new -s "$session_id" subagent -c "$test_dir/project" --json --shell=none -- "$test_dir/codex" "$runtime/libexec/bind-codex-session" "$state_dir" "$test_dir/subagent-payload.json" "$test_dir/subagent.done" foreground >"$test_dir/subagent.json"
subagent_block=$(jq -er '.block_ids[0]' "$test_dir/subagent.json")
attempt=0
while [ ! -f "$test_dir/subagent.done" ]; do attempt=$((attempt + 1)); [ "$attempt" -lt 100 ] || fail 'subagent fixture did not finish'; sleep 0.05; done
assert_eq "$(shasum -a 256 "$state_dir/rex-state.json")" "$before"
rex --autostart=false -S "$server" block close -s "$session_id" "$subagent_block" >/dev/null

# Real Codex TUI and real hooks, with a disposable Codex home and a provider
# pointing at a closed loopback port. No user credentials or API calls are used.
codex_home="$test_dir/codex-home"
mkdir -p "$codex_home"
project_physical=$(CDPATH= cd -- "$test_dir/project" && pwd -P)
printf '%s\n' \
  'model = "ghostx-test"' \
  'model_provider = "ghostx-test"' \
  'suppress_unstable_features_warning = true' \
  'analytics.enabled = false' \
  'check_for_update_on_startup = false' \
  'features.daemon_auto_start = false' \
  '[model_providers.ghostx-test]' \
  'name = "Ghostx offline fixture"' \
  'base_url = "http://127.0.0.1:9/v1"' \
  'wire_api = "responses"' \
  'requires_openai_auth = false' \
  "[projects.\"$project_physical\"]" \
  'trust_level = "trusted"' >"$codex_home/config.toml"
printf '%s\n' '{"OPENAI_API_KEY":"ghostx-offline-test","tokens":null,"last_refresh":null}' >"$codex_home/auth.json"
/usr/bin/plutil -replace hooks.SessionStart.0.hooks.0.command -string "$runtime/libexec/bind-codex-session" "$test_home/.codex/hooks.json"
cp "$test_home/.codex/hooks.json" "$codex_home/hooks.json"
# Submit two distinct, real, offline turns in the same directory. A later
# picker selection must be identifiable without a new prompt in either thread.
seed_thread() (
label=$1
message=$2
rex --autostart=false -S "$server" window new -s "$session_id" "$label" -c "$test_dir/project" --json --shell=none -- \
  /usr/bin/env CODEX_HOME="$codex_home" GHOSTX_STATE_DIR="$state_dir" GHOSTX_REX_EXPERIMENTAL_BINDING=1 \
  "$codex_bin" --no-daemon --dangerously-bypass-hook-trust --no-alt-screen >"$test_dir/$label.json"
real_block=$(jq -er '.block_ids[0]' "$test_dir/$label.json")
attempt=0
while :; do
  rex --autostart=false -S "$server" block call -s "$session_id" -b "$real_block" process >"$test_dir/real-codex-process.json"
  [ "$(jq -r '.foreground.name // ""' "$test_dir/real-codex-process.json")" = codex ] && break
  attempt=$((attempt + 1)); [ "$attempt" -lt 120 ] || fail 'real Codex TUI did not start'
  sleep 0.1
done
attempt=0
while :; do
  rex --autostart=false -S "$server" capture -s "$session_id" -b "$real_block" --trim >"$test_dir/real-codex-screen.txt"
  rg -qi 'type a message|ask codex|implement|›|OpenAI Codex' "$test_dir/real-codex-screen.txt" && break
  if rg -qi 'do you trust|trust this|trust directory' "$test_dir/real-codex-screen.txt"; then
    rex --autostart=false -S "$server" send-key -s "$session_id" -b "$real_block" enter >/dev/null
  fi
  attempt=$((attempt + 1)); [ "$attempt" -lt 120 ] || fail 'real Codex screen did not become ready'
  sleep 0.1
done
rex --autostart=false -S "$server" send -s "$session_id" -b "$real_block" "$message" >/dev/null
rex --autostart=false -S "$server" send-key -s "$session_id" -b "$real_block" enter >/dev/null
attempt=0
while ! jq -e --arg b "$real_block" '.blocks[$b].provenance == "foreground-codex"' "$state_dir/rex-state.json" >/dev/null; do
  attempt=$((attempt + 1)); if [ "$attempt" -ge 120 ]; then
    rex --autostart=false -S "$server" capture -s "$session_id" -b "$real_block" --trim >"$test_dir/real-codex-failure-screen.txt" || true
    fail 'real Codex hook did not bind its Rex pane'
  fi
  sleep 0.1
done
cp "$state_dir/rex-state.json" "$test_dir/$label-bound.json"
thread_id=$(jq -er --arg b "$real_block" '.blocks[$b].session_id' "$test_dir/$label-bound.json")
attempt=0
until rg -q --glob "*-$thread_id.jsonl" --fixed-strings -- "$message" "$codex_home/sessions"; do
  attempt=$((attempt + 1)); [ "$attempt" -lt 100 ] || fail "offline turn not saved for $label"
  sleep 0.1
done
rex --autostart=false -S "$server" block close -s "$session_id" "$real_block" >/dev/null
printf '%s\n' "$thread_id"
)
exact_id=$(seed_thread real-codex 'ghostx offline hook test')
selected_id=$(seed_thread second-codex 'ghostx second selected thread')

# Relocating a pane does not change the mapping.
rex --autostart=false -S "$server" swap -s "$session_id" "$first_block" "$second_block" >/dev/null
assert_eq "$(jq -r --arg b "$first_block" '.blocks[$b].session_id' "$state_dir/rex-state.json")" "$first_id"

# Preview reports active programs and checks even a live pane's rollout.
mkdir -p "$test_home/.codex/sessions/2026/11/09"
touch "$test_home/.codex/sessions/2026/11/09/rollout-test-$first_id.jsonl"
REX_SERVER="$server" GHOSTX_STATE_DIR="$state_dir" CODEX_HOME="$test_home/.codex" \
  "$runtime/libexec/rex-restore-preview" --json >"$test_dir/preview-active.json"
jq -e --arg b "$first_block" '.records[] | select(.block_id == $b and .status == "codex-running")' "$test_dir/preview-active.json" >/dev/null || fail 'active process not reported'

# A previously saved, subsequently closed pane is reported, never recreated.
printf '{"session_id":"%s","hook_event_name":"SessionStart","source":"fork","cwd":"%s"}\n' "$stale_id" "$test_dir/project" >"$test_dir/stale-payload.json"
rex --autostart=false -S "$server" window new -s "$session_id" closed -c "$test_dir/project" --json --shell=none -- "$test_dir/codex" "$runtime/libexec/bind-codex-session" "$state_dir" "$test_dir/stale-payload.json" "$test_dir/stale.done" foreground >"$test_dir/stale.json"
stale_block=$(jq -er '.block_ids[0]' "$test_dir/stale.json")
attempt=0
while [ ! -f "$test_dir/stale.done" ]; do attempt=$((attempt + 1)); [ "$attempt" -lt 100 ] || fail 'fork fixture did not finish'; sleep 0.05; done
assert_eq "$(jq -r --arg b "$stale_block" '.blocks[$b].session_id' "$state_dir/rex-state.json")" "$stale_id"
touch "$test_home/.codex/sessions/2026/11/09/rollout-test-$stale_id.jsonl"
rex --autostart=false -S "$server" block close -s "$session_id" "$stale_block" >/dev/null
REX_SERVER="$server" GHOSTX_STATE_DIR="$state_dir" CODEX_HOME="$test_home/.codex" \
  "$runtime/libexec/rex-restore-preview" --json >"$test_dir/preview-missing.json"
jq -e --arg b "$stale_block" '.records[] | select(.block_id == $b and .status == "block-missing")' "$test_dir/preview-missing.json" >/dev/null || fail 'missing pane not reported'

# Failure cases for shell-owned recovery: a clean exit, an unused shell, an
# archived thread or a different endpoint must remain at the prompt. Exact
# resumes, no-daemon launches and the agents picker must return to their own
# blocks exactly once when Rex creates a new server instance.
rx() { rex --autostart=false -S "$server" "$@"; }
send_line() {
  rx send -s "$session_id" -b "$1" "$2" >/dev/null
  rx send-key -s "$session_id" -b "$1" enter >/dev/null
}
wait_prompt() {
  attempt=0
  until rx capture -s "$session_id" -b "$1" --trim >"$test_dir/prompt-$1.txt" && rg -q 'ghostx-test> *$' "$test_dir/prompt-$1.txt"; do
    attempt=$((attempt + 1)); [ "$attempt" -lt 90 ] || fail "shell prompt missing for $1"
    sleep 0.1
  done
}
new_shell() {
  rx window new -s "$session_id" "$1" -c "$test_dir/project" --json | jq -er '.block_ids[0]'
}
wait_calls() {
  attempt=0
  until [ -f "$test_dir/argv/$1.argv" ] && [ "$(wc -l < "$test_dir/argv/$1.argv")" -eq "$2" ]; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 90 ]; then
      rx capture -s "$session_id" -b "$1" --trim >"$test_dir/failed-$1.txt"
      fail "expected $2 Codex invocation(s) in $1"
    fi
    sleep 0.1
  done
}
# Resume a genuine offline rollout with the normal shared-server client and
# observe the transcript after Rex restarts. Start the app-server directly at
# its default socket under a private CODEX_HOME, and clean up this exact PID.
rollout_dir="$test_home/.codex/sessions/2026/11/27"
mkdir -p "$test_home/.codex/app-server-control" "$rollout_dir"
for id in "$exact_id" "$selected_id"; do
  rollout=$(find "$codex_home/sessions" -name "*-$id.jsonl" -type f -print)
  [ -f "$rollout" ] || fail "real Codex saved no rollout for $id"
  cp "$rollout" "$rollout_dir/"
done
cp "$codex_home/config.toml" "$codex_home/auth.json" "$test_home/.codex/"
# Shared-server attribution must work even when this profile trusts no hooks.
mv "$test_home/.codex/hooks.json" "$test_dir/installed-hooks.json"
CODEX_HOME="$test_home/.codex" "$codex_bin" app-server --listen unix:// >"$test_dir/codex-server.log" 2>&1 &
daemon_pid=$!
socket="$test_home/.codex/app-server-control/app-server-control.sock"
attempt=0
while [ ! -S "$socket" ]; do
  attempt=$((attempt + 1)); [ "$attempt" -lt 100 ] || fail 'isolated Codex socket never became ready'
  sleep 0.1
done
archive_id=22222222-2222-4222-8222-222222222222
nod_id=33333333-3333-4333-8333-333333333333
mkdir -p "$test_home/.codex/archived_sessions"
for id in "$archive_id" "$nod_id"; do
  printf '{"timestamp":"2026-11-27T00:00:00Z","type":"session_meta","payload":{"id":"%s","source":"cli","cwd":"%s"}}\n' "$id" "$project_physical" \
    >"$rollout_dir/rollout-2026-11-27T00-00-00-$id.jsonl"
done
# An already-running direct command can be enrolled without typing into it.
# Reject an incorrect UUID or a caller that cannot vouch for exit behavior.
direct_block() {
  rx window new -s "$session_id" "$1" -c "$test_dir/project" --json --shell=none -- \
    "$test_dir/codex" resume "$nod_id" | jq -er '.block_ids[0]'
}
adopt() {
  selected_block=$1
  shift
  TERM_PROGRAM=rex REX_SERVER="$server" REX_SESSION="$session_id" REX_BLOCK="$selected_block" \
    GHOSTX_STATE_DIR="$state_dir" CODEX_HOME="$test_home/.codex" \
    "$runtime/libexec/rex-codex-state" adopt-direct "$@"
}
direct_live=$(direct_block direct-live)
direct_exit=$(direct_block direct-exit)
wait_calls "$direct_live" 1
wait_calls "$direct_exit" 1
assert_eq "$(adopt "$direct_live" "$exact_id" --closes-on-exit)" ''
assert_eq "$(adopt "$direct_live" "$nod_id")" ''
for block in "$direct_live" "$direct_exit"; do
  token=$(adopt "$block" "$nod_id" --closes-on-exit)
  [ -n "$token" ] || fail "failed to adopt direct Codex in $block"
  jq -e --arg b "$block" --arg id "$nod_id" --arg t "$token" \
    '.blocks[$b] | .active and .provenance == "rex-direct" and .session_id == $id and .token == $t' "$state_dir/rex-state.json" >/dev/null || fail 'direct adoption recorded a wrong binding'
done
# A valid-looking but unknown terminal title must invalidate the previous
# selection. This protects recovery from reopening stale thread A when the
# picker has moved to a thread whose rollout is unavailable locally.
unknown_id=01234567-89ab-4cde-8fab-0123456789ab
rx send -s "$session_id" -b "$direct_live" "title $unknown_id" >/dev/null
rx send-key -s "$session_id" -b "$direct_live" enter >/dev/null
unknown_pid=$(rx block call -s "$session_id" -b "$direct_live" process | jq -er '.foreground.pid')
unknown_title=$unknown_id
TERM_PROGRAM=rex REX_SERVER="$server" GHOSTX_STATE_DIR="$state_dir" CODEX_HOME="$test_home/.codex" \
  "$runtime/libexec/rex-codex-state" observe "$session_id" "$direct_live" "$unknown_title" "$unknown_pid" >/dev/null || true
jq -e --arg b "$direct_live" --arg t "$unknown_title" '(.blocks[$b].selected_session_id // "") == "" and .blocks[$b].selected_title == $t' "$state_dir/rex-state.json" >/dev/null || fail 'unknown selected title kept stale session'
rx send-key -s "$session_id" -b "$direct_exit" enter >/dev/null
exact_block=$(new_shell exact)
agents_block=$(new_shell agents)
switch_block=$(new_shell agents-switch)
nod_block=$(new_shell embedded)
archive_block=$(new_shell archived)
closed_block=$(new_shell intentional-exit)
unused_block=$(new_shell shell-only)
touch "$test_dir/argv/$exact_block.real" "$test_dir/argv/$agents_block.real" "$test_dir/argv/$switch_block.real"
for block in "$exact_block" "$agents_block" "$switch_block" "$nod_block" "$archive_block" "$closed_block" "$unused_block"; do
  wait_prompt "$block"
done
send_line "$agents_block" 'codex agents'
send_line "$switch_block" 'codex agents'
send_line "$nod_block" "codex --no-daemon resume $nod_id"
send_line "$archive_block" "codex resume $archive_id"
send_line "$closed_block" 'codex agents'
for block in "$agents_block" "$switch_block" "$nod_block" "$archive_block" "$closed_block"; do wait_calls "$block" 1; done
rx send-key -s "$session_id" -b "$closed_block" enter >/dev/null
wait_prompt "$closed_block"
send_line "$closed_block" 'exec zsh'
wait_prompt "$closed_block"
mv "$rollout_dir/rollout-2026-11-27T00-00-00-$archive_id.jsonl" "$test_home/.codex/archived_sessions/"
wait_screen() {
  attempt=0
  until rx capture -s "$session_id" -b "$1" --trim >"$test_dir/$3.txt" && rg -iq "$2" "$test_dir/$3.txt"; do
    attempt=$((attempt + 1)); [ "$attempt" -lt 100 ] || fail "missing $3"
    sleep 0.1
  done
}
wait_screen "$agents_block" 'agent command center|Agents|Find agent' codex-agents-before

# Navigate the real shared-server TUI by its displayed names. No prompt is
# submitted during either selection, and both rows have the identical cwd.
open_thread() (
  block=$1
  message=$2
  label=$3
  wait_screen "$block" "$message" "$label-picker"
  rx send-key -s "$session_id" -b "$block" up >/dev/null
  attempt=0
  until rx capture -s "$session_id" -b "$block" --trim >"$test_dir/$label-row.txt" && rg -q "›.*$message" "$test_dir/$label-row.txt"; do
    attempt=$((attempt + 1)); [ "$attempt" -le 12 ] || fail "could not highlight $label"
    rx send-key -s "$session_id" -b "$block" down >/dev/null
    sleep 0.15
  done
  rx send-key -s "$session_id" -b "$block" enter >/dev/null
  wait_screen "$block" "^› $message" "$label-open"
  title=$(rx block call -s "$session_id" -b "$block" title | jq -er '.title')
  pid=$(rx block call -s "$session_id" -b "$block" process | jq -er '.foreground.pid')
  TERM_PROGRAM=rex REX_SERVER="$server" GHOSTX_STATE_DIR="$state_dir" CODEX_HOME="$codex_home" \
    "$runtime/libexec/rex-codex-state" observe "$session_id" "$block" "$title" "$pid" >/dev/null || true
)
wait_selected() (
  attempt=0
  until jq -e --arg b "$1" --arg id "$2" '.blocks[$b].active and .blocks[$b].selected_session_id == $id' "$state_dir/rex-state.json" >/dev/null; do
    attempt=$((attempt + 1)); [ "$attempt" -lt 60 ] || fail "saved ID did not follow selection $2 in $1"
    sleep 0.1
  done
)
open_thread "$switch_block" 'ghostx offline hook test' agents-first
wait_selected "$switch_block" "$exact_id"
rx send-key -s "$session_id" -b "$switch_block" left >/dev/null
wait_screen "$switch_block" 'Agent command center' agents-between
open_thread "$switch_block" 'ghostx second selected thread' agents-second
wait_selected "$switch_block" "$selected_id"
cp "$state_dir/rex-state.json" "$test_dir/after-picker-switch.json"
send_line "$exact_block" "codex resume $exact_id"
wait_calls "$exact_block" 1
wait_screen "$exact_block" '^› ghostx offline hook test' codex-resume-before
cp "$state_dir/rex-state.json" "$test_dir/before-server-restart.json"

# Real server restart: layout IDs persist; commands are not replayed.
rex --autostart=false -S "$server" server stop >/dev/null
server_running=0
start_server >"$test_dir/server-after.json"
server_running=1
for block in "$exact_block" "$agents_block" "$switch_block" "$nod_block" "$direct_live"; do wait_calls "$block" 2; done
for block in "$closed_block" "$unused_block" "$archive_block"; do wait_prompt "$block"; done
assert_eq "$(wc -l < "$test_dir/argv/$closed_block.argv" | tr -d ' ')" 1
assert_eq "$(wc -l < "$test_dir/argv/$archive_block.argv" | tr -d ' ')" 1
[ ! -e "$test_dir/argv/$unused_block.argv" ] || fail 'unused shell opened Codex'
assert_replayed() {
  actual=$(tail -1 "$test_dir/argv/$1.argv" | tr '\t' ' ')
  assert_eq "$actual" "-c tui.terminal_title=[\"thread-id\"] $2"
}
assert_replayed "$exact_block" "-c check_for_update_on_startup=false resume $exact_id"
assert_replayed "$nod_block" "-c check_for_update_on_startup=false --no-daemon resume $nod_id"
assert_replayed "$agents_block" '-c check_for_update_on_startup=false agents'
assert_replayed "$switch_block" "-c check_for_update_on_startup=false resume $selected_id"
assert_replayed "$direct_live" "-c check_for_update_on_startup=false resume $nod_id"
assert_eq "$(wc -l < "$test_dir/argv/$direct_exit.argv" | tr -d ' ')" 1
rx send-key -s "$session_id" -b "$direct_live" enter >/dev/null
wait_prompt "$direct_live"
wait_screen "$exact_block" 'ghostx offline hook test' codex-resume-after
wait_screen "$agents_block" 'agent command center|Agents|Find agent' codex-agents-after
wait_screen "$switch_block" '^› ghostx second selected thread' codex-switched-after
# Starting with an explicit "resume A" can also switch to B in the TUI.
rx send-key -s "$session_id" -b "$exact_block" left >/dev/null
wait_screen "$exact_block" 'Agent command center' exact-between
open_thread "$exact_block" 'ghostx second selected thread' exact-second
wait_selected "$exact_block" "$selected_id"
cp "$state_dir/rex-state.json" "$test_dir/before-server-crash.json"
rx send-key -s "$session_id" -b "$nod_block" enter >/dev/null
wait_prompt "$nod_block"
send_line "$nod_block" 'exec zsh'
wait_prompt "$nod_block"
assert_eq "$(wc -l < "$test_dir/argv/$nod_block.argv" | tr -d ' ')" 2
rex --autostart=false -S "$server" session inspect "$session_id" --json >"$test_dir/view-after.json"
jq -e --arg b "$first_block" '[.windows[].layers[].blocks[].block_id] | index($b) != null' "$test_dir/view-after.json" >/dev/null || fail 'first pane ID changed'
jq -e --arg b "$second_block" '[.windows[].layers[].blocks[].block_id] | index($b) != null' "$test_dir/view-after.json" >/dev/null || fail 'second pane ID changed'
# Restored login may still be starting the shell when the server becomes ready.
attempt=0
while :; do
  rex --autostart=false -S "$server" block call -s "$session_id" -b "$first_block" process >"$test_dir/process-after.json"
  case $(jq -r '.foreground.name // ""' "$test_dir/process-after.json") in zsh|bash|fish|sh) break ;; esac
  attempt=$((attempt + 1))
  [ "$attempt" -lt 100 ] || fail 'restored shell did not become ready'
  sleep 0.05
done

# Use disposable transcripts; login startup can temporarily run other
# foreground commands, and preview must remain read-only throughout.
attempt=0
while :; do
  REX_SERVER="$server" GHOSTX_STATE_DIR="$state_dir" CODEX_HOME="$test_home/.codex" \
    "$runtime/libexec/rex-restore-preview" --json >"$test_dir/preview.json"
  jq -e --arg b "$first_block" '.records[] | select(.block_id == $b and .status == "manual-resume")' "$test_dir/preview.json" >/dev/null && break
  attempt=$((attempt + 1))
  [ "$attempt" -lt 40 ] || fail 'missing resumable candidate'
  sleep 0.1
done
jq -e --arg b "$second_block" '.records[] | select(.block_id == $b and .status == "missing-rollout")' "$test_dir/preview.json" >/dev/null || fail 'missing rollout not reported'
jq -e --arg b "$stale_block" '.records[] | select(.block_id == $b and .status == "block-missing")' "$test_dir/preview.json" >/dev/null || fail 'closed pane was recreated'
rex --autostart=false -S "$server" block call -s "$session_id" -b "$first_block" process >"$test_dir/process-after-preview.json"
assert_eq "$(jq -r '.child.pid' "$test_dir/process-after.json")" "$(jq -r '.child.pid' "$test_dir/process-after-preview.json")"

# A shell whose cwd has changed must not be offered a command for the old cwd.
invoke_hook "$first_block" "$fork_id" UserPromptSubmit ''
/usr/bin/perl -MJSON::PP -e 'local $/; my $p=shift; open my $f,"<",$p or die $!; my $x=decode_json(<$f>); close $f; $x->{blocks}{$ARGV[0]}{cwd}=$ARGV[1]; open my $o,">",$p or die $!; print $o encode_json($x); close $o' \
  "$state_dir/rex-state.json" "$first_block" "$test_dir"
REX_SERVER="$server" GHOSTX_STATE_DIR="$state_dir" CODEX_HOME="$test_home/.codex" \
  "$runtime/libexec/rex-restore-preview" --json >"$test_dir/preview-cwd-mismatch.json"
jq -e --arg b "$first_block" '.records[] | select(.block_id == $b and .status == "cwd-mismatch")' "$test_dir/preview-cwd-mismatch.json" >/dev/null || fail 'wrong cwd not reported'

# Crash the isolated server after it has persisted this layout. Validate
# both the startup PID and this test's unique socket in the process argv.
rx server status --json >"$test_dir/server-to-crash.json"
crash_pid=$(jq -er '.pid | numbers | select(. > 1)' "$test_dir/server-to-crash.json")
assert_eq "$crash_pid" "$(jq -er '.pid' "$test_dir/server-after.json")"
ps -p "$crash_pid" -o command= | rg -Fq -- "--listen $server" || fail 'unexpected server PID or socket'
kill -KILL "$crash_pid"
server_running=0
start_server >"$test_dir/server-after-crash.json"
wait_calls "$exact_block" 3
wait_calls "$agents_block" 3
wait_calls "$switch_block" 3
wait_prompt "$closed_block"
wait_prompt "$nod_block"
assert_eq "$(wc -l < "$test_dir/argv/$closed_block.argv" | tr -d ' ')" 1
assert_eq "$(wc -l < "$test_dir/argv/$nod_block.argv" | tr -d ' ')" 2
assert_eq "$(wc -l < "$test_dir/argv/$direct_live.argv" | tr -d ' ')" 2
assert_eq "$(wc -l < "$test_dir/argv/$direct_exit.argv" | tr -d ' ')" 1
assert_replayed "$exact_block" "-c check_for_update_on_startup=false resume $selected_id"
wait_screen "$exact_block" '^› ghostx second selected thread' codex-resume-after-crash
wait_screen "$agents_block" 'agent command center' codex-agents-after-crash
wait_screen "$switch_block" '^› ghostx second selected thread' codex-switched-after-crash

# Restore the very same native Rex snapshot onto another local socket. Rex
# retains the pane UUIDs; its new socket must have no automatic command.
rex --autostart=false -S "$server" server stop >/dev/null
server_running=0
original_server=$server
server="unix://$test_dir/alternate.sock"
start_server >"$test_dir/alternate-server.json"
# Rex namespaces snapshots per endpoint under its state directory. Clone the
# stopped fixture snapshot so the alternate endpoint has the same block IDs.
rx server stop >/dev/null
server_running=0
original_log=$(jq -er '.log_path' "$test_dir/server-before.json")
alternate_log=$(jq -er '.log_path' "$test_dir/alternate-server.json")
cp -R "${original_log%.log}/snapshot/." "${alternate_log%.log}/snapshot/"
start_server >"$test_dir/alternate-server-cloned.json"
wait_prompt "$exact_block"
wait_prompt "$agents_block"
assert_eq "$(wc -l < "$test_dir/argv/$exact_block.argv" | tr -d ' ')" 3
assert_eq "$(wc -l < "$test_dir/argv/$agents_block.argv" | tr -d ' ')" 3
rx server stop >/dev/null
server_running=0
server=$original_server
if REX_SERVER="$server" GHOSTX_STATE_DIR="$state_dir" CODEX_HOME="$test_home/.codex" \
  "$runtime/libexec/rex-restore-preview" --json >"$test_dir/offline-preview.json" 2>"$test_dir/offline-preview.err"; then
  fail 'offline preview unexpectedly succeeded'
fi
if rex --autostart=false -S "$server" server status --json >/dev/null 2>&1; then
  fail 'offline preview started a Rex server'
fi

printf 'ok\nArtifacts: %s\n' "$test_dir"
