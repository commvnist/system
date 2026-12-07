#!/usr/bin/env bash
# Set up this repository on a macOS or Linux (including WSL2) host in one
# command: install Nix if it is missing, activate the pinned Home Manager
# configuration, trust the project tasks, and offer Zsh as the login shell.
# Every step checks the current state first, so running it again is safe.
# Bash 3.2 compatible for the Bash shipped with macOS.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bootstrap/lib.sh
source "$repo_root/bootstrap/lib.sh"

# The login-shell step only offers shells the host lists as valid, and never
# one inside Nix: a later switch or garbage collection can remove it and
# lock the account out.
shells_file=/etc/shells
nix_store_root=/nix

usage() {
  cat <<'EOF'
Usage: ./install.sh [--dry-run]

  (no option)  Install Nix if needed, activate this configuration, trust
               mise.toml, and offer an OS-installed Zsh as the login shell.
  --dry-run    Show the Nix install plan (when Nix is missing) or build and
               preview the configuration; change nothing.
  -h, --help   Show this help.

Safe to run again after a fix or a change to this repository.
EOF
}

step() { printf '\n==> %s\n' "$*"; }

dry_run=0
nix_bin=
case "$#:${1:-}" in
  0:) ;;
  1:--dry-run) dry_run=1 ;;
  1:-h|1:--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

ensure_nix() {
  step 'Nix'
  if locate_nix; then
    printf 'Found: %s\n' "$("$nix_bin" --version)"
    return 0
  fi
  if ((dry_run)); then
    printf 'Nix is not installed; showing the guided install plan.\n'
    bash "$repo_root/bootstrap/install-nix.sh" --dry-run
    return 0
  fi
  printf 'Nix is not installed; starting the guided installer.\n'
  bash "$repo_root/bootstrap/install-nix.sh" ||
    fail 'Nix installation did not finish; fix the problem above and run ./install.sh again'
  locate_nix ||
    fail 'Nix was installed but this shell cannot find it; open a new terminal and run ./install.sh again'
  printf 'Installed: %s\n' "$("$nix_bin" --version)"
}

activate_home() {
  if ((dry_run)); then
    step 'Configuration preview'
    bash "$repo_root/bootstrap/home.sh" check
    return 0
  fi
  step 'Configuration'
  bash "$repo_root/bootstrap/home.sh" switch ||
    fail 'activation stopped; fix the problem above and run ./install.sh again'
}

trust_tasks() {
  local mise_bin=$HOME/.nix-profile/bin/mise
  step 'Project tasks'
  if [[ ! -x "$mise_bin" ]]; then
    printf 'Warning: mise is not in %s/.nix-profile/bin; run "mise trust mise.toml" later.\n' "$HOME" >&2
    return 0
  fi
  # Running this installer already trusts this checkout's scripts; mise.toml
  # only names commands from the same checkout.
  "$mise_bin" trust "$repo_root/mise.toml" ||
    fail 'could not trust mise.toml; fix the problem above and run ./install.sh again'
}

is_nix_path() {
  case "$1" in
    "$nix_store_root"/*|*/.nix-profile/*) return 0 ;;
  esac
  return 1
}

# Print the first executable Zsh outside Nix that the host lists as valid.
os_zsh() {
  local candidate
  [[ -r "$shells_file" ]] || return 1
  while IFS= read -r candidate; do
    is_nix_path "$candidate" && continue
    case "$candidate" in
      */zsh) [[ -x "$candidate" ]] && { printf '%s\n' "$candidate"; return 0; } ;;
    esac
  done < "$shells_file"
  return 1
}

offer_login_shell() {
  local zsh_path reply
  step 'Login shell'
  case "${SHELL:-}" in
    */zsh)
      if ! is_nix_path "$SHELL"; then
        printf 'Already Zsh: %s\n' "$SHELL"
        return 0
      fi
      printf 'Warning: your login shell %s is inside Nix; a later switch or garbage collection can remove it.\n' "$SHELL" >&2
      ;;
  esac
  if ! zsh_path=$(os_zsh); then
    printf 'No OS-installed Zsh is listed in %s. Install zsh with the host package manager, then run ./install.sh again.\n' "$shells_file"
    return 0
  fi
  if [[ ! -t 0 ]]; then
    printf 'To make Zsh your login shell, run: chsh -s %s\n' "$zsh_path"
    return 0
  fi
  read -r -p "Make $zsh_path your login shell (current: ${SHELL:-unknown})? [y/N] " reply || reply=
  case "$reply" in
    y|Y|yes|YES)
      chsh -s "$zsh_path" ||
        printf 'Warning: chsh failed; run it yourself: chsh -s %s\n' "$zsh_path" >&2
      ;;
    *) printf 'Left unchanged. Later: chsh -s %s\n' "$zsh_path" ;;
  esac
}

ensure_nix
if ((dry_run)) && [[ -z "$nix_bin" ]]; then
  printf '\nDry run complete. Nothing was changed.\n'
  exit 0
fi
activate_home
if ((dry_run)); then
  printf '\nDry run complete. Nothing was changed.\n'
  exit 0
fi
trust_tasks
offer_login_shell
printf '\nDone. Open a new terminal, or run: exec zsh -l\n'
