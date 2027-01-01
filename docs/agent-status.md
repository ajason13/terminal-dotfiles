# Agent activity and tmux sessions

[Back to setup and keybindings](../README.md). Commands below run from the
repository root unless a block names another location.

## Shared hook observations

Current installs include `tmux-agent-observation` (Python 3.9+), which binds
Claude events to the live server/process/session generation. Working and
turn-end facts expire after 20 minutes. A permission or question wait does not
expire: tmux keeps it while its Claude process is alive. Both tmux and the
explicitly enabled dashboard use the same decisions, but the dashboard stops
showing a wait after 20 minutes; the table distinguishes questions (`? input`) and observed turn
ends (`ended`). Missing/invalid evidence uses title/presence heuristics; it does
not re-enable legacy markers. See the [shared observation contract](activity-observations.md)
for setup, identity, ordering, file safety and version-3 exports. The marker-file
mechanics below describe legacy installs without the shared helper; completion
acknowledgement remains separate and applies to current installs too.

## Status bar markers

| Marker | Meaning |
| --- | --- |
| `⠹` | a turn is running, no fan-out |
| `⠹N` | N subagents in flight |
| `◆` | agent present; presence does not prove idle or successful completion |
| `○` | Claude turn ended while unviewed; awaiting acknowledgement |
| `!` | a permission or question prompt is waiting on you, or Claude's turn ended on a question (`TMUX_LLM_HANDBACK=0` turns that off) |

`N` is suppressed at 1. Both working states come from `tmux-agent-depth.sh`,
under `$TMUX_LLM_STATE_HOME/panes/` (default `~/.local/state/tmux-llm`, override
with `TMUX_LLM_STATE_HOME`):

- **depth** - one file per in-flight subagent in `<pane>.agents/`
- **busy** - `<pane>.busy`, holding the epoch of the last event in the turn

Busy is not a nicety. Claude Code used to animate its terminal title with
braille frames while working; since 2.1.2xx it shows a static `✳ <summary>`
whether it is thinking or idle, so the title can no longer answer "is this pane
working?" at all. Without the hooks registered, every Claude window sits on `◆`
forever and the spinner appears only during a fan-out.

Busy is read as **fresh**, not merely present: `Stop` does not fire when you
interrupt a turn, so without the `Interrupt` hook an existence check alone would
spin forever afterwards. `UserPromptSubmit` opens the turn, `PostToolBatch`
heartbeats it, and `Stop`/`StopFailure`/`Interrupt` close it; the marker ages out after
`TMUX_LLM_BUSY_TTL` seconds (default 1200, comfortably above one tool batch).

Claude completion evidence is separate from working/idle/blocked state. A
registered top-level `UserPromptSubmit` with a session ID opens a turn;
`PostToolBatch` can refresh it while fresh. Only a matching top-level `Stop`
within the busy TTL records an unseen completion. Startup, subagent stops,
`StopFailure`, interruption (which has no Stop), and TTL expiry never create
one. A new prompt, session start/end, or failure clears it. A session restart
(including compact/resume) conservatively invalidates completion tracking until
the next prompt. Missing IDs/hooks or an expired turn can miss a completion;
they cannot substitute idle/title heuristics for completion evidence.
`tmux-llm-status` does not receive `Interrupt`. A message that you queue before
Esc runs next with no new `UserPromptSubmit`, so clearing the turn there would
lose the completion of that queued turn.

The badge means **an observed turn ending**, not passing tests, verified work,
or a completed issue/PR. Like other [Stop observers](https://code.claude.com/docs/en/hooks#stop), it sees
the hook event, not the outcome of other Stop hooks that might ask Claude to continue.
Working and blocked evidence always outrank it. Window/session rollups show
`○N` for windows dominated by unseen completions; the agent table shows
`○ unseen` ahead of ordinary idle rows. Other providers retain their existing
behavior and never gain a completion badge from title text.

A pane counts as viewed when it is the **active pane in the current window of
any attached, non-control tmux client**, as observed at Stop or by a status/table
refresh (normally every second). Detached sessions, background windows, inactive
split panes, and control-mode clients do not acknowledge it. Any viewing client
can acknowledge for everyone, including clients in different sessions viewing a
linked window. This is a tmux selection rule: it cannot prove OS focus or human
attention, and a visit shorter than the polling interval may be missed. To clear
explicitly, run `tmux-llm-status ack %3` (find IDs with
`tmux list-panes -a -F '#{pane_id}'`). `explain` remains read-only and reports
completion eligibility separately from lifecycle state.

Completion/turn records use pane-local `@llm_unseen`, `@llm_turn`, and
`@llm_owner` tmux options, bound to the pane process and Claude session. Hook
producers must descend from the current pane process and name the current server
PID; unavailable process/server identity suppresses completion tracking. Delayed
events from another session cannot clear current evidence. They disappear with the pane or
server; respawning a pane rejects the prior process's evidence. These options hold
IDs and timestamps, never message text. Install the hook and status helper
together; no dashboard snapshot/schema change is involved.

Codex task/project titles count as present; only a spinner or a structured
`[Thinking]`/`[Working]` (and other active status) prefix counts as working.
A structured `[Action Required]` prefix counts as waiting; `[Ready]` and
`[Idle]` count as present. Status words inside task names do not change the
marker. Claude's permission/question and busy hooks retain precedence over titles.

Codex panes get presence and the title-based working state, but never a depth
number or a busy marker, because this repository does not handle Codex activity
hooks yet. Codex [documents](https://learn.chatgpt.com/docs/hooks) turn, subagent,
permission and interrupt events, but the only Codex hook registered here is the
`SessionStart` capture for [Codex recovery](codex-restore.md). Until that changes,
the title matchers are the only source for Codex state.

`tmux-llm-status prune` drops state for panes tmux no longer reports, so a dead
pane's leftovers cannot linger. If a marker still shows a spinner with no real
work running - a missed `SubagentStop` left a file behind - clear it by hand:
`rm -rf ~/.local/state/tmux-llm/panes/<pane>.agents ~/.local/state/tmux-llm/panes/<pane>.busy`.

The status publisher records its owner in the server-local `@llm_daemon_pid`
option. Duplicate publishers retire themselves when a replacement takes over,
so different versions cannot continually overwrite each other's icons. Each
tmux server has its own publisher. `tmux-llm-status restart` replaces it;
`stop` revokes ownership and lets it finish its current polling cycle. `start`
and `stop` also kill a publisher left by the older PID-file launcher
(`/tmp/tmux-llm-status-<uid>.pid`), which never yields on its own.

### Where message text goes

The hook keeps one piece of response text. When Claude's turn ends on a question,
up to 200 characters of that question go to two places:

- `<pane>.needs`, a local file under `$TMUX_LLM_STATE_HOME/panes/`. Claude's next
  prompt, tool batch or `Stop` in that pane removes it. So does a session start or
  end, or `prune` for a dead pane.
- the desktop notification. `TMUX_LLM_NOTIFY=0` turns that off, but not the file.

`TMUX_LLM_HANDBACK=0` turns off both. A permission or question prompt sends its
notification message to the desktop only; its `.needs` file holds no message text.
The shared observation store never receives message text. It records only that a
question closed the turn. No transcript is copied, and `explain` prints no marker
contents.

### Explain a pane's status

Use `tmux list-panes -a -F '#{pane_id}'` to find a pane ID, then run:

```sh
tmux-llm-status explain %3
```

For example, a running Claude turn can report `Status/daemon: active; winning
rule: fresh-busy-marker`, with its busy age and TTL in seconds. A blocked prompt
wins over busy/depth signals; expired or malformed busy evidence falls through
to title/command presence. The report lists lower-priority evidence even when
ignored, and identifies stale needs markers ignored on bare shells.

The command evaluates the existing classifier twice: status/daemon context,
then table context with live Claude session records. A parked session can be
`none` in the status bar but `present` in the table; session records require
`jq`. Missing marker files cannot distinguish unregistered hooks from idle
agents. Needs/depth have no TTL; future busy timestamps retain the existing
classifier behavior. Neither a fresh marker nor a session record proves that a
reused pane ID still belongs to the original process. This is a point-in-time
observation, so a changing pane may differ on the next status refresh.

Only explicit `%<digits>` IDs are accepted. Exit status is 0 for a live pane
(including a non-agent), 1 for a missing/dead pane or unavailable server, and 2
for invalid arguments. The command reads metadata and existing hook/session
records, never pane content/history, and does not repair files, prune state,
update status options, or send notifications. It omits raw titles, commands,
agent names, paths, and marker contents. To report a status bug, paste this
output with the expected state and whether hooks are registered; do not attach
transcripts or settings. Review even sanitized output before sharing it.

### Registering the hooks

`~/.claude/settings.json` is never written by this repo, so merge these by hand,
appending to any array that already exists:

```json
{
  "hooks": {
    "UserPromptSubmit": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ],
    "PostToolBatch": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ],
    "Stop": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ],
    "StopFailure": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ],
    "SubagentStart": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ],
    "SubagentStop": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ],
    "SessionStart": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ],
    "SessionEnd": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ],
    "Notification": [
      { "matcher": "permission_prompt|elicitation_dialog|elicitation_url_dialog", "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ],
    "PermissionRequest": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ],
    "Interrupt": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/tmux-agent-depth.sh", "timeout": 5 }] }
    ]
  }
}
```

The first four are the busy marker, the next two are depth, the next two
reset a pane, `Notification` is the blocked `!`, `PermissionRequest` tells whose
prompt it is, and `Interrupt` clears the working marker or `!` when you press Esc.
Registering only some is fine - most states degrade to absent rather than wrong -
but dropping `Stop` leaves every pane spinning until the TTL expires.

[`PermissionRequest`](https://code.claude.com/docs/en/hooks#permissionrequest)
names the agent that asks; the `Notification` about six seconds later does not.
Without it, every prompt is recorded as the lead's, so `!` can stay after you
answer a subagent, until the lead's next tool batch or prompt. A hook can answer
this event through its output. This one prints nothing, so it never decides a
permission. `dotfiles-doctor` warns if it is missing and does not fail.

[`Interrupt`](https://code.claude.com/docs/en/hooks#interrupt) needs Claude Code
2.1.335 or later. Leave it out on an older version, which skips an unknown event
and shows a settings warning at each start; the other hooks still work. Without
it, Esc leaves the working marker until your next prompt or the 20-minute expiry,
and leaves `!` until your next prompt. `dotfiles-doctor` warns about a missing
`Interrupt` and does not fail.

`elicitation_url_dialog` is in the matcher because an MCP server that asks you to
open a URL parks the turn as a form does. Your answer, or Esc, ends that tool
call, so its `PostToolBatch` clears `!`.

What Esc does, captured with Claude Code 2.1.358:

- `Interrupt` fires for the lead only and names no agent. Background subagents
  keep running, so their count stays.
- Esc on a subagent's prompt sends no `Interrupt`. That agent's `PostToolBatch`
  follows and clears its `!`, as it does when you approve or deny.
- Esc also stops a foreground subagent, but sends no `SubagentStop` for it. The
  count stays until your next prompt or the 20-minute expiry. If you had approved
  a tool that was still running, its `!` stays until your next prompt.
- If you queued a message before Esc, it runs with no new `UserPromptSubmit`. The
  pane shows no working marker until that turn's first tool batch.

When several agents ask, `!` stays until each of them has its answer. One agent's
tool batch or stop never clears another's prompt, and the lead's never clears a
subagent's. A prompt that you type clears them all.

When a background subagent finishes, Claude Code sends its result to the lead as a
`UserPromptSubmit` whose text starts with `<task-notification>`. You typed nothing,
so that one keeps the `!` of the other subagents.

No event marks a prompt as approved, so an approved long-running tool keeps `!`
until its batch finishes. If a tool was allowed before its notification and is
still running when another agent's prompt appears, it also counts as waiting.
An MCP question has no request event, so a subagent's is recorded as the lead's.

## tmux Session Order

`Ctrl-a s` (`choose-tree`) lists sessions in creation order, which is session id
order, and tmux has no command to move a session within it. `choose-tree -O name`
sorts by name instead - tempting for keeping a prefixed family like `E2E - *`
adjacent, but the same sort field applies one level down, so every session's
window list turns alphabetical too. That is why the picker stays on the default.

`tmux-session-to-end` is the other lever: it rebuilds a session around a fresh
id so the session lands at the end of the list. Windows are relinked with
`move-window` rather than recreated, so pane processes - agents, dev servers,
long-running tests - keep running, and window indices survive.

```bash
tmux-session-to-end Workflow                        # send one session to the end
tmux-session-to-end Workflow 'Manual Testing' Scrum # tail order follows argument order
```

To group a family, send everything that sits between its members to the end. It
holds until the next session is created, since new sessions also land last.


## Notes

Hooks drive the Claude activity markers. Claude's title is static, so it
shows only that Claude is present, never whether it is working. Codex markers come from titles.

Foreground command names are a fallback for other CLIs. Claude and Codex can
report an unstable process name, such as a version string, so they are detected
by title first. A CLI with no recognized title or command name gets no marker.
