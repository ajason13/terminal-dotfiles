# GitHub account profiles

[Back to setup and keybindings](../README.md).

`github-profile` lets you use a second GitHub account on one machine. It is
opt-in. Without a profile file every command stops, and `gh` and Git work as before.

- `run` starts one command with the profile's account, for `gh` and for Git over HTTPS.
- `bind` selects the account for Git over HTTPS in one repository.
- Your default account stays active everywhere else.

If the profile's login is missing or wrong, Git stops. It does not use another account.

## Why a separate `gh` directory is not enough

`GH_CONFIG_DIR` separates the `gh` settings, but not the keychain. `gh` keeps one
keychain entry per account, and one **shared entry** per host. It uses the shared
entry when an account has no entry of its own. So a second directory can answer
with the token of the default account. `gh auth status` does not show this.

`github-profile` asks for the token of the named user, which has no such fallback.
`check --online` asks GitHub which account owns the token.

## Requirements

- Git 2.31 or newer.
- A `gh` that has `gh auth token --user` and `--no-refresh`. Tested with 2.108.0.
- `~/.local/bin/github-profile`, which the macOS installer adds. For WSL, see the
  [Windows guide](windows-setup.md#optional-a-second-github-account).

## Set up a profile

### 1. Check the default account

Do this in a normal shell. Get the login, then check that it has its own entry.
The token goes to `/dev/null`:

```sh
gh api user --jq .login
env -u GH_TOKEN -u GITHUB_TOKEN gh auth token --no-refresh \
  --hostname github.com --user <default-login> >/dev/null; echo $?
```

Continue only if the last line is `0`. If it is not, the profile login can replace
the only token of the default account. Sign in to the default account again first.

### 2. Sign in with the second account

First check which account the browser uses. Then run this in a normal shell:

```sh
env -u GH_TOKEN -u GITHUB_TOKEN GH_CONFIG_DIR="$HOME/.config/gh-personal" \
  gh auth login --hostname github.com --git-protocol https \
  --no-expiring --scopes workflow
```

- If `gh` asks "Authenticate Git with your GitHub credentials?", answer **No**.
  Yes can change your global Git config.
- `--no-expiring` matters. If GitHub rejects the refresh of an expiring login, `gh`
  deletes that login, and the fallback starts.
- `--scopes workflow` lets this account push changes to workflow files.

### 3. Write the profile file

Create `~/.config/github-profile/profiles`. The installers never touch it. It holds
no token:

```ini
[profile "personal"]
  host = github.com
  user = octo-personal
  configDir = ~/.config/gh-personal
  name = Octo Personal
  email = octo-personal@example.com
```

`name` and `email` are optional. Only `bind --author` uses them.

### 4. Confirm the account

```sh
github-profile check personal --online
```

If this names the wrong account, go to [Wrong account signed in](#wrong-account-signed-in).

### 5. Protect the default account

A profile login also changes the shared entry. The default account could then use
the second account's token later. Repair the entry in a normal shell:

```sh
gh auth switch --hostname github.com --user <default-login>
```

**Repeat this step after every profile login and logout.**

## Use a profile for one command or session

```sh
github-profile run personal -- gh pr list
github-profile run personal -- git push
github-profile run personal -- claude
```

- The command and its child processes use the profile. Other panes do not change.
- `run` also wins over a repository that is bound to another profile.
- It ignores `GH_TOKEN`, `GITHUB_TOKEN`, their enterprise forms and `GH_HOST`, and
  names the ones that were set.
- It sets `GITHUB_PROFILE` to the alias. This is a label, not proof of the account.
- It does not start tmux, because a new tmux server would give the profile to every
  later session. Start tmux first, then use `run` inside a pane.

## Bind a repository

Run this in the repository. The first command only shows the plan:

```sh
github-profile bind personal
github-profile bind personal --apply
```

- The binding covers **all worktrees** of the repository, so it changes the next push
  of every open session there.
- It does not cover submodules. The plan names them.
- It changes only the repository's own Git config. It stores the alias, not a token.
- `--author` also sets the commit author from the profile. Without it, the author
  does not change.
- After the write, Git itself must confirm the helper for each worktree and remote.
  If it does not, `bind` removes the binding again.

To remove the binding, which works without the profile file too:

```sh
github-profile unbind
github-profile unbind --apply
```

### When run or bind refuses

Some Git settings make Git skip the credential helper. Both commands then stop and
name the setting and its file:

- an `http.extraHeader` setting;
- an `insteadOf` or `pushInsteadOf` rewrite for the host;
- a URL with a password in a remote, `branch.<name>.remote`, `branch.<name>.pushRemote`
  or `remote.pushDefault`;
- an entry for the host or a `default` entry in `~/.netrc` or in the file that `NETRC` names.

`bind` also stops if a remote for the host does not use HTTPS or has a user name in
its URL, or if the repository already has a credential helper.

`bind` names a worktree that Git cannot find, and does not check it. If you moved that
worktree, run `git worktree repair` and then `bind` again.

If `bind` cannot lock the config, another Git command is writing to it, or an earlier
one was killed. The message names the lock file. Delete it only if no Git command is
running in that repository.

## Known limits

- **`gh` ignores a binding.** In a normal shell in a bound repository, `gh pr create`,
  `gh pr checkout` and `gh repo sync` use the default account, and can push with it.
  Use `github-profile run` for `gh`.
- **`gh` can still fall back during a session.** `run` checks the login only at the
  start. If the login disappears later, Git stops, but `gh` can use the shared entry.
  Run `check --online` before an important write.
- `gh` extensions inside `run` can use the default account.
- A shell startup file can export `GH_TOKEN` again inside `run`.
- `run` checks the Git settings of the start directory only, not of a directory that
  you enter later.
- `bind` does not see a setting that starts to apply later: one that you add, an
  `includeIf` for another branch, or a `NETRC` variable. Run `bind` again to check.
- A child process that sets or clears `GIT_CONFIG_COUNT` removes the Git part of `run`.
  Git then uses the default account. Some scripts clear all Git variables this way.
- `run` cannot see a tmux server that you start later from a shell inside it.
- Session restore tools start plain `claude` or `codex`. A restored session uses the
  default account.
- A process that was already open, such as an editor, does not get the profile.
- SSH remotes and native Windows are not covered. `bind` cannot recognize an SSH host
  alias, so a push URL that uses one still uses the SSH key.

## Check your setup

These steps only read. Run them yourself after the setup:

1. `gh api user --jq .login` in a normal shell prints the default account.
2. `github-profile check personal --online` passes.
3. `github-profile run personal -- gh api user --jq .login` prints the second account.
4. Step 1 still prints the default account.
5. `git ls-remote` works in a bound clone of a **private** repository of the second
   account. A public repository proves nothing.

None of these steps proves write access. The first real push does.

**WSL: not run.** Without a Linux keyring, `gh` is expected to store the token as plain
text in the profile directory. Do this checklist there before you depend on it.

## Fix or remove a profile

### Wrong account signed in

Delete the profile's `gh` directory. Do **not** log out and do not revoke the login:
both can end the login of the default account. Then run `gh auth status` and step 1 of
the checklist. If the default account lost its login or a scope, sign in to it again.

### Login expired or lost

`run` refuses to start. Repeat setup steps 2, 4 and 5.

### Remove a profile

1. Run `github-profile unbind --apply` in each bound repository.
2. Run `github-profile check personal --online`. Continue only if it passes.
3. Log out **through the profile**. This revokes its token:

   ```sh
   github-profile run personal -- gh auth logout --hostname github.com --user <second-login>
   ```

   A plain `gh auth logout` can log out the default account without a question.
4. Repeat setup step 5, because a logout clears the shared entry.
5. Delete the entry in `~/.config/github-profile/profiles` and the `gh` directory.

If you delete only the directory, a working token stays in the keychain.

If you uninstall the script while a repository is still bound, Git stops there with an
error. It does not use another account. Run `unbind` first, or remove the
`credential` and `github-profile` sections from that repository's config.
