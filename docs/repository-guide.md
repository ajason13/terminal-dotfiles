# Repository layout and verification

[Back to setup and keybindings](../README.md). Commands below run from the
repository root unless a block names another location.

## Layout

One line per top-level directory. Run `git ls-files <directory>` for its files.

- `.github/` - the CI workflow.
- `bin/` - helper commands for sessions, recovery, GitHub accounts and diagnostics.
- `claude/` - the Claude Code status line and activity hook.
- `codex/` - Codex config, global instructions, agents, profiles, skills and commands.
- `dashboard/` - the optional [Night Pass dashboard](../dashboard/README.md) and its tests.
- `docs/` - the guides that the README links to.
- `nvim/` - the [Neovim configuration](../nvim/README.md).
- `scripts/` - checks, test suites, background tools and the shared install inventory.
- `tmux/` - the tmux configuration and the `tmux-llm-status` helper.
- `wezterm/` - the WezTerm configuration, modules, background manifests and inbox.

The root holds the macOS install and uninstall scripts, the `Brewfile`, the README,
the license, and `AGENTS.md`, the rules for coding agents that change this
repository. `CLAUDE.md` only imports it.

## Verification

From the repository root:

```sh
scripts/verify.sh        # suites for the files changed against main
scripts/verify.sh --all  # every suite
```

It counts uncommitted and untracked files, and runs up to four suites at a time.
Each suite gets one line: `PASS`, `FAIL`, or `NOT RUN` with the missing tool.
`NO SUITE` names a changed file that no suite tests. The exit status is 1 if a
suite failed and 3 if none failed but some could not run.

`scripts/verify-suites.txt` maps paths to suites. Add a line there for each new
`scripts/test-*` file, or `verify.sh` and CI fail.

Syntax checking visits each shell file individually, including extensionless
Bash tools. ShellCheck must be installed for the lint check. The installer suite uses
a temporary fixture checkout and `DOTFILES_TARGET_HOME` to test copy/link,
backups, restore, dry runs, and symlink handling without changing your home.
That variable can also select a staging home for manual installer checks.
See [dashboard verification](../dashboard/README.md) for Node and browser checks.
