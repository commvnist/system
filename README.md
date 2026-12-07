# system

Vim-style shell and Neovim configuration for macOS and Linux, including WSL2.
The pinned Nix flake installs the tools, language servers, syntax parsers, and
Zsh/Neovim plugins with Home Manager.
Home Manager also installs every dotfile; the files in this repository are
their sources. `flake.lock` pins most tool and plugin versions; mise 2026.9.12
is pinned by release checksum in `nix/home.nix`.

The [keyboard shortcut guide](docs/keybindings.md) explains Neovim, tmux, and
Zsh navigation in one place. The [CLI tools guide](docs/tools/README.md)
covers project tasks, the shell utilities, and local command history.

## Managed configuration

- `zsh`: shell configuration, PATH setup, and pinned plugins.
- `starship`: prompt configuration.
- `tmux`: terminal multiplexer configuration and sesh session picker.
- `nvim`: Neovim configuration; `vi` and `vim` invoke Neovim.
- `mise.toml`: project commands (`mise tasks ls` lists them).
- `nix/packages.nix`: the packages installed on every system; `pkg` edits it.

## Fresh-host setup

Install Git and the [installer prerequisites](docs/nix/README.md#prerequisites)
with your host package manager (on a new WSL2 distro, first choose the
[default user and systemd mode](docs/nix/README.md#wsl2-first-run)). Then,
as your normal user:

```sh
git clone https://github.com/commvnist/system.git ~/repos/system
cd ~/repos/system
./install.sh
```

`install.sh` first works out what is not set up yet, shows it as one plan,
and asks once; `./install.sh --yes` skips the question. Steps that are already
done are left out, so running it again is safe and, once everything is set
up, changes nothing:

1. **Nix:** if Nix is missing, the [guided installer](bootstrap/install-nix.sh)
   works out its account plan first (build users, free IDs if the defaults
   are taken by an account or a rootless-container range, and any `nixbld`
   accounts an earlier install left, which it reuses) and shows it in the
   plan; after you confirm, it runs the pinned upstream installer with
   exactly those settings, which asks for your administrator password. The
   new Nix is loaded into the same process; no new shell is needed. Where
   your organisation reserves ID ranges, choose the IDs yourself, for example
   `NIX_FIRST_BUILD_UID=31001 NIX_BUILD_GROUP_ID=31000 ./install.sh`.
2. **Configuration:** builds the pinned Home Manager configuration and
   activates it, unless that exact build is already active. A file, directory
   or foreign link where a managed file goes is moved to `<path>.pre-system`
   (`.pre-system.1` and so on if that exists), listed in the plan, and logged
   in `~/.local/state/system/backups.log`; if activation fails, it is moved
   back.
3. **Project tasks:** trusts this checkout's `mise.toml`.
4. **Login shell:** if your login shell is not Zsh, or is a Zsh inside Nix,
   changes it to the OS-installed Zsh listed in `/etc/shells` (never the Nix
   one, which a later switch could remove).

`./install.sh --dry-run` shows the plan (and the Nix install plan when Nix is
missing) without changing anything. See the
[installation notes](docs/nix/README.md) for macOS and WSL2 details.

## Managing this machine

Setup installs `sys`, which works from any directory on the checkout that was
last activated:

```sh
sys status          # checkout, Git state, Nix and the active configuration
sys update          # git pull --ff-only, then apply
sys upgrade         # update the pinned inputs, validate and apply them
sys edit            # open the checkout in $EDITOR; then sys switch
sys switch          # apply the checkout (does nothing if already active)
sys check           # preview what switch would do
sys rollback        # go back to the previous generation
sys pkg add jq      # the same as pkg add jq
```

`sys update` refuses to pull over uncommitted changes or a diverged branch,
and leaves the active configuration alone when the pull fails. `sys upgrade`
puts `flake.lock` back if the update, its checks or the switch fail. See the
[CLI tools guide](docs/tools/README.md#managing-this-machine) for every
command.

## Adding packages

```sh
pkg search ripgrep          # search the pinned nixpkgs
pkg try cowsay              # use a package once, without installing it
pkg add ripgrep jq          # install on this machine and record it
pkg remove ripgrep          # uninstall and drop it from the list
pkg list
```

`pkg add` checks that each package installs on every supported system, adds
it to `nix/packages.nix`, and switches; if the switch fails, the file is put
back. Commit `nix/packages.nix` to get the same packages on your other
machines. The first search builds an index of the pinned nixpkgs and takes
about a minute; later searches take about a second. See the
[CLI tools guide](docs/tools/README.md#packages) for details.

## After setup

Inside the checkout, `mise run doctor`, `mise run check`, and
`mise run switch` run the same `bootstrap/home.sh` commands as `sys`.
`mise run test` and `mise run lint` cover the repo checks.

Check `nix flake metadata path:$PWD` in the new shell; Home Manager enables
flakes for ordinary Nix commands. Neovim yanks and puts use the host clipboard
when its native copy and paste tools are available. In tmux, copy mode also
copies to the host through `~/.local/bin/clipboard-copy` or OSC 52. See the
[clipboard notes](docs/neovim/README.md#clipboard) for platform details.

Git identity and authentication are host-specific. Before your first commit,
set `git config --global user.name "Your Name"` and
`git config --global user.email "you@example.com"` if they are not already set.
Run `gh auth login` if you use GitHub CLI. Keep credentials out of this repo.

`doctor` reports the selected user, home, platform, Nix version, and missing or
broken files from the active Home Manager generation without downloading
anything. `check` builds the pinned configuration and lists the paths `switch`
would move aside, without changing your home; it ends with one `Result:` line
(`already active`, `will activate`, or `will activate and move N path(s)
aside`). `switch` moves those paths to `<path>.pre-system` and activates
through the pinned Home Manager command; existing unmanaged files are moved
even when their contents match, so Home Manager can own their paths. A parent
directory in the way (for example a symlinked `~/.config`) is never moved:
`check` and `switch` stop and name it. To see or restore Home Manager
generations, run `sys generations` or `sys rollback`. A rollback needs a
previous generation and does not move backed-up files back.

If you used this repository's former Stow setup, run
`stow -D --target="$HOME" --no-folding zsh starship tmux` once before
switching. Unlink the old `~/.vimrc` if it points to this repository's retired
`vim/.vimrc`. The `check` command identifies links still owned by another
source.
The former plugin helper may leave a broken `~/.local/bin/zsh-plugin-sync`
symlink; remove it if it points into this repository.
Nix-managed dotfiles are copied into the Nix store, so edit the repository and
run `switch` again to apply changes. The wrapper uses `--impure` only for the current username and
home path; packages and plugins come from the committed `flake.lock` and the
mise release hashes in `nix/home.nix`.

The pinned 26.05 package set evaluates on Intel macOS, but [Nixpkgs warns](https://nixos.org/manual/nixpkgs/unstable/release-notes#x86_64-darwin-26.05)
that 26.05 is its last release supporting `x86_64-darwin`. Keep that constraint
in mind when updating the lock file on an Intel Mac.

## Updating and verification

`sys upgrade [input ...]` runs `bootstrap/update.sh`, which updates selected
flake inputs (or all inputs when none are named), builds the native Home
Manager check, and evaluates all supported systems; it then switches, and
restores `flake.lock` if any of these steps fail. `bash bootstrap/update.sh`
on its own validates without activating, so you can review `flake.lock`
first. The [validation guide](docs/nix/README.md#validation-and-recovery)
covers tests, first-host smoke checks, and rollback.

Package notes are indexed in [docs/README.md](docs/README.md).
