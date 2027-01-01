#!/usr/bin/env bash
# Publishes two per-pane facts the tmux status bar cannot see for itself: how
# many subagents are in flight, and whether a turn is running at all. The second
# exists because Claude Code stopped animating its terminal title - a thinking
# pane and an idle one now look identical from the outside.
#
# One file per agent rather than a counter: a parallel fan-out fires many
# SubagentStart hooks concurrently, and read-modify-write on a shared counter
# loses increments exactly when the fan-out is largest. Always exits 0 and stays
# silent - SubagentStart surfaces hook stderr in the transcript.
set -uo pipefail

# No pane to key on means we are not in tmux and there is nothing to track.
[[ -n "${TMUX_PANE:-}" ]] || exit 0
# tmux always sets this, but it flows into an rm -rf path below, so verify it.
[[ "${TMUX_PANE#%}" =~ ^[0-9]+$ ]] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

STATE_HOME="${TMUX_LLM_STATE_HOME:-${HOME:-}/.local/state/tmux-llm}"
AGENT_DIR="$STATE_HOME/panes/${TMUX_PANE#%}.agents"
BUSY_FILE="$STATE_HOME/panes/${TMUX_PANE#%}.busy"
NEEDS_FILE="$STATE_HOME/panes/${TMUX_PANE#%}.needs"
# One file per agent with an unanswered permission request, for the same reason as AGENT_DIR.
ASK_DIR="$STATE_HOME/panes/${TMUX_PANE#%}.asks"

# The reader ages the marker out, so write the time rather than just touching the
# file: a crash, or Esc without the Interrupt hook, sends no closing event.
mark_busy() {
  mkdir -p "${BUSY_FILE%/*}" 2>/dev/null || return 0
  printf '%s' "$(date +%s)" > "$BUSY_FILE" 2>/dev/null || true
}

has_asks() { [[ -n "$(ls -A "$ASK_DIR" 2>/dev/null)" ]]; }

record_ask() {
  mkdir -p "$ASK_DIR" 2>/dev/null || return 0
  { : > "$ASK_DIR/$asker"; } 2>/dev/null || true
}

# The first line says whose prompt it is, so one subagent's tool batch cannot clear
# another's: an agent id, empty for the lead, or * for every agent in ASK_DIR.
clear_needs_if_mine() {
  local owner=''
  rm -f "$ASK_DIR/$asker" 2>/dev/null || true
  [[ -f "$NEEDS_FILE" ]] || return 0
  read -r owner < "$NEEDS_FILE" 2>/dev/null || true
  if [[ "$owner" == '*' ]]; then
    has_asks || rm -f "$NEEDS_FILE" 2>/dev/null
  elif [[ "$owner" == "$subagent" ]]; then
    rm -f "$NEEDS_FILE" 2>/dev/null
  fi
  return 0
}

clear_needs() {
  rm -rf "$ASK_DIR" 2>/dev/null || true
  rm -f "$NEEDS_FILE" 2>/dev/null || true
}

# A prompt parks its turn silently in whatever pane it is in, so say so outside tmux
# too. Backgrounded: the hook has a 5s budget and must not wait on the notifier.
notify() {  # title body
  [[ "${TMUX_LLM_NOTIFY:-1}" != 0 ]] || return 0
  if [[ -n "${TMUX_LLM_NOTIFY_CMD:-}" ]]; then
    ("$TMUX_LLM_NOTIFY_CMD" "$1" "$2" </dev/null >/dev/null 2>&1 &)
  elif command -v osascript >/dev/null 2>&1; then
    # Passed as argv, never spliced into the script: the body is upstream text.
    (osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
      -e 'end run' "$1" "$2" </dev/null >/dev/null 2>&1 &)
  fi
}

# A lead turn that ends on a question is parked on you as surely as a prompt is,
# but it ends as a plain Stop. Only the last paragraph counts: replies end with a next step.
closing_question() {
  [[ "${TMUX_LLM_HANDBACK:-1}" != 0 ]] || return 0
  printf '%s' "$payload" | jq -r '
    (.last_assistant_message // "") | if type == "string" then . else "" end
    | [splits("\n\\s*\n")] | map(select(test("\\S"))) | (last // "")
    | gsub("\\s+"; " ") | sub("^[\\s*_`>]+"; "") | sub("[\\s*_`)]+$"; "")
    | if test("\\?$") then .[0:200] else "" end' 2>/dev/null || true
}

mark_handback() {
  [[ -n "$question" ]] || return 0
  mkdir -p "${NEEDS_FILE%/*}" 2>/dev/null || return 0
  # Empty owner line marks it as the lead's, so the lead's next tool batch clears it.
  # A subagent's open prompt must survive that, so then the lead joins the askers.
  local owner=''
  if has_asks; then record_ask; owner='*'; fi
  printf '%s\n%s\n' "$owner" "$question" > "$NEEDS_FILE" 2>/dev/null || true
  where="$(tmux display-message -p -t "$TMUX_PANE" '#{session_name} › #{window_name}' 2>/dev/null || true)"
  notify "Your turn · ${where:-pane $TMUX_PANE}" "$question"
}

payload="$(cat 2>/dev/null || true)"
# One jq call for all eight fields, joined on 0x1F not tab: `read` treats tab as
# IFS whitespace and collapses empty fields regardless of how IFS is set, which
# would misparse an absent .source. Garbage payload -> jq fails silently -> no-op.
# `subagent` uses agent_id/subagent_id, never tool_use_id: it decides whether a
# turn-ending event belongs to the lead, and a tool_use_id would answer that wrong.
event="" agent="" source="" subagent="" ntype="" message="" session="" prompt=""
IFS=$'\x1f' read -r event agent source subagent ntype message session prompt < <(
  printf '%s' "$payload" | jq -r \
    '[(.hook_event_name // ""), (.agent_id // .subagent_id // .tool_use_id // ""), (.source // ""), (.agent_id // .subagent_id // ""), (.notification_type // (if .hook_event_name == "UserPromptSubmit" and ((.prompt | strings) // "" | startswith("<task-notification>")) then "task_notification" else "" end)), ((.message // "") | gsub("[\n\u001f]"; " ")), ((.session_id // "", .prompt_id // "") | if type == "string" and test("^[A-Za-z0-9_-]+$") then . else "" end)] | join("\u001f")' \
    2>/dev/null || true
)

# Worked out before the shared helper runs: it needs to know that a question
# closed the turn, in the same Stop event, but never what the question says.
question="" hint="$ntype"
if [[ "$event" == Stop ]]; then
  hint=""
  [[ -n "$subagent" ]] || question="$(closing_question)"
  [[ -z "$question" ]] || hint=closing_question
fi

# Publish only normalized lifecycle fields to the shared observation store.
# This helper validates ancestry/session/generation itself; no message text crosses.
observation_bin="${TMUX_AGENT_OBSERVATION_BIN:-${HOME:-}/.local/bin/tmux-agent-observation}"
if [[ -x "$observation_bin" ]]; then
  "$observation_bin" observe --event "$event" --session "$session" \
    --agent "$subagent" --notification "$hint" --prompt "$prompt" >/dev/null 2>&1 || true
fi

# The installed status helper owns pane-local completion evidence. Older installs
# retain their existing lifecycle behavior until the helper is upgraded too.
# Interrupt stays out: a message queued before Esc runs with no new UserPromptSubmit,
# so clearing the turn record here would lose that turn's completion.
if [[ -z "$subagent" ]] && [[ "$event" == SessionStart || "$event" == SessionEnd ||
    "$event" == UserPromptSubmit || "$event" == PostToolBatch || "$event" == Stop || "$event" == StopFailure ]]; then
  status_bin="${TMUX_LLM_STATUS_BIN:-${HOME:-}/.local/bin/tmux-llm-status}"
  if [[ -x "$status_bin" ]]; then
    "$status_bin" observe "$event" "$session" >/dev/null 2>&1 || true
  fi
fi

# Ids are opaque upstream values that become filenames, so keep only characters
# that cannot escape the directory.
agent="$(printf '%s' "$agent" | tr -cd 'A-Za-z0-9_-')"
# The + cannot occur in a cleaned id, so no subagent can take the lead's name.
asker="$(printf '%s' "$subagent" | tr -cd 'A-Za-z0-9_-')"
asker="${asker:-+lead}"

case "$event" in
  SubagentStart)
    [[ -n "$agent" ]] || exit 0
    mkdir -p "$AGENT_DIR" 2>/dev/null || exit 0
    : > "$AGENT_DIR/$agent" 2>/dev/null || true
    ;;
  SubagentStop)
    [[ -n "$agent" ]] || exit 0
    rm -f "$AGENT_DIR/$agent" 2>/dev/null || true
    [[ -z "$subagent" ]] || clear_needs_if_mine
    ;;
  UserPromptSubmit)
    mark_busy
    # A finished subagent's result also arrives as a prompt, but you typed nothing, so
    # another subagent's prompt can still be open.
    if [[ "$ntype" == task_notification ]]; then clear_needs_if_mine; else clear_needs; fi
    ;;
  PostToolBatch)
    # Heartbeat. Without it a turn longer than the reader's freshness window
    # would age out mid-work and drop back to the idle marker.
    mark_busy
    clear_needs_if_mine
    ;;
  PermissionRequest)
    # Output here can answer the prompt, so only record who asked. A rule can still
    # allow the call, so the notification, not this event, marks the pane.
    record_ask
    ;;
  Notification)
    # Only prompts that park the turn count; idle_prompt fires for every finished session.
    case "$ntype" in
      permission_prompt | elicitation_dialog | elicitation_url_dialog)
        # Only a newly parked pane notifies, so a burst of prompts raises one alert.
        fresh=1; [[ -f "$NEEDS_FILE" ]] && fresh=0
        mkdir -p "${NEEDS_FILE%/*}" 2>/dev/null || exit 0
        owner="$subagent"
        if has_asks; then
          # Only a permission prompt sends a request first; anything else joins here.
          [[ "$ntype" == permission_prompt ]] || record_ask
          owner='*'
        fi
        printf '%s\n' "$owner" > "$NEEDS_FILE" 2>/dev/null || true
        if (( fresh )); then
          where="$(tmux display-message -p -t "$TMUX_PANE" '#{session_name} › #{window_name}' 2>/dev/null || true)"
          notify "Claude needs you · ${where:-pane $TMUX_PANE}" "${message:-Waiting on a prompt}"
        fi
        ;;
    esac
    ;;
  Stop | StopFailure | Interrupt)
    # Subagents share the lead's TMUX_PANE, so an agent_id here means someone
    # else's turn ended, not this pane's.
    [[ -n "$subagent" ]] || rm -f "$BUSY_FILE" 2>/dev/null || true
    clear_needs_if_mine
    [[ "$event" == Stop && -z "$subagent" ]] && mark_handback
    ;;
  SessionStart)
    # compact/resume fire mid-turn with agents still in flight; wiping here
    # would strand a busy pane at idle forever, since surviving agents only
    # ever fire SubagentStop.
    # No prompt survives a restart, so .needs goes on every source.
    clear_needs
    case "$source" in
      compact | resume) ;;
      *)
        rm -rf "$AGENT_DIR" 2>/dev/null || true
        rm -f "$BUSY_FILE" 2>/dev/null || true
        ;;
    esac
    ;;
  SessionEnd)
    rm -rf "$AGENT_DIR" 2>/dev/null || true
    rm -f "$BUSY_FILE" 2>/dev/null || true
    clear_needs
    ;;
esac

exit 0
