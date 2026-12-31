# Repository layout and verification

[Back to setup and keybindings](../README.md). Commands below run from the
repository root unless a block names another location.

## Layout

```text
.
├── LICENSE
├── README.md
├── bin
│   ├── codex-restore
│   ├── crash-recover
│   ├── tmux-agent-resume
│   ├── tmux-agent-wake
│   └── tmux-session-to-end
├── claude
│   ├── hooks
│   │   └── tmux-agent-depth.sh
│   └── statusline.sh
├── codex
│   ├── AGENTS.md
│   ├── agents
│   ├── bin
│   │   └── codex-role
│   ├── config.toml
│   └── profiles
├── install-macos.sh
├── nvim
│   ├── init.lua
│   ├── lazy-lock.json
│   └── lua
│       ├── config
│       │   ├── keymaps.lua
│       │   └── options.lua
│       └── plugins
│           ├── editing.lua
│           ├── git.lua
│           ├── oil.lua
│           ├── telescope.lua
│           ├── treesitter.lua
│           ├── ui.lua
│           └── which-key.lua
├── scripts
│   ├── check-background-assets.sh
│   └── check-background-inbox.sh
├── tmux
│   ├── tmux.conf
│   ├── tmux.local.conf.example
│   └── tmux-llm-status
├── uninstall-macos.sh
└── wezterm
    ├── .wezterm.lua
    ├── wezterm.lua
    ├── local.lua.example
    ├── modules
    │   ├── appearance.lua
    │   ├── backgrounds.lua
    │   ├── background_manifests
    │   │   ├── anime.lua
    │   │   ├── general.lua
    │   │   └── vehicles.lua
    │   ├── general.lua
    │   ├── links.lua
    │   └── macos.lua
    └── assets
        ├── backgrounds
        │   ├── 000-general
        │   ├── 100-vehicles
        │   └── 200-anime
        └── inbox
            └── _sample
```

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
