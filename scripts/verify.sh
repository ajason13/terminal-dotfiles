#!/usr/bin/env bash
# Run the test suites for the files changed against main, or every suite with --all.
# scripts/verify-suites.txt maps paths to suites. Must run on macOS bash 3.2: no wait -n.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: scripts/verify.sh [--all]

Runs the suites for files changed against main, uncommitted files included.
  --all   run every suite

Dashboard checks are separate: see dashboard/README.md.

Exit status: 0 every selected suite passed, 1 a suite failed or the map is
stale, 2 usage or git error, 3 nothing failed but a suite could not run.
USAGE
}

run_all=false
case "$*" in
  '') ;;
  --all) run_all=true ;;
  -h | --help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
map=scripts/verify-suites.txt
max_jobs=4
work="$(mktemp -d)"
workers=()
trap 'rm -rf "$work"' EXIT
stop() {
  trap - INT TERM
  for pid in ${workers[@]+"${workers[@]}"}; do kill -TERM -- "-$pid" 2>/dev/null || true; done
  exit "$1"
}
trap 'stop 130' INT
trap 'stop 143' TERM

matches() { # file patterns...
  local file="$1" pattern
  shift
  for pattern in "$@"; do
    # shellcheck disable=SC2053  # the right side is a pattern on purpose
    [[ "$file" == $pattern ]] && return 0
  done
  return 1
}

kinds=() names=() tools=() paths=()
while IFS='|' read -r kind name need path_list; do
  [[ -n "$kind" && "$kind" != \#* ]] || continue
  kinds+=("$kind") names+=("$name") tools+=("$need") paths+=("$path_list")
done < "$map"

# A map that no longer fits the tree would silently select too little.
map_error() { printf 'FAIL     suite map: %s\n' "$*"; map_ok=false; }
map_ok=true
tracked=()
while IFS= read -r -d '' file; do
  [[ ! -f "$file" ]] || tracked+=("$file")
done < <(git ls-files --cached --others --exclude-standard -z)
for file in scripts/test-*; do
  mapped=false
  for i in "${!names[@]}"; do [[ "scripts/${names[$i]}" != "$file" ]] || mapped=true; done
  "$mapped" || map_error "$file is missing from $map"
done
for i in "${!names[@]}"; do
  script="${names[$i]%% *}"
  [[ -f "scripts/$script" ]] || map_error "scripts/$script does not exist"
  case "${kinds[$i]}" in
    suite | check) ;;
    nested)
      grep -qF "suite|${tools[$i]}|" "$map" || map_error "$script names an unknown suite: ${tools[$i]}"
      continue ;;
    *) map_error "unknown kind: ${kinds[$i]}" ;;
  esac
  read -r -a patterns <<< "${paths[$i]}"
  for pattern in ${patterns[@]+"${patterns[@]}"}; do
    found=false
    for file in "${tracked[@]}"; do
      if matches "$file" "$pattern"; then found=true; break; fi
    done
    "$found" || map_error "$pattern ($script) matches no file"
  done
done

selected=()
if "$run_all"; then
  for i in "${!names[@]}"; do [[ "${kinds[$i]}" == nested ]] || selected+=("$i"); done
else
  base_ref=
  for ref in refs/remotes/origin/main refs/heads/main; do
    if git show-ref --verify --quiet "$ref"; then base_ref="$ref"; break; fi
  done
  if [[ -z "$base_ref" ]] || ! base="$(git merge-base "$base_ref" HEAD)"; then
    echo 'verify: cannot find where this branch left main; fetch main, or use --all' >&2
    exit 2
  fi
  # The index is compared too: a staged change can be reverted in the working tree.
  {
    git diff --name-only --no-renames -z "$base"
    git diff --name-only --no-renames -z --cached "$base"
    git ls-files --others --exclude-standard -z
  } > "$work/changed"
  changed=()
  while IFS= read -r -d '' file; do changed+=("$file"); done < <(LC_ALL=C sort -zu "$work/changed")
  printf 'Compared with %s at %s: %d changed\n' "${base_ref#refs/*/}" "${base:0:7}" "${#changed[@]}"

  wanted=' ' dashboard=false
  for file in ${changed[@]+"${changed[@]}"}; do
    covered=false
    [[ "$file" != dashboard/* ]] || dashboard=true
    for i in "${!names[@]}"; do
      read -r -a patterns <<< "${paths[$i]}"
      if [[ "${kinds[$i]}" == nested ]]; then
        [[ "$file" == "scripts/${names[$i]}" ]] || continue
        for j in "${!names[@]}"; do [[ "${names[$j]}" != "${tools[$i]}" ]] || wanted+="$j "; done
        covered=true
      elif [[ "$file" == "scripts/${names[$i]}" ]] || matches "$file" ${patterns[@]+"${patterns[@]}"}; then
        wanted+="$i "
        [[ "${kinds[$i]}" != suite ]] || covered=true
      fi
    done
    "$covered" || printf 'NO SUITE %s\n' "$file"
  done
  ! "$dashboard" || echo 'Dashboard files changed: run their own checks too, see dashboard/README.md'
  for i in "${!names[@]}"; do [[ "$wanted" != *" $i "* ]] || selected+=("$i"); done
fi

missing_tools() { # script tools...
  local need alternative found list=
  case "$1" in *.py) set -- "$@" python3 ;; *.mjs) set -- "$@" node ;; esac
  shift
  for need in "$@"; do
    found=false
    while IFS= read -r alternative; do
      ! command -v "$alternative" >/dev/null 2>&1 || found=true
    done <<< "${need//\//$'\n'}"
    "$found" || list+=" $need"
  done
  printf '%s' "${list# }"
}

run_suite() { # index
  local name="${names[$1]}" missing status=0 start=$SECONDS
  local -a need command
  read -r -a need <<< "${tools[$1]}"
  read -r -a command <<< "scripts/$name"
  missing="$(missing_tools "${command[0]}" ${need[@]+"${need[@]}"})"
  if [[ -n "$missing" ]]; then
    printf 'NOT RUN  %s (missing: %s)\n' "$name" "$missing"
    echo not-run > "$work/$1.result"
    return
  fi
  case "${command[0]}" in
    *.py) command=(python3 "${command[@]}") ;;
    *.mjs) command=(node --test "${command[@]}") ;;
    *) command=(bash "${command[@]}") ;;
  esac
  "${command[@]}" > "$work/$1.out" 2>&1 < /dev/null || status=$?
  if (( status == 0 )); then
    printf 'PASS     %s (%ds)\n' "$name" "$((SECONDS - start))"
    echo pass > "$work/$1.result"
  else
    printf 'FAIL     %s (exit %d, %ds)\n' "$name" "$status" "$((SECONDS - start))"
    echo fail > "$work/$1.result"
  fi
}

# Each worker claims the next free suite; mkdir makes the claim atomic.
worker() {
  local index
  for index in ${selected[@]+"${selected[@]}"}; do
    mkdir "$work/$index.claim" 2>/dev/null || continue
    run_suite "$index"
  done
}

# Job control gives each worker its own process group, so an interrupt can stop its suite too.
set -m
for (( n = 0; n < max_jobs && n < ${#selected[@]}; n++ )); do
  worker &
  workers+=("$!")
done
for pid in ${workers[@]+"${workers[@]}"}; do wait "$pid" || true; done
set +m

passed=0 failed=0 not_run=0
for i in ${selected[@]+"${selected[@]}"}; do
  # A worker that died leaves no result, and that must not count as a pass.
  case "$(cat "$work/$i.result" 2>/dev/null || true)" in
    pass) passed=$((passed + 1)) ;;
    not-run) not_run=$((not_run + 1)) ;;
    *)
      failed=$((failed + 1))
      printf '\n--- output of %s ---\n' "${names[$i]}"
      cat "$work/$i.out" 2>/dev/null || echo '(no output)' ;;
  esac
done
printf '%d passed, %d failed, %d not run\n' "$passed" "$failed" "$not_run"
"$map_ok" && (( failed == 0 )) || exit 1
(( not_run == 0 )) || exit 3
