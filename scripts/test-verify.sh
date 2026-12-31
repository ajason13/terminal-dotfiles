#!/usr/bin/env bash
# Fixture repositories only: the real suites never run here.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

fail() { printf 'test failed: %s\n--- output ---\n%s\n' "$1" "${out:-}" >&2; exit 1; }
has() { [[ "$out" == *"$1"* ]] || fail "$2: expected [$1]"; }
lacks() { [[ "$out" != *"$1"* ]] || fail "$2: did not expect [$1]"; }
verify() { # want-status args...
  local want="$1" status=0
  shift
  out="$(bash "$repo/scripts/verify.sh" "$@" 2>&1)" || status=$?
  [[ "$status" == "$want" ]] || fail "verify $* exited $status, expected $want"
}
g() { git -C "$repo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
reset() { g reset -q --hard "$1"; g clean -fdq; }
suite() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$repo/scripts/$1"; }

# --- behaviour, on a small map
repo="$work/small"
mkdir -p "$repo/scripts" "$repo/src"
git init -q "$repo"
g symbolic-ref HEAD refs/heads/main
cp "$repo_root/scripts/verify.sh" "$repo/scripts/"
cat > "$repo/scripts/verify-suites.txt" <<'MAP'
# comment
suite|test-a.sh||src/a.txt
suite|test-b.sh||src/b.txt src/dir/*
suite|test-outer.sh||src/outer.txt
nested|test-inner.sh|test-outer.sh|
suite|test-tool.sh|sh/no-such-tool-1 no-such-tool-2/no-such-tool-3|src/tool.txt
check|lint.sh --strict||*.sh
MAP
mkdir -p "$repo/src/dir"
for name in a b outer tool dir/deep; do echo base > "$repo/src/$name.txt"; done
echo base > "$repo/notes.md"
for name in a b outer inner tool; do suite "test-$name.sh" 'echo quiet-pass'; done
# shellcheck disable=SC2016  # expands when the suite runs
suite lint.sh '[[ "$1" == --strict ]]'
g add -A && g commit -qm base
base="$(g rev-parse HEAD)"
g checkout -qb topic

verify 0
has '0 changed' 'clean branch'
has '0 passed, 0 failed, 0 not run' 'clean branch runs nothing'

# Committed, staged, unstaged, untracked and deleted files all count.
echo x > "$repo/src/a.txt" && g commit -qam committed
echo x > "$repo/src/b.txt" && g add -A
echo x > "$repo/src/outer.txt"
echo x > "$repo/new file.md"
g rm -q --cached notes.md && rm "$repo/notes.md"
verify 0
for name in a b outer; do has "PASS     test-$name.sh" "changed $name"; done
lacks 'test-tool.sh' 'unrelated suite'
lacks 'lint.sh' 'unrelated check'
lacks 'quiet-pass' 'output of a passing suite'
has 'NO SUITE new file.md' 'untracked file with a space'
has 'NO SUITE notes.md' 'deleted file'
has '3 passed, 0 failed, 0 not run' 'summary'

# A staged change still counts after the working tree is reverted.
reset "$base"
echo x > "$repo/src/a.txt" && g add -A && echo base > "$repo/src/a.txt"
verify 0
has 'PASS     test-a.sh' 'staged, then reverted'

# Commits that landed on main after the branch point are not this branch's changes.
reset "$base"
g checkout -q main && echo x > "$repo/src/b.txt" && g commit -qam 'main moves on'
g update-ref refs/remotes/origin/main main
g branch -qf main "$base" 2>/dev/null || g reset -q --hard "$base"
g checkout -q topic && echo x > "$repo/src/dir/deep.txt" && g commit -qam topic
verify 0
has 'Compared with origin/main' 'the remote main wins'
has ': 1 changed' 'merge base'
has 'PASS     test-b.sh' 'a pattern matches below a directory'
g update-ref -d refs/remotes/origin/main

# A test file runs itself, or the suite that contains it. A static check is not a test.
reset "$base"
suite test-inner.sh 'echo edited'
suite helper.sh 'echo new'
verify 0
has 'PASS     test-outer.sh' 'nested suite runs its parent'
lacks 'test-inner.sh' 'a nested suite never runs alone'
has 'PASS     lint.sh --strict' 'check arguments'
has 'NO SUITE scripts/helper.sh' 'a check does not cover a file'

# A missing tool is named and is never a pass.
reset "$base"
echo x > "$repo/src/tool.txt"
verify 3
has 'NOT RUN  test-tool.sh (missing: no-such-tool-2/no-such-tool-3)' 'missing tool'
has '0 passed, 0 failed, 1 not run' 'missing tool summary'

# --all runs everything once; one failure fails the run and shows only its output.
suite test-b.sh 'echo loud-out; echo loud-err >&2; exit 7'
verify 1 --all
has 'FAIL     test-b.sh (exit 7' 'failing suite'
has '--- output of test-b.sh ---' 'failure heading'
has 'loud-out' 'failure stdout'
has 'loud-err' 'failure stderr'
lacks 'quiet-pass' 'passing output under --all'
has '3 passed, 1 failed, 1 not run' '--all summary'

# A suite that kills its worker is a failure, not a silent gap.
# shellcheck disable=SC2016  # expands when the suite runs
suite test-b.sh 'kill -9 $PPID'
verify 1 --all
has '1 failed' 'killed worker'

# Up to four suites run at once.
reset "$base"
for n in 1 2 3 4 5 6; do
  suite "test-p$n.sh" "mkdir '$work/run.$n'; sleep 0.5; ls -d '$work'/run.* | wc -l >> '$work/peaks'; sleep 0.5; rmdir '$work/run.$n'"
  echo "suite|test-p$n.sh||src/p.txt" >> "$repo/scripts/verify-suites.txt"
done
echo x > "$repo/src/p.txt"
verify 0
peak="$(sort -n "$work/peaks" | tail -n 1 | tr -d ' ')"
(( peak > 1 && peak <= 4 )) || fail "peak was $peak suites at once"

# An interrupt stops the running suites too.
reset "$base"
suite test-a.sh "echo \$\$ > '$work/suite.pid'; sleep 30"
bash "$repo/scripts/verify.sh" --all > /dev/null 2>&1 &
verify_pid=$!
for (( n = 0; n < 100; n++ )); do [[ ! -s "$work/suite.pid" ]] || break; sleep 0.1; done
kill -TERM "$verify_pid"
status=0; wait "$verify_pid" || status=$?
[[ "$status" == 143 ]] || fail "interrupted run exited $status"
for (( n = 0; n < 50; n++ )); do kill -0 "$(cat "$work/suite.pid")" 2>/dev/null || break; sleep 0.1; done
! kill -0 "$(cat "$work/suite.pid")" 2>/dev/null || fail 'the suite outlived the interrupt'

# A stale map fails, and the suites still run.
reset "$base"
suite test-orphan.sh 'exit 0'
verify 1
has 'scripts/test-orphan.sh is missing from' 'unmapped suite'
rm "$repo/scripts/test-orphan.sh" "$repo/scripts/test-a.sh" "$repo/src/tool.txt"
verify 1
has 'scripts/test-a.sh does not exist' 'mapped suite without a file'
has 'src/tool.txt (test-tool.sh) matches no file' 'pattern without a file'

reset "$base"
verify 2 --unknown
verify 2 --all extra
g branch -qD main
verify 2
has 'cannot find where this branch left main' 'no main to compare with'

# --- the real map, on empty copies of the real files
repo="$work/real"
git init -q "$repo"
g symbolic-ref HEAD refs/heads/main
while IFS= read -r -d '' file; do
  [[ -f "$repo_root/$file" ]] || continue
  mkdir -p "$repo/$(dirname "$file")"
  : > "$repo/$file"
done < <(git -C "$repo_root" ls-files --cached --others --exclude-standard -z)
cp "$repo_root/scripts/verify.sh" "$repo_root/scripts/verify-suites.txt" "$repo/scripts/"
g add -A && g commit -qm base

# Exit 3 only means that this machine lacks a tool.
status=0; out="$(bash "$repo/scripts/verify.sh" --all 2>&1)" || status=$?
[[ "$status" == 0 || "$status" == 3 ]] || fail "the real map exited $status"
lacks 'suite map:' 'the real map fits the tree'
for file in "$repo"/scripts/test-*; do
  name="${file##*/}"
  [[ "$name" == test-tmux-completion.py ]] || has " $name " "--all includes $name"
done

echo x > "$repo/bin/tmux-agent-wake"
echo x > "$repo/nvim/lua/config/options.lua"
echo x > "$repo/dashboard/src/tmux-frame.mjs"
status=0; out="$(bash "$repo/scripts/verify.sh" 2>&1)" || status=$?
[[ "$status" == 0 || "$status" == 3 ]] || fail "the real selection exited $status"
for name in test-tmux-agent-wake.sh test-nvim.sh test-tmux-observation-integration.py 'check-shell.sh --lint'; do
  has " $name " "selects $name"
done
lacks 'test-tmux-llm-status.sh' 'leaves the slow suite out'
has 'see dashboard/README.md' 'dashboard pointer'

echo 'verify.sh selects, runs and reports suites correctly'
