# Working on this repository

These are the rules for changing this repository. `codex/AGENTS.md` is not: it is
a file that the installers deploy as the user's global Codex instructions, so an
edit there changes how Codex behaves in every project.

## Protect the live setup

- Work in a git worktree on its own branch, never in the main checkout. With
  `./install-macos.sh --link` the installed files are symlinks into that checkout,
  so a save or a branch switch there is live at once. A bad hook or tmux script
  then affects every open session.
- Edit the source file in this repository, not the installed copy under `~`.
- To test the installer or uninstaller, never use the real home directory. Set
  `DOTFILES_TARGET_HOME` to a temporary directory. A `--link` run from a worktree
  would point the live config at that worktree.
- Test tmux scripts on a separate server (`tmux -S <temporary socket>`) with
  `TMUX_LLM_STATE_HOME` set to a temporary directory, as the suites do.
- Never write `~/.claude/settings.json`, by hand or from a script. It holds the
  user's own hooks. Document a new hook in `docs/agent-status.md` and let the user
  register it.

## Write code that fits

- Claude hooks always exit 0 and print nothing. They run in every session, and
  hook errors show up in the transcript.
- Shell scripts run on macOS bash 3.2 and on Linux, with BSD and GNU tools. The
  required CI checks run only on Linux, so they do not catch a bash 4 feature.
- `scripts/install-targets.sh` is the one inventory that the macOS installer, the
  uninstaller and `bin/dotfiles-doctor` read. Add an installed file there. When
  you remove one, add its target to `retired_targets` in the same file.
- Never commit tokens, account identifiers or machine-local settings. Those go in
  the ignored [local override files](README.md#local-overrides).

## Find your way

[The repository guide](docs/repository-guide.md) has the layout and the
verification details. Update the guide that covers a behavior when you change it.

## Verify

- `scripts/verify.sh` runs the suites for the files changed against main.
  `scripts/verify.sh --all` runs every suite.
- Exit 1 means that a suite failed or the suite map is stale. Exit 3 means that a
  suite could not run: report it as not run, not as passed.
- A new `scripts/test-*` file needs a line in `scripts/verify-suites.txt` and a
  step in `.github/workflows/ci.yml`. No check catches a missing CI step.
- Dashboard changes have [their own checks](dashboard/README.md).

## Deliver

Commit on the branch, push it and open a pull request against `main`. The checks
`validate` and `Dashboard verification` must pass. Do not merge unless the user
asks: in link mode, the next update of the main checkout makes the change live.
