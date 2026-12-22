#!/usr/bin/env bash
# Real panes on a private tmux socket, never live sessions; power, lid, network and launchd are stubs.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
bin="$repo_root/bin/tmux-agent-wake"
tmux_bin="$(command -v tmux)"
tmp="$(mktemp -d /tmp/agent-wake-XXXXXX)"
trap '"$tmux_bin" -S "$tmp/socket" kill-server 2>/dev/null || true; rm -rf "$tmp"' EXIT

export HOME="$tmp/home" CLAUDE_CONFIG_DIR="$tmp/claude" TMUX_LLM_STATE_HOME="$tmp/state"
export LC_ALL="${LC_ALL:-C.UTF-8}"
[[ "$(uname)" != Darwin ]] || export LC_ALL=en_US.UTF-8
unset TMUX TMUX_PANE ANTHROPIC_BASE_URL
mkdir -p "$HOME" "$tmp/fake-bin" "$tmp/got" "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/projects/p" "$tmp/state/panes"

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$tmp/fake-bin/$1"; chmod +x "$tmp/fake-bin/$1"; }
stub tmux "exec '$tmux_bin' -S '$tmp/socket' -f /dev/null \"\$@\""
stub ioreg "echo '\"AppleClamshellState\" = '\"\$(cat '$tmp/lid')\""
stub pmset "echo \"Now drawing from '\$(cat '$tmp/power')'\""
stub curl "exit \$(cat '$tmp/curl-rc')"
stub launchctl "echo \"\$1\" >>'$tmp/launchctl.log'"
export PATH="$tmp/fake-bin:$PATH"
world() { printf '%s' "$1" >"$tmp/lid"; printf '%s' "$2" >"$tmp/power"; printf '%s' "$3" >"$tmp/curl-rc"; }

# Draws Claude's input box, then records each submitted line.
cat >"$tmp/pane.sh" <<'PANE'
printf 'reply text\n────────\n❯ %s\n────────\n  status line\n' "$2"
while IFS= read -r line; do printf '%s\n' "$line" >>"$1"; done
PANE

n=0
sleep_text='API Error: Your computer went to sleep mid-response. The response above may be incomplete.'
# pane <name> <status> <error age s> [error text] [draft] [later transcript line]
pane() {
  local name="$1" status="$2" age="$3" text="${4:-$sleep_text}" draft="${5:-}" later="${6:-}" sid id
  n=$((n + 1))
  sid="$(printf '%08d-0000-0000-0000-000000000000' "$n")"
  if (( n == 1 )); then tmux new-session -d -x 80 -y 24 -s t "bash '$tmp/pane.sh' '$tmp/got/$name' '$draft'"
  else tmux new-window -d -t t: "bash '$tmp/pane.sh' '$tmp/got/$name' '$draft'"; fi
  id="$(tmux list-panes -s -t t -F '#{pane_id}' | tail -n 1)"
  printf '%s' "$id" >"$tmp/$name.id"
  printf '{"pid":%s,"sessionId":"%s","kind":"interactive","status":"%s","tmux":"my work:@1.%s"}\n' \
    "$$" "$sid" "$status" "$id" >"$CLAUDE_CONFIG_DIR/sessions/$n.json"
  {
    jq -nc '{type: "user", message: {content: "go"}}'
    jq -nc --argjson age "$age" --arg text "$text" '{type: "assistant", isApiErrorMessage: true,
      timestamp: (now - $age | floor | todateiso8601 | sub("Z$"; ".123Z")), message: {content: [{type: "text", text: $text}]}}'
    jq -nc '{type: "system", subtype: "turn_duration"}'
    [[ -z "$later" ]] || printf '%s\n' "$later"
  } >"$CLAUDE_CONFIG_DIR/projects/p/$sid.jsonl"
}

world No 'AC Power' 0
pane stalled idle 300
pane shell shell 300
pane draft idle 300 "$sleep_text" 'half a thought'
pane resumed idle 300 "$sleep_text" '' '{"type":"user","message":{"content":"continue"}}'
pane fresh idle 5
pane old idle 90000
pane busy busy 300
pane other idle 300 'API Error: Overloaded'
pane prompt idle 300
pane copy idle 300
prompt_id="$(cat "$tmp/prompt.id")"
: >"$tmp/state/panes/${prompt_id#%}.needs"
for _ in $(seq 50); do
  drawn=0
  for id in "$tmp"/*.id; do tmux capture-pane -p -t "$(cat "$id")" | grep -q 'status line' && drawn=$((drawn + 1)); done
  (( drawn == n )) && break
  sleep 0.1
done
tmux copy-mode -t "$(cat "$tmp/copy.id")"

failures=0
check() {
  if [[ "$2" == "$3" ]]; then printf '  ok   %s\n' "$1"
  else printf '  FAIL %s\n       want: [%s]\n       got:  [%s]\n' "$1" "$2" "$3" >&2; failures=$((failures + 1)); fi
}
all_got() { (cd "$tmp/got" && for f in *; do [[ ! -f "$f" ]] || printf '%s=%s ' "$f" "$(tr '\n' ',' <"$f")"; done); }

"$bin" --dry-run >"$tmp/dry.log"
check 'a dry run names the stalled panes' 2 "$(grep -c 'would continue' "$tmp/dry.log")"
world Yes 'Battery Power' 0; "$bin"
check 'nothing is sent with the lid closed on battery' '' "$(all_got)"
world No 'AC Power' 7; "$bin" >"$tmp/offline.log"
check 'nothing is sent while the API is unreachable' '' "$(all_got)"
check 'being offline is logged' 1 "$(grep -c offline "$tmp/offline.log")"
world No 'Battery Power' 0; "$bin" >"$tmp/run.log"; sleep 0.5
check 'only stalled panes are continued, also on battery with the lid open' 'shell=continue, stalled=continue, ' "$(all_got)"
check 'a pane with unsent text is logged' 1 "$(grep -c "$(cat "$tmp/draft.id") skipped" "$tmp/run.log")"
"$bin" >/dev/null; sleep 0.5
check 'the same error is never answered twice' 'shell=continue, stalled=continue, ' "$(all_got)"

plist="$HOME/Library/LaunchAgents/com.terminal-dotfiles.agent-wake.plist"
"$bin" --install >/dev/null
check 'install writes a valid job for this script' "$bin 120" "$(python3 -c '
import plistlib, sys
job = plistlib.load(open(sys.argv[1], "rb")); print(job["ProgramArguments"][0], job["StartInterval"])' "$plist")"
"$bin" --uninstall >/dev/null
check 'uninstall removes the job' 'bootout bootstrap bootout gone' "$(tr '\n' ' ' <"$tmp/launchctl.log")$([[ -e "$plist" ]] || echo gone)"

if (( failures > 0 )); then
  printf '\ntest-tmux-agent-wake: %d check(s) failed\n' "$failures" >&2
  exit 1
fi
echo 'tmux-agent-wake behaves correctly'
