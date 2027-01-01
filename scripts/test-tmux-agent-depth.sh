#!/usr/bin/env bash
# Behavioural tests for claude/hooks/tmux-agent-depth.sh. Drives the hook the way
# Claude Code does - JSON on stdin, TMUX_PANE in the environment - and asserts on
# the resulting state directory.
set -euo pipefail
# This suite exercises legacy markers; shared evidence has separate isolated coverage.
export TMUX_AGENT_OBSERVATION_BIN=/dev/null

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
hook="$repo_root/claude/hooks/tmux-agent-depth.sh"

test_home="$(mktemp -d /tmp/tmux-agent-depth-test-XXXXXX)"
TMUX_LLM_STATE_HOME="$test_home/state"
export TMUX_LLM_STATE_HOME
# This suite stubs tmux; completion has real private-server coverage in the status suite.
export TMUX_LLM_STATUS_BIN=/dev/null
trap 'rm -rf "$test_home"' EXIT

# Every run records notifications instead of raising them, and never asks the live
# tmux server where a pane is: a stub answers with a fixed session and window.
fake_bin="$test_home/bin"
mkdir -p "$fake_bin"
NOTIFY_LOG="$test_home/notify.log"
: > "$NOTIFY_LOG"
cat > "$fake_bin/record-notify" <<REC
#!/usr/bin/env bash
printf '%s\x1f%s\n' "\$1" "\$2" >> "$NOTIFY_LOG"
REC
printf '#!/usr/bin/env bash\nprintf "Sess › Win\\n"\n' > "$fake_bin/tmux"
chmod +x "$fake_bin/record-notify" "$fake_bin/tmux"
export PATH="$fake_bin:$PATH" TMUX_LLM_NOTIFY_CMD="$fake_bin/record-notify"

failures=0
check() {
  local label="$1" want="$2" got="$3"
  if [[ "$want" == "$got" ]]; then
    printf '  ok   %s\n' "$label"
  else
    printf '  FAIL %s\n       want: [%s]\n       got:  [%s]\n' "$label" "$want" "$got" >&2
    failures=$((failures + 1))
  fi
}

# Fire one hook event the way Claude Code would.
fire() {
  local event="$1" agent="${2:-}" pane="${3:-%9}"
  printf '{"hook_event_name":"%s","agent_id":"%s"}' "$event" "$agent" \
    | TMUX_PANE="$pane" "$hook"
}

# Fire a SessionStart/SessionEnd with a .source field, the way auto-compaction does.
fire_with_source() {
  local event="$1" source="$2" pane="${3:-%9}"
  printf '{"hook_event_name":"%s","source":"%s"}' "$event" "$source" \
    | TMUX_PANE="$pane" "$hook"
}

# nullglob stays OFF deliberately: with it on, an empty dir yields an empty array
# and `${f[0]}` is unbound under `set -u`. Unset, the glob stays literal and the
# -e test fails cleanly.
count() {
  local pane="${1:-9}"
  local dir="$TMUX_LLM_STATE_HOME/panes/$pane.agents"
  local -a f=("$dir"/*)
  if [[ -e "${f[0]}" ]]; then printf '%d' "${#f[@]}"; else printf '0'; fi
}

# Fire a lead-agent event: no agent_id key at all, which is what separates the
# main agent's turn events from a subagent's on the same pane.
fire_lead() {
  local event="$1" pane="${2:-%9}"
  printf '{"hook_event_name":"%s"}' "$event" | TMUX_PANE="$pane" "$hook"
}

busy_file() { printf '%s' "$TMUX_LLM_STATE_HOME/panes/${1:-9}.busy"; }
busy_state() {
  if [[ -f "$(busy_file "${1:-9}")" ]]; then printf 'busy'; else printf 'idle'; fi
}
# Unparameterised, unlike its siblings: only the default pane's stamp is ever
# read, and an unused parameter trips SC2120 on the shellcheck CI runs.
busy_stamp() { cat "$(busy_file)" 2>/dev/null || printf '0'; }

fire SubagentStart alpha
check "start creates one file" "1" "$(count)"

fire SubagentStart beta
check "second agent adds a file" "2" "$(count)"

# A duplicate Start must not inflate the count, or a retried hook double-counts.
fire SubagentStart beta
check "duplicate start is idempotent" "2" "$(count)"

fire SubagentStop beta
check "stop removes only its own agent" "1" "$(count)"

# An unmatched Stop must not disturb the others.
fire SubagentStop never-started
check "unknown stop is a no-op" "1" "$(count)"

fire SessionStart
check "session start wipes the pane" "0" "$(count)"

fire SubagentStart gamma
fire SessionEnd
check "session end wipes the pane" "0" "$(count)"

# --- SessionStart source gating: auto-compaction fires mid-turn with agents
# still in flight, so it must not wipe. startup/clear/unknown still wipe. -----
fire SubagentStart kept
fire_with_source SessionStart compact
check "compact source does not wipe" "1" "$(count)"

fire_with_source SessionStart resume
check "resume source does not wipe" "1" "$(count)"

fire_with_source SessionStart startup
check "startup source still wipes" "0" "$(count)"

fire SubagentStart kept2
fire_with_source SessionStart clear
check "clear source still wipes" "0" "$(count)"

fire SubagentStart kept3
fire_with_source SessionStart ''
check "missing source wipes conservatively" "0" "$(count)"

# --- busy marker: the lead pane's working state -------------------------------
# Claude Code no longer animates its terminal title, so "a turn is running" can
# only come from here. UserPromptSubmit opens the turn, Stop closes it.
fire_lead SessionEnd
check "busy starts clear" "idle" "$(busy_state)"

fire_lead UserPromptSubmit
check "prompt submit marks the pane busy" "busy" "$(busy_state)"
check "busy marker stores an epoch stamp" "epoch" \
  "$(if [[ "$(busy_stamp)" =~ ^[0-9]{10,}$ ]]; then printf 'epoch'; else printf 'no'; fi)"

# A resolved tool batch is the heartbeat that keeps a long turn from ageing out
# of the freshness window.
printf '%s' "$(( $(busy_stamp) - 5000 ))" > "$(busy_file)"
stale_stamp="$(busy_stamp)"
fire_lead PostToolBatch
check "tool batch refreshes the stamp" "refreshed" \
  "$(if (( $(busy_stamp) > stale_stamp )); then printf 'refreshed'; else printf 'stale'; fi)"

fire_lead Stop
check "stop clears busy" "idle" "$(busy_state)"

fire_lead UserPromptSubmit
fire_lead StopFailure
check "stop failure is also a turn end" "idle" "$(busy_state)"

# A subagent finishing must not end the lead's turn: subagents inherit the same
# TMUX_PANE, so the agent_id is the only thing separating them.
fire_lead UserPromptSubmit
fire Stop some-subagent
check "a subagent's stop leaves the lead busy" "busy" "$(busy_state)"

# Compaction fires mid-turn; wiping busy there strands a working pane at idle.
fire_with_source SessionStart compact
check "compact keeps busy" "busy" "$(busy_state)"

fire_with_source SessionStart resume
check "resume keeps busy" "busy" "$(busy_state)"

fire_with_source SessionStart startup
check "startup clears busy" "idle" "$(busy_state)"

fire_lead UserPromptSubmit
fire_lead SessionEnd
check "session end clears busy" "idle" "$(busy_state)"

# Busy is per-pane, like depth.
fire_lead UserPromptSubmit '%7'
check "busy is scoped to its own pane" "idle" "$(busy_state 9)"
check "the seeded pane is busy" "busy" "$(busy_state 7)"
fire_lead SessionEnd '%7'

# --- guards: the hook must never disturb a session --------------------------
# Seed pane 7 with an agent, then fire on pane 9, then assert pane 7 is untouched.
fire SubagentStart seeded-agent '%7'
check "can seed another pane" "1" "$(count 7)"

fire SubagentStart isolated '%9'
check "another pane is untouched" "1" "$(count 7)"

# Outside tmux there is no pane to key on, so the hook must do nothing.
# `|| true` throughout: `set -e` would abort the run instead of reporting a FAIL.
out="$(printf '{"hook_event_name":"SubagentStart","agent_id":"x"}' | env -u TMUX_PANE "$hook" 2>&1 || true)"
check "no TMUX_PANE is a silent no-op" "" "$out"

# Garbage input must exit 0 with silent stderr, or it lands in the transcript.
err="$(printf 'not json at all' | TMUX_PANE='%9' "$hook" 2>&1 >/dev/null || true)"
check "garbage stdin is silent" "" "$err"

rc=0
printf 'not json at all' | TMUX_PANE='%9' "$hook" >/dev/null 2>&1 || rc=$?
check "garbage stdin exits 0" "0" "$rc"

# --- blocked: a permission or question prompt parks the turn on you -----------
fire_notification() {
  printf '{"hook_event_name":"Notification","notification_type":"%s"}' "$1" \
    | TMUX_PANE="${2:-%9}" "$hook"
}
needs_state() {
  if [[ -f "$TMUX_LLM_STATE_HOME/panes/9.needs" ]]; then printf 'blocked'; else printf 'clear'; fi
}

fire_notification permission_prompt
check "permission prompt marks blocked" "blocked" "$(needs_state)"
fire_lead PostToolBatch
check "tool batch after approval clears blocked" "clear" "$(needs_state)"
fire_notification idle_prompt
check "idle prompt is not blocked" "clear" "$(needs_state)"
fire_notification elicitation_dialog
check "question prompt marks blocked" "blocked" "$(needs_state)"
fire_lead UserPromptSubmit
check "typing a prompt clears blocked" "clear" "$(needs_state)"
fire_notification permission_prompt
fire Stop sub1
check "subagent stop keeps lead blocked" "blocked" "$(needs_state)"
fire_lead Stop
check "lead stop clears blocked" "clear" "$(needs_state)"
fire_notification permission_prompt
fire_lead SessionEnd
check "session end clears blocked" "clear" "$(needs_state)"

# --- a newly parked pane raises one desktop notification -----------------------
# The notifier runs in the background, so wait for it rather than racing it.
notified() {
  local n
  for (( n = 0; n < 40; n++ )); do
    (( $(grep -c . "$NOTIFY_LOG") >= $1 )) && break
    sleep 0.05
  done
  sleep 0.2
  grep -c . "$NOTIFY_LOG" || true
}
fire_message() {
  jq -nc --arg t "$1" --arg m "$2" '{hook_event_name:"Notification",notification_type:$t,message:$m}' \
    | TMUX_PANE=%9 "$hook"
}
NOTIFY_LOG="$test_home/scenario-notify.log"
cat > "$fake_bin/scenario-notify" <<REC
#!/usr/bin/env bash
printf '%s\x1f%s\n' "\$1" "\$2" >> "$NOTIFY_LOG"
REC
chmod +x "$fake_bin/scenario-notify"
export TMUX_LLM_NOTIFY_CMD="$fake_bin/scenario-notify"
: > "$NOTIFY_LOG"
fire_message permission_prompt 'Claude needs your permission to use "Bash"'
check "a new prompt notifies once" "1" "$(notified 1)"
check "the title names the session and window" "Claude needs you · Sess › Win" "$(cut -d$'\x1f' -f1 "$NOTIFY_LOG")"
check "the body is Claude's message, quotes intact" 'Claude needs your permission to use "Bash"' \
  "$(cut -d$'\x1f' -f2 "$NOTIFY_LOG")"
fire_message elicitation_dialog 'A question'
check "a second prompt while parked does not notify again" "1" "$(notified 2)"
fire_lead PostToolBatch
fire_message idle_prompt 'Claude is waiting for your input'
check "an idle prompt does not notify" "1" "$(notified 2)"
TMUX_LLM_NOTIFY=0 fire_message permission_prompt 'muted'
check "TMUX_LLM_NOTIFY=0 mutes it" "1" "$(notified 2)"
fire_lead PostToolBatch

# --- one subagent's tool batch must not clear another subagent's prompt ------
printf '{"hook_event_name":"Notification","notification_type":"permission_prompt","agent_id":"a1"}' \
  | TMUX_PANE=%9 "$hook"
fire PostToolBatch b2
check "another agent's tool batch keeps blocked" "blocked" "$(needs_state)"
fire PostToolBatch a1
check "the blocked agent's own tool batch clears" "clear" "$(needs_state)"
fire_notification permission_prompt
fire PostToolBatch b2
check "a subagent's tool batch keeps the lead blocked" "blocked" "$(needs_state)"
fire_lead PostToolBatch
check "the lead's tool batch clears the lead" "clear" "$(needs_state)"
fire_notification permission_prompt
fire_with_source SessionStart resume
check "resume clears a stale prompt" "clear" "$(needs_state)"

# --- a permission request names its agent; the notification after it does not ---
fire_prompt() {  # prompt text
  jq -nc --arg p "$1" '{hook_event_name:"UserPromptSubmit",prompt:$p}' | TMUX_PANE=%9 "$hook"
}
# What Claude Code 2.1.358 sends when a background subagent finishes.
fire_task_result() { fire_prompt $'<task-notification>\n<status>completed</status>'; }
fire_lead UserPromptSubmit
fire PermissionRequest a1
check "a request alone does not mark blocked" "clear" "$(needs_state)"
fire_notification permission_prompt
check "the notification after it marks blocked" "blocked" "$(needs_state)"
fire PostToolBatch b2
fire_lead PostToolBatch
check "the lead and other subagents keep a subagent's prompt" "blocked" "$(needs_state)"
fire PostToolBatch a1
check "the asking subagent's tool batch clears its prompt" "clear" "$(needs_state)"
fire PermissionRequest a1
fire_notification permission_prompt
fire SubagentStop a1
check "the asking subagent's end clears its prompt" "clear" "$(needs_state)"
fire PermissionRequest a1
fire PermissionRequest b2
fire_notification permission_prompt
fire PostToolBatch b2
check "the second asker does not replace the first" "blocked" "$(needs_state)"
fire PostToolBatch a1
check "both answers clear blocked" "clear" "$(needs_state)"
fire PermissionRequest a1
fire PostToolBatch a1
fire_lead PermissionRequest
fire_notification permission_prompt
fire_lead PostToolBatch
check "a request that was allowed without a prompt leaves no asker" "clear" "$(needs_state)"
fire PermissionRequest a1
fire PermissionRequest b2
fire_notification permission_prompt
fire PostToolBatch a1
check "a queued prompt keeps blocked" "blocked" "$(needs_state)"
fire_notification permission_prompt
fire PostToolBatch b2
check "the last answer clears blocked" "clear" "$(needs_state)"
fire_lead PermissionRequest
fire_notification permission_prompt
fire PostToolBatch b2
fire SubagentStop b2
check "a subagent keeps a lead request blocked" "blocked" "$(needs_state)"
fire_lead PostToolBatch
check "the lead's tool batch clears its request" "clear" "$(needs_state)"
fire PermissionRequest a1
fire_notification permission_prompt
fire_notification elicitation_dialog
fire PostToolBatch a1
check "a question behind a subagent's prompt keeps blocked" "blocked" "$(needs_state)"
fire_lead PostToolBatch
check "answering that question clears blocked" "clear" "$(needs_state)"
fire PermissionRequest a1
fire_notification permission_prompt
fire_task_result
check "a finished subagent keeps another's prompt" "blocked" "$(needs_state)"
fire_prompt 'What is a <task-notification>?'
check "a typed prompt with text clears a subagent's prompt" "clear" "$(needs_state)"
fire_notification permission_prompt
fire_task_result
check "without a request, a task result clears as before" "clear" "$(needs_state)"
fire PermissionRequest a1
fire_notification permission_prompt
fire_lead UserPromptSubmit
check "a typed prompt clears a subagent's prompt" "clear" "$(needs_state)"
fire_notification permission_prompt
fire_lead PostToolBatch
check "a typed prompt also forgets the request" "clear" "$(needs_state)"
fire PermissionRequest a1
fire_notification permission_prompt
printf '{"hook_event_name":"Stop","last_assistant_message":"Merge it?"}' | TMUX_PANE=%9 "$hook"
fire PostToolBatch a1
check "a handback behind a subagent's prompt keeps blocked" "blocked" "$(needs_state)"
fire_lead UserPromptSubmit
check "replying to it clears blocked" "clear" "$(needs_state)"
fire PermissionRequest ../../escape
check "a request cannot write outside the pane's state" "escape" \
  "$(ls "$TMUX_LLM_STATE_HOME/panes/9.asks")"
# Output from this event can answer the prompt, so it must stay silent and exit 0.
for payload in '{"hook_event_name":"PermissionRequest","agent_id":"a1","tool_name":"Bash"}' \
  '{"hook_event_name":"PermissionRequest","agent_id":{"x":1},"tool_input":[]}' \
  '{"hook_event_name":"PermissionRequest"' ''; do
  rc=0
  out="$(printf '%s' "$payload" | TMUX_PANE=%9 "$hook" 2>&1)" || rc=$?
  check "a request hook never answers the prompt: ${payload:0:60}" "0:" "$rc:$out"
done
blocked_home="$test_home/not-a-directory"
: > "$blocked_home"
rc=0
out="$(printf '{"hook_event_name":"PermissionRequest","agent_id":"a1"}' \
  | TMUX_LLM_STATE_HOME="$blocked_home" TMUX_PANE=%9 "$hook" 2>&1)" || rc=$?
check "nor when its state cannot be written" "0:" "$rc:$out"
fire_lead SessionEnd
check "session end forgets requests" "absent" \
  "$(if [[ -e "$TMUX_LLM_STATE_HOME/panes/9.asks" ]]; then printf 'present'; else printf 'absent'; fi)"

# --- Esc ends the lead's turn, and only the lead's -----------------------------
# Captured from Claude Code 2.1.358, without ids and paths. It never carries an agent_id.
fire_interrupt() {  # reason [agent_id]
  jq -nc --arg r "$1" --arg a "${2:-}" \
    '{hook_event_name:"Interrupt",source:"user",reason:$r,via:"terminal"} + (if $a == "" then {} else {agent_id:$a} end)' \
    | TMUX_PANE=%9 "$hook"
}
fire_lead UserPromptSubmit
fire SubagentStart bg1
fire_interrupt stop
check "Esc during a turn clears busy" "idle" "$(busy_state)"
check "Esc keeps a background subagent" "1" "$(count)"
fire SubagentStop bg1
fire_lead UserPromptSubmit
fire_notification permission_prompt
fire_interrupt permission_denied sub1
check "a subagent's interrupt keeps the lead busy" "busy" "$(busy_state)"
check "a subagent's interrupt keeps the lead blocked" "blocked" "$(needs_state)"
fire_interrupt permission_denied
check "Esc at a prompt clears blocked" "clear" "$(needs_state)"
check "Esc at a prompt clears busy" "idle" "$(busy_state)"
fire_notification elicitation_url_dialog
check "a URL prompt marks blocked" "blocked" "$(needs_state)"
fire_lead PostToolBatch
check "answering a URL prompt clears it" "clear" "$(needs_state)"
fire_lead Stop

# --- handback: a turn that ends on a question is parked on you -----------------
fire_stop_msg() {  # message [agent_id]
  jq -nc --arg m "$1" --arg a "${2:-}" \
    '{hook_event_name:"Stop",last_assistant_message:$m} + (if $a == "" then {} else {agent_id:$a} end)' \
    | TMUX_PANE=%9 "$hook"
}
: > "$NOTIFY_LOG"
fire_stop_msg $'Pushed the branch.\n\nWant me to open the PR against main?'
check "a closing question marks blocked" "blocked" "$(needs_state)"
check "a handback notifies once" "1" "$(notified 1)"
check "the handback body is the question" "Want me to open the PR against main?" \
  "$(cut -d$'\x1f' -f2 "$NOTIFY_LOG")"
fire_lead UserPromptSubmit
check "replying clears a handback" "clear" "$(needs_state)"
fire_stop_msg $'Should I check X?\n\nDone. Next step: run the suite.'
check "a question before the last paragraph is not a handback" "clear" "$(needs_state)"
fire_stop_msg $'Tests pass.\n\n**Merge it?**\n'
check "markdown and trailing whitespace around the question still count" "blocked" "$(needs_state)"
fire_lead UserPromptSubmit
fire_stop_msg 'Any objections?' sub1
check "a subagent's closing question is not the lead's handback" "clear" "$(needs_state)"
fire_lead Stop
check "a stop with no message is not a handback" "clear" "$(needs_state)"
TMUX_LLM_HANDBACK=0 fire_stop_msg 'Ship it?'
check "TMUX_LLM_HANDBACK=0 disables it" "clear" "$(needs_state)"

# --- the shared helper learns that a question closed the turn, never its text ---
HELPER_LOG="$test_home/helper.log"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$HELPER_LOG" > "$fake_bin/record-helper"
chmod +x "$fake_bin/record-helper"
export TMUX_AGENT_OBSERVATION_BIN="$fake_bin/record-helper"
helper_args() { cat "$HELPER_LOG"; : > "$HELPER_LOG"; }
: > "$HELPER_LOG"
fire_stop_msg 'Ship it?'
check "a closing question reaches the helper as a flag only" \
  "observe --event Stop --session  --agent  --notification closing_question --prompt " "$(helper_args)"
TMUX_LLM_HANDBACK=0 fire_stop_msg 'Ship it?'
check "TMUX_LLM_HANDBACK=0 sends no flag" \
  "observe --event Stop --session  --agent  --notification  --prompt " "$(helper_args)"
fire_stop_msg 'Ship it?' sub1
check "a subagent's question sends no flag" \
  "observe --event Stop --session  --agent sub1 --notification  --prompt " "$(helper_args)"

printf '{"hook_event_name":"PermissionRequest","agent_id":"sub1","tool_name":"Bash","tool_input":{"command":"SECRET"}}' | TMUX_PANE=%9 "$hook"
check "a request reaches the helper with its agent, never its input" \
  "observe --event PermissionRequest --session  --agent sub1 --notification  --prompt " "$(helper_args)"

fire_task_result
check "a task result reaches the helper as a flag only" \
  "observe --event UserPromptSubmit --session  --agent  --notification task_notification --prompt " "$(helper_args)"
fire_prompt 'Ship it'
check "a typed prompt sends no flag" \
  "observe --event UserPromptSubmit --session  --agent  --notification  --prompt " "$(helper_args)"
printf '{"hook_event_name":"Interrupt","prompt_id":"p-1"}' | TMUX_PANE=%9 "$hook"
check "an interrupt tells the helper which prompt it ended" \
  "observe --event Interrupt --session  --agent  --notification  --prompt p-1" "$(helper_args)"

if (( failures > 0 )); then
  printf 'test-tmux-agent-depth: %d failure(s)\n' "$failures" >&2
  exit 1
fi

printf 'test-tmux-agent-depth: all checks passed\n'
