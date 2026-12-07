# CLI tools

Home Manager installs these tools from the pinned `flake.lock`, with mise
2026.9.12 pinned separately by release hashes in `nix/home.nix`. It also links
Atuin's local-only settings and the nix-direnv helper. After a switch, open a
new Zsh session to load the Atuin and direnv hooks.

| Use | Commands |
| --- | --- |
| Find and navigate | `fd`, `rg`, `fzf`, `zoxide` (`z`, `zi`), `eza` |
| Read and transform | `bat`, `jq`, `yq`, `tldr` (tealdeer) |
| Git and GitHub | `git`, `delta`, `difft`, `gh`, `lazygit` |
| Inspect and measure | `dust`, `btm` (bottom), `hyperfine`, `watchexec` |
| Shell interaction | `atuin`, `gum`, `starship`, `tmux`, `sesh` |
| This machine | `sys` (status, update, upgrade, switch, edit, ...) |
| Packages | `pkg` (search, try, add, remove, list) |
| Projects and environments | `mise`, `direnv`, `nix-direnv` |
| Repo checks | `shellcheck`, `shfmt`, `actionlint`, `python3` |

## Managing this machine

`sys` works on the checkout that the last `bootstrap/home.sh switch` (or
`./install.sh`, or `sys switch`) activated, recorded in
`~/.config/system/checkout`; set `SYSTEM_CHECKOUT` to use another one. It runs
that checkout's own scripts, so it always matches the checked-out
configuration. It brings its own Git, jq and Bash.

- `sys status` shows the checkout path, branch, uncommitted changes, how far
  it is behind or ahead of its upstream as of the last fetch (no network),
  the login shell, and `doctor`'s report on Nix and the active generation.
- `sys update` pulls the checkout with `git pull --ff-only` and switches. It
  refuses when tracked files have uncommitted changes or the branch has no
  upstream; a diverged branch makes the pull fail and nothing is switched.
- `sys upgrade [input...]` updates the pinned flake inputs (all by default),
  validates them on every supported system, and switches. If any step fails,
  `flake.lock` is put back. Commit `flake.lock` afterwards.
- `sys switch`, `sys check`, `sys doctor`, `sys rollback` and
  `sys generations` run `bootstrap/home.sh` (`generations` is its `status`).
- `sys edit` opens the checkout in `$VISUAL` or `$EDITOR` (default `vi`).
- `sys path` prints the checkout, for example `cd "$(sys path)"`.
- `sys setup [--yes] [--dry-run]` runs `./install.sh` again.
- `sys pkg <command>` is `pkg <command>`.

## Packages

`pkg` manages `nix/packages.nix`, the list of nixpkgs packages Home Manager
installs on every supported system. The installed `pkg` runs `sys pkg`, so it
works on the checkout `sys` uses; `bin/pkg` run from a checkout works on that
checkout.

- `pkg search <term>...` searches the pinned nixpkgs, so every result is a
  version `pkg add` would install. Terms are regular expressions; results
  print the name to use with `add`, the version, and the description, with
  `[installed]` on packages already in the list. The first search evaluates
  all of nixpkgs (about a minute); Nix caches it until `flake.lock` changes.
- `pkg try <name> [command...]` runs the command (default: your shell) with
  the package from the pinned nixpkgs, without installing it.
- `pkg add <name>...` checks each package on all four supported systems
  (missing, unsupported, unfree, broken, or failing to evaluate), adds the
  names in sorted order, and runs `bootstrap/home.sh switch`. If anything
  fails, `nix/packages.nix` is restored and nothing is installed. Packages
  that exist only on Linux go in the Linux-only list in `nix/home.nix`.
- `pkg remove <name>...` removes listed names and switches, with the same
  restore on failure. Tools configured through `programs.*` in `nix/home.nix`
  (Neovim, Atuin, direnv, mise) are not in the list.
- `pkg list` prints the list.

Only one `pkg add` or `pkg remove` runs at a time. Commit
`nix/packages.nix` after a change so other machines get it on their next
switch. `pkg` rewrites the file in one fixed form: comment lines, `[`, one
quoted name per line, `]`. It refuses a file in any other form and names the
line to fix.

## Project commands

`./install.sh` trusts this checkout's `mise.toml`; for any other checkout,
review that file and run `mise trust mise.toml`. Then run
`mise tasks ls` to see the commands in that file. The
common flow is `mise run doctor`, `mise run check`, then `mise run switch`.
Use `mise run test` and `mise run lint` after activation. Mise runs tasks
without a Zsh hook; project tool versions can be added to individual
`mise.toml` files when needed. `mise exec -- command` runs a project command
with its selected tools without changing the interactive shell.

## Terminal sessions

Use `sesh connect .` from a project directory to create or attach to its tmux
session. Inside tmux, press `Ctrl-a p` to find another session or a directory
you have visited with zoxide. Each session can contain several windows and
panes; sesh does not require Git worktrees. See the
[tmux guide](../tmux/README.md) for the session keys.

## Environment loading

Direnv is hooked into Zsh. For a project with a Nix dev shell, place
`use flake` in that project's `.envrc`, then run `direnv allow` after
reviewing the file. nix-direnv caches the dev shell. Projects without an
`.envrc` do not trigger a Nix evaluation. Keep mise task and tool definitions
in `mise.toml`; do not enable the old direnv `use mise` integration.

## History

Atuin records new commands locally. To bring in prior Zsh history once, run
`atuin import zsh` after switching. `Ctrl-r` and Up Arrow search history in
insert or command mode. Atuin does not sync without a separate account setup;
this configuration also disables automatic sync and update checks. The
existing `~/.zsh_history` stays available for Zsh's native history commands.
