#!/usr/bin/env bash
# The fake gh copies the real fallback: a lookup without --user, or with an empty one, can return the default account's token.
set -euo pipefail

# The two parts share nothing, so they run at the same time.
if [[ $# -eq 0 ]]; then
  status=0
  "$BASH" "$0" run & run_part=$!
  "$BASH" "$0" bind & bind_part=$!
  wait "$run_part" || status=1
  wait "$bind_part" || status=1
  exit "$status"
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT

for name in $(git rev-parse --local-env-vars) GH_TOKEN GITHUB_TOKEN GH_HOST GH_CONFIG_DIR XDG_CONFIG_HOME SSH_ASKPASS; do unset "$name"; done
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 FAKE="$tmp/fake"
export GIT_ASKPASS="$tmp/fake-bin/askpass"
mkdir -p "$HOME/.local/bin" "$HOME/.config/gh" "$HOME/.config/gh-personal" "$HOME/.config/gh-other" \
  "$HOME/.config/github-profile" "$tmp/fake-bin" "$FAKE/users"
ln -s "$repo_root/bin/github-profile" "$HOME/.local/bin/github-profile"
profile="$HOME/.local/bin/github-profile"
profiles="$HOME/.config/github-profile/profiles"

cat > "$tmp/fake-bin/gh" <<'FAKE_GH'
#!/usr/bin/env bash
command="$1 $2"; shift 2
user='' host=''
while (( $# )); do
  case "$1" in
    --user) user="$2"; shift ;;
    --hostname | -h) host="$2"; shift ;;
  esac
  shift
done
active="$(cat "$GH_CONFIG_DIR/user-$host" 2>/dev/null)"
case "$command" in
  'config get') [[ -n "$active" ]] && echo "$active" ;;
  'auth token')
    if [[ -n "$user" ]]; then cat "$FAKE/users/$user" 2>/dev/null; exit; fi
    [[ -z "${GH_TOKEN:-}" ]] || { echo "$GH_TOKEN"; exit; }
    cat "$GH_CONFIG_DIR/plain-token" 2>/dev/null || cat "$FAKE/users/$active" 2>/dev/null || cat "$FAKE/shared-slot" ;;
  'api user') cat "$FAKE/api-login-$host" ;;
esac
FAKE_GH
cat > "$tmp/fake-bin/askpass" <<'FAKE_ASKPASS'
#!/usr/bin/env bash
echo asked >> "$FAKE/askpass-calls"
echo ASKPASS-SECRET
FAKE_ASKPASS
cat > "$tmp/fake-bin/default-helper" <<'FAKE_HELPER'
#!/usr/bin/env bash
[[ "$1" != get ]] || printf 'username=octo-work\npassword=WORK-SECRET\n'
FAKE_HELPER
chmod +x "$tmp/fake-bin/"*
export PATH="$tmp/fake-bin:$PATH"

reset_state() {
  rm -f "$HOME/.netrc" "$HOME/.config/gh-personal/"* "$FAKE/askpass-calls"
  echo octo-work > "$HOME/.config/gh/user-github.com"
  echo octo-personal > "$HOME/.config/gh-personal/user-github.com"
  echo octo-other > "$HOME/.config/gh-other/user-github.com"
  echo WORK-SECRET > "$FAKE/users/octo-work"
  echo PERSONAL-SECRET > "$FAKE/users/octo-personal"
  echo OTHER-SECRET > "$FAKE/users/octo-other"
  echo WORK-SECRET > "$FAKE/shared-slot"
  echo octo-personal > "$FAKE/api-login-github.com"
  cat > "$profiles" <<'PROFILES'
[profile "personal"]
  host = github.com
  user = octo-personal
  configDir = ~/.config/gh-personal
  name = Octo Personal
  email = octo-personal@example.com
[profile "other"]
  host = github.com
  user = octo-other
  configDir = ~/.config/gh-other
PROFILES
  printf '[credential]\n\thelper = %s\n[user]\n\tname = Global\n\temail = global@example.com\n' \
    "$tmp/fake-bin/default-helper" > "$HOME/.gitconfig"
  cp "$HOME/.gitconfig" "$tmp/gitconfig.before"
}
die() { printf 'FAIL: %s\n' "$*" >&2; [[ ! -f "$tmp/out" ]] || cat "$tmp/out" >&2; exit 1; }
equal() { [[ "$1" == "$2" ]] || die "$3 (want '$1', got '$2')"; }
says() { grep -Fq -- "$1" "$tmp/out" || die "no message: $1"; }
# Every command of the script goes through here, so a token in any message fails the suite.
try() { # expected status, command...
  local want="$1" got=0
  shift
  "$@" > "$tmp/out" 2>&1 || got=$?
  ! grep -q SECRET "$tmp/out" || die "a token was printed by: $*"
  equal "$want" "$got" "exit status of: $*"
  cmp -s "$HOME/.gitconfig" "$tmp/gitconfig.before" || die "the global config changed: $*"
}
global() { git config --file "$HOME/.gitconfig" "$@"; cp "$HOME/.gitconfig" "$tmp/gitconfig.before"; }
new_repo() { # name
  rm -rf "${tmp:?}/$1"
  git init -q "$tmp/$1"
  git -C "$tmp/$1" remote add origin https://github.com/octo/example.git
  git -C "$tmp/$1" commit -q --allow-empty -m first
  cd "$tmp/$1"
}
login() { # [directory] [url]: the login that Git would use, or "stopped"
  printf 'url=%s\n\n' "${2:-https://github.com/octo/example.git}" |
    git -C "${1:-.}" credential fill 2>/dev/null | sed -n 's/^password=//p' | grep . || echo stopped
}
in_run() { "$profile" run personal -- "$@"; }
no_askpass() { [[ ! -e "$FAKE/askpass-calls" ]] || die "askpass was called: $1"; }
unchanged() { # command...: must stop and leave the repository config as it is
  cp .git/config "$tmp/config.before"
  try 1 "$@"
  cmp -s .git/config "$tmp/config.before" || die "the config changed: $*"
  [[ ! -e .git/config.lock ]] || die "a lock stayed: $*"
}
export -f login
reset_state

# --- run, check and credential ---------------------------------------------
run_tests() {
new_repo plain
equal WORK-SECRET "$(login)" 'an unbound repository keeps the default account'

# Two sessions at the same time: each waits until the other has started.
session() { # alias, own mark, other mark
  # shellcheck disable=SC2016
  "$profile" run "$1" -- bash -c 'touch "$1"; for i in $(seq 100); do [[ -e "$2" ]] && break; sleep 0.1; done
    [[ -e "$2" ]] && echo "$GITHUB_PROFILE ${GH_CONFIG_DIR##*/} $(login)"' _ "$tmp/$2" "$tmp/$3"
}
session personal one two > "$tmp/first" & first=$!
session other two one > "$tmp/second" & second=$!
wait "$first" || die 'the first parallel session failed'
wait "$second" || die 'the second parallel session failed'
equal 'personal gh-personal PERSONAL-SECRET' "$(cat "$tmp/first")" 'first parallel session'
equal 'other gh-other OTHER-SECRET' "$(cat "$tmp/second")" 'second parallel session'
equal WORK-SECRET "$(login)" 'the default context after two sessions'
equal PERSONAL-SECRET "$(in_run bash -c 'login . https://gist.github.com/1.git')" 'run covers gists'
equal OTHER-SECRET "$(in_run "$profile" run other -- bash -c login)" 'the inner run wins'
equal 7 "$(in_run bash -c 'exit 7' || echo $?)" 'run passes the exit status'
equal 'a b|' "$(in_run printf '%s|' 'a b')" 'run keeps arguments'
equal kept "$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=test.key GIT_CONFIG_VALUE_0=kept in_run git config test.key)" 'run keeps entries of the caller'

# shellcheck disable=SC2016
try 0 env GH_TOKEN=ENV-SECRET GITHUB_TOKEN=ENV-SECRET GH_ENTERPRISE_TOKEN=ENV-SECRET GITHUB_ENTERPRISE_TOKEN=ENV-SECRET \
  GH_HOST=example.com GIT_CONFIG_PARAMETERS="'credential.helper='" "$profile" run personal -- \
  bash -c '[[ -z "${GH_TOKEN+x}${GITHUB_TOKEN+x}${GH_ENTERPRISE_TOKEN+x}${GITHUB_ENTERPRISE_TOKEN+x}${GH_HOST+x}${GIT_CONFIG_PARAMETERS+x}" ]]'
for name in GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_HOST GIT_CONFIG_PARAMETERS; do says "$name"; done
try 0 env SHELLOPTS=xtrace "$profile" check personal

refused() { # status, text, [command...]
  local want="$1" text="$2"
  shift 2
  (( $# )) || set -- "$profile" run personal -- touch "$tmp/started"
  try "$want" "$@"
  says "$text"
  [[ ! -e "$tmp/started" ]] || die "the command started although: $text"
  reset_state
}
set_profile() { git config --file "$profiles" "profile.personal.$1" "$2"; }
rm "$profiles"; refused 2 'no profile file'
refused 2 'the alias may hold' "$profile" run '../x' -- true
refused 2 'host is missing' "$profile" run nobody -- true
set_profile user ''; refused 2 'user is missing'
printf '[profile "personal"]\nhost = github.com\nuser\nconfigDir = ~/.config/gh-personal\n' > "$profiles"; refused 2 'user is missing'
set_profile host https://github.com; refused 2 'not a bare host name'
# shellcheck disable=SC2088
set_profile configDir '~/.config/gh'; refused 2 'default gh directory'
ln -s "$HOME/.config/gh" "$tmp/alias-of-default"; set_profile configDir "$tmp/alias-of-default"; refused 2 'default gh directory'
set_profile configDir "$tmp/none"; refused 2 'configDir is missing'
echo octo-work > "$HOME/.config/gh-personal/user-github.com"; refused 1 'not signed in as the profile user'
rm "$HOME/.config/gh-personal/user-github.com"; refused 1 'not signed in as the profile user'
rm "$FAKE/users/octo-personal"; refused 1 'no stored login'
echo WORK-SECRET > "$HOME/.config/gh-personal/plain-token"; refused 1 "not the profile user's"
refused 1 'does not start tmux' "$profile" run personal -- tmux new
refused 1 'does not start tmux' "$profile" run personal -- /opt/bin/tmux
mkdir "$tmp/old-git"
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\n[[ "$1" != version ]] || { echo git version 2.30.9; exit; }\nexec %q "$@"\n' "$(command -v git)" > "$tmp/old-git/git"
chmod +x "$tmp/old-git/git"
refused 1 'Git 2.31' env PATH="$tmp/old-git:$PATH" "$profile" run personal -- touch "$tmp/started"
refused 2 'Usage' "$profile" run personal touch "$tmp/started"

# Rules that make Git skip the helper. The keys hold tokens, and try() checks that no message shows one.
rule() { # text, key, value
  global "$2" "$3"
  refused 1 "$1"
}
rule 'address with a login' 'url.https://x:URL-SECRET@github.com/.insteadOf' https://github.com/
rule 'address with a login' 'url.https://x:URL-SECRET@github.com/.insteadOf' gh:
rule 'URL rewrite for github.com' 'url.git@github.com:octo/.insteadOf' https://github.com/octo/
rule 'URL rewrite for github.com' 'url.https://mirror.example/.pushInsteadOf' https://
rule 'a URL rewrite for' 'url.git@gist.github.com:.insteadOf' https://gist.github.com/
rule extraHeader 'http.https://github.com/octo/.extraHeader' 'Authorization: HEADER-SECRET'
rule extraHeader http.extraHeader 'Authorization: HEADER-SECRET'
echo 'machine github.com login x password NETRC-SECRET' > "$HOME/.netrc"; refused 1 .netrc
echo 'machine "github.com" login x password NETRC-SECRET' > "$HOME/.netrc"; refused 1 .netrc
echo 'default login x password NETRC-SECRET' > "$HOME/.netrc"; refused 1 .netrc
git remote set-url origin https://x:URL-SECRET@github.com/octo/example.git
refused 1 'remote URL with a password'
new_repo plain
for key in branch.main.remote branch.main.pushRemote remote.pushDefault; do
  git config "$key" https://x:URL-SECRET@github.com/octo/example.git
  refused 1 'remote URL with a password'
  git config --unset "$key"
done
echo 'machine github.com login x password NETRC-SECRET' > "$tmp/netrc"
refused 1 "$tmp/netrc" env NETRC="$tmp/netrc" "$profile" run personal -- touch "$tmp/started"
# An invalid byte must not hide a rule, and the command keeps its locale.
utf8="$(locale -a | grep -Ei '^(C|en_US)\.utf-?8$' | sed -n 1p)" || die 'no UTF-8 locale'
printf '[url "git@github.com:\351/"]\n\tinsteadOf = https://github.com/octo/\n' >> "$HOME/.gitconfig"
cp "$HOME/.gitconfig" "$tmp/gitconfig.before"
refused 1 'URL rewrite for github.com' env LC_ALL="$utf8" "$profile" run personal -- touch "$tmp/started"
equal "$utf8" "$(LC_ALL="$utf8" in_run printenv LC_ALL)" 'the locale inside run'
# An option of exec is not a command: "-c" would start the command without the profile.
try 127 "$profile" run personal -- -c true
# Rules for other hosts do not matter.
global 'url.https://github.com/.insteadOf' git@github.com:
echo 'machine example.com login x password y' > "$HOME/.netrc"
try 0 "$profile" run personal -- true
reset_state

try 0 "$profile" check personal
try 0 "$profile" check personal --online
echo example-user > "$HOME/.config/gh-personal/user-example.com"
echo example-user > "$FAKE/api-login-example.com"
try 0 "$profile" check personal --online
echo octo-work > "$FAKE/api-login-github.com"
try 1 "$profile" check personal --online
says 'another account'
reset_state
try 0 env GH_CONFIG_DIR="$HOME/.config/gh-personal" "$profile" check personal
ask() { printf '%s\n' "${@:2}" '' | "$profile" credential personal "$1" 2>/dev/null; }
equal $'username=octo-personal\npassword=PERSONAL-SECRET' "$(ask get protocol=https host=github.com)" 'credential get'
equal '' "$(ask store protocol=https host=github.com)" 'store prints nothing'
for request in 'protocol=https host=example.com' 'protocol=http host=github.com' 'protocol=https host=github.com username=octo-work'; do
  # shellcheck disable=SC2086
  ! ask get $request > "$tmp/out" || die "credential answered: $request"
  equal '' "$(cat "$tmp/out")" "output for: $request"
done

# A failing profile stops Git before askpass.
# shellcheck disable=SC2016
equal stopped "$(in_run bash -c 'rm "$FAKE/users/octo-personal"; login')" 'a login that is lost during run'
no_askpass run
reset_state

}

# --- bind and unbind -------------------------------------------------------
bind_tests() {
# shellcheck disable=SC2317,SC2329  # called through try and unchanged
bind() { "$profile" bind personal --apply "$@"; }
bound_repo() { new_repo "$1"; try 0 bind; }

# Without --apply nothing changes. bind, then unbind, restores the file.
new_repo cycle
git config core.pager cat
cp .git/config "$tmp/config.before"
try 0 "$profile" bind personal
says 'Nothing changed'
cmp -s .git/config "$tmp/config.before" || die 'bind without --apply changed the config'
chmod 640 .git/config
try 0 bind
equal PERSONAL-SECRET "$(login)" 'a bound repository uses the profile'
equal PERSONAL-SECRET "$(login . https://gist.github.com/1.git)" 'a bound repository covers gists'
[[ -n "$(find .git/config -perm 640)" ]] || die 'bind changed the file mode'
! grep -Eq 'SECRET|octo-personal' .git/config || die 'the binding stores a token or a user'
try 0 bind
says 'Already bound'
try 1 "$profile" bind other --apply
says 'run unbind first'
rm "$profiles"
try 0 "$profile" unbind
says 'Nothing changed'
equal stopped "$(login)" 'a bound repository without a profile file'
try 0 "$profile" unbind --apply
cmp -s .git/config "$tmp/config.before" || die "unbind left something: $(diff .git/config "$tmp/config.before")"
equal WORK-SECRET "$(login)" 'an unbound repository uses the default account again'
try 1 "$profile" unbind --apply
reset_state

# A bound repository never falls back.
bound_repo closed
rm "$FAKE/users/octo-personal"
equal stopped "$(login)" 'a bound repository with a lost login'
reset_state
rm "$profile"
equal stopped "$(login)" 'a bound repository without the script'
ln -s "$repo_root/bin/github-profile" "$profile"
no_askpass 'bound repository'

# run and bind together.
bound_repo both
equal OTHER-SECRET "$("$profile" run other -- bash -c login)" 'run wins over a binding'
new_repo nested
try 0 "$profile" run other -- "$profile" bind personal --apply
equal PERSONAL-SECRET "$(login)" 'bind inside the run of another alias'

# unbind must not remove a helper list that changed later.
git config --add credential.https://github.com.helper ''
unchanged "$profile" unbind --apply
says 'changed after bind'

# Refusals leave the config as it is.
new_repo refusals
git remote set-url origin git@github.com:octo/example.git; unchanged bind; says 'does not use HTTPS'
git remote set-url origin https://example.com/octo/example.git; unchanged bind; says 'no remote'
git remote set-url origin https://octo-work@github.com/octo/example.git; unchanged bind; says 'user name or password'
git remote set-url origin https://x:URL-SECRET@github.com/octo/example.git; unchanged bind; says 'password'
git remote set-url origin https://github.com/octo/example.git
git remote set-url --push origin git@github.com:octo/example.git; unchanged bind; says 'does not use HTTPS'
git remote set-url --push origin ssh://git@ssh.github.com:443/octo/example.git; unchanged bind; says 'does not use HTTPS'
new_repo refusals
git config credential.helper store; unchanged bind; says 'already sets a credential helper'
git config --unset credential.helper
printf '[credential]\n\thelper = store\n' > .git/extra
git config include.path extra; unchanged bind; says 'already sets a credential helper'
git config --unset include.path
git config http.extraHeader 'Authorization: HEADER-SECRET'; unchanged bind; says extraHeader
git config --unset http.extraHeader
global 'url.git@github.com:.insteadOf' https://github.com/; unchanged bind; says 'URL rewrite'
reset_state
global http.extraHeader 'Authorization: HEADER-SECRET'; unchanged bind; says extraHeader
reset_state
echo 'default login x password NETRC-SECRET' > "$HOME/.netrc"; unchanged bind; says .netrc
reset_state
rm "$FAKE/users/octo-personal"; unchanged bind; says 'no stored login'
reset_state
mv .git/config .git/real; ln -s real .git/config; try 1 bind; says 'not a regular file'
rm .git/config; mv .git/real .git/config
cd "$tmp"; try 1 bind; says 'not in a Git repository'

# These keys can hold a URL instead of a remote name.
new_repo url-keys
for key in branch.main.remote branch.main.pushRemote remote.pushDefault; do
  git config "$key" git@github.com:octo/example.git; unchanged bind; says 'does not use HTTPS'
  git config "$key" https://octo-work@github.com/octo/example.git; unchanged bind; says 'user name or password'
  git config "$key" origin
done
try 0 bind

# A failed write is an error, and it leaves the old config and no lock.
mkdir "$tmp/no-mv" "$tmp/no-unset"
printf '#!/usr/bin/env bash\nexit 1\n' > "$tmp/no-mv/mv"
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\n[[ " $* " != *" $NO_EDIT "* ]] || exit 1\nexec %q "$@"\n' "$(command -v git)" > "$tmp/no-unset/git"
chmod +x "$tmp/no-mv/mv" "$tmp/no-unset/git"
unchanged env PATH="$tmp/no-mv:$PATH" "$profile" unbind --apply; says 'the binding stays'
for option in --unset-all --remove-section; do
  unchanged env NO_EDIT="$option" PATH="$tmp/no-unset:$PATH" "$profile" unbind --apply; says 'the binding stays'
done
try 0 "$profile" unbind --apply
unchanged env PATH="$tmp/no-mv:$PATH" "$profile" bind personal --apply; says 'cannot write'

# A lock of another process is never changed or removed.
new_repo locked
echo held > .git/config.lock
try 1 bind
says 'cannot lock'
equal held "$(cat .git/config.lock)" 'the lock of another process'

# Interrupted before the rename, and after it. The second case also changes the config in between.
mkdir "$tmp/term-mv"
cat > "$tmp/term-mv/mv" <<'FAKE_MV'
#!/usr/bin/env bash
[[ "$TERM_AT" == after ]] && /bin/mv "$@" && git config test.between kept
kill -TERM $PPID
[[ "$TERM_AT" == after ]]
FAKE_MV
chmod +x "$tmp/term-mv/mv"
new_repo interrupted
cp .git/config "$tmp/config.before"
try 143 env TERM_AT=before PATH="$tmp/term-mv:$PATH" "$profile" bind personal --apply
cmp -s .git/config "$tmp/config.before" || die 'an interrupted bind changed the config'
[[ ! -e .git/config.lock ]] || die 'an interrupted bind left its lock'
try 143 env TERM_AT=after PATH="$tmp/term-mv:$PATH" "$profile" bind personal --apply
says 'removed again'
equal WORK-SECRET "$(login)" 'an interrupted bind leaves no binding'
equal kept "$(git config test.between)" 'a change made during bind'
[[ ! -e .git/config.lock ]] || die 'the recovery left its lock'

# Another process takes the lock right after the rename, and a second signal arrives during the recovery.
mkdir "$tmp/busy-mv"
cat > "$tmp/busy-mv/mv" <<'FAKE_MV'
#!/usr/bin/env bash
/bin/mv "$@" && echo held > .git/config.lock
kill -TERM $PPID
FAKE_MV
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\nkill -TERM $PPID\n' > "$tmp/busy-mv/sleep"
chmod +x "$tmp/busy-mv/"*
bound_repo busy
try 143 env PATH="$tmp/busy-mv:$PATH" "$profile" unbind --apply
equal held "$(cat .git/config.lock)" 'the lock of another process after unbind'
rm .git/config.lock
try 143 env PATH="$tmp/busy-mv:$PATH" "$profile" bind personal --apply
says 'could not remove the unverified binding'
equal held "$(cat .git/config.lock)" 'the lock of another process after bind'

# Worktrees.
bound_repo trees
git worktree add -q "$tmp/trees-linked"
equal PERSONAL-SECRET "$(login "$tmp/trees-linked")" 'a linked worktree uses the binding'
try 0 "$profile" unbind --apply
(cd "$tmp/trees-linked" && try 0 "$profile" bind personal --apply) || exit 1
equal PERSONAL-SECRET "$(login)" 'bind from a linked worktree'
try 0 "$profile" unbind --apply
git config extensions.worktreeConfig true
# This helper appears during the write, so only the answer of Git itself can show it.
mkdir "$tmp/rule-mv"
cat > "$tmp/rule-mv/mv" <<'FAKE_MV'
#!/usr/bin/env bash
/bin/mv "$@"
git -C "$LINKED" config --worktree --replace-all "credential.$SCOPE.helper" ''
git -C "$LINKED" config --worktree --add "credential.$SCOPE.helper" default-helper-path
FAKE_MV
sed -i.bak "s|default-helper-path|$tmp/fake-bin/default-helper|" "$tmp/rule-mv/mv"
chmod +x "$tmp/rule-mv/mv"
for scope in https://github.com https://github.com/octo; do
  try 1 env LINKED="$tmp/trees-linked" SCOPE="$scope" PATH="$tmp/rule-mv:$PATH" "$profile" bind personal --apply
  says "wins in $tmp/trees-linked"
  says 'removed again'
  equal WORK-SECRET "$(login)" 'bind removes a binding that is not effective everywhere'
  unchanged bind
  says "the worktree config of $tmp/trees-linked"
  # An inherited GIT_DIR must not hide the linked worktree.
  unchanged env GIT_DIR="$PWD/.git" "$profile" bind personal --apply
  says "the worktree config of $tmp/trees-linked"
  git -C "$tmp/trees-linked" config --worktree --unset-all "credential.$scope.helper"
done
git -C "$tmp/trees-linked" config --worktree http.extraHeader 'Authorization: HEADER-SECRET'
unchanged bind
says extraHeader
rm -rf "$tmp/trees-linked"
try 0 bind
says 'Git cannot find this worktree'

# Submodules are named, because the binding does not cover them.
new_repo modules
git config --file .gitmodules submodule.lib.path 'vendor/lib dir'
try 0 "$profile" bind personal
says 'does NOT cover submodule: vendor/lib dir'

# The commit author is separate from the login.
new_repo author
try 0 bind
equal global@example.com "$(git config user.email)" 'bind leaves the author'
try 1 bind --author
try 0 "$profile" unbind --apply
try 0 bind --author
equal 'Octo Personal <octo-personal@example.com>' "$(git log -1 --format='%an <%ae>' "$(git commit-tree -m x 'HEAD^{tree}')")" 'the bound author'
git config user.email later@example.com
try 0 "$profile" unbind --apply
says 'user.email changed after bind'
equal Global "$(git config user.name)" 'unbind removes the author name'
equal later@example.com "$(git config user.email)" 'unbind keeps a later author email'
try 1 bind --author
says 'already sets user.name or user.email'
new_repo author
try 2 "$profile" bind other --author --apply
says 'needs name and email'

no_askpass 'bind'
}

case "$1" in run | bind) "${1}_tests" ;; *) die "unknown part: $1" ;; esac
echo "github-profile $1: selects one account and never falls back"
