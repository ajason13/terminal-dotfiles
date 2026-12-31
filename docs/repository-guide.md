# Repository layout and verification

[Back to setup and keybindings](../README.md). Commands below run from the
repository root unless a block names another location.

## Layout

One line per top-level directory. Run `git ls-files <directory>` for its files.

- `.github/` - the CI workflow.
- `bin/` - helper commands for sessions, recovery and diagnostics.
- `claude/` - the Claude Code status line and activity hook.
- `codex/` - Codex config, global instructions, agents, profiles, skills and commands.
- `dashboard/` - the optional [Night Pass dashboard](../dashboard/README.md) and its tests.
- `docs/` - the guides that the README links to.
- `nvim/` - the [Neovim configuration](../nvim/README.md).
- `scripts/` - checks, test suites, background tools and the shared install inventory.
- `tmux/` - the tmux configuration and the `tmux-llm-status` helper.
- `wezterm/` - the WezTerm configuration, modules, background manifests and inbox.

The root holds the macOS install and uninstall scripts, the `Brewfile`, the README
and the license.

## Verification

From the repository root:

```sh
bash scripts/check-shell.sh
bash scripts/check-shell.sh --lint
bash scripts/test-check-shell.sh
bash scripts/test-install-macos.sh
bash scripts/test-import-background-inbox.sh
python3 scripts/test-tmux-agent-observation.py
python3 scripts/test-tmux-observation-integration.py
```

Syntax checking visits each shell file individually, including extensionless
Bash tools. ShellCheck must be installed for `--lint`. The installer suite uses
a temporary fixture checkout and `DOTFILES_TARGET_HOME` to test copy/link,
backups, restore, dry runs, and symlink handling without changing your home.
That variable can also select a staging home for manual installer checks.
See [dashboard verification](../dashboard/README.md) for Node and browser checks.
