#!/usr/bin/env bash
# Set up this repository on a macOS or Linux (including WSL2) host in one
# command: install Nix if it is missing, activate the pinned Home Manager
# configuration, trust the project tasks, and make an OS-installed Zsh the
# login shell. It first works out what would change, shows that as one plan,
# and asks once (or not at all with --yes). Running it again changes only
# what is not already set up; when nothing is, it changes nothing.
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
Usage: ./install.sh [--yes] [--dry-run]

  (no option)  Work out what is not set up yet (Nix, this configuration, the
               login shell), show the plan, ask once, then do it.
  --yes, -y    Do it without asking (the Nix installer and chsh may still
               ask for your password).
  --dry-run    Show the plan, including the Nix account plan when Nix is
               missing; change nothing.
  -h, --help   Show this help.

Safe to run again: steps already done are skipped. Paths in the way of a
managed file are moved to <path>.pre-system and listed. After setup, the sys
command manages this machine (sys --help).
EOF
}

step() { printf '\n==> %s\n' "$*"; }

dry_run=0
assume_yes=0
nix_bin=
while (($#)); do
  case "$1" in
    --dry-run) dry_run=1 ;;
    --yes|-y) assume_yes=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

# The plan: what will change, one line each. Empty means nothing to do.
plan=()
install_nix=0
nix_options=()
activate=0
login_zsh=

# Previews print as they run (a first build takes minutes) and are kept in
# this file so their last machine-readable line can be read afterwards.
preview_log=$(mktemp "${TMPDIR:-/tmp}/system-install.XXXXXX") || fail 'could not create a temporary file'
trap 'rm -f "$preview_log"' EXIT

# Print the value of the last "<label>: " line of the preview log.
preview_value() {
  sed -n "s/^$1: //p" "$preview_log" | tail -n 1
}

# Ask the Nix guide for its plan with every choice resolved (mode, build
# users, free IDs). The same options go to the real install after the one
# confirmation, so what is installed is what was shown.
preview_nix_install() {
  local options
  step 'Nix install plan'
  if ! bash "$repo_root/bootstrap/install-nix.sh" --dry-run --yes 2>&1 | tee "$preview_log"; then
    fail 'Nix cannot be installed on this host yet; fix the problem above and run ./install.sh again'
  fi
  options=$(preview_value 'Install options')
  [[ -n "$options" ]] || fail 'the Nix guide did not report its install options'
  # The options are flags and decimal numbers only.
  # shellcheck disable=SC2206
  nix_options=($options)
}

# Build the configuration and read check's result line: nothing to do, a
# switch, or a switch that moves paths aside (check lists them).
preview_configuration() {
  local result
  step 'Configuration'
  if ! bash "$repo_root/bootstrap/home.sh" check 2>&1 | tee "$preview_log"; then
    fail 'the configuration cannot be applied yet; fix the problem above and run ./install.sh again'
  fi
  result=$(preview_value 'Result')
  case "$result" in
    'already active') ;;
    'will activate') activate=1; plan+=('Activate this configuration') ;;
    'will activate and move '*' aside')
      activate=1
      plan+=("Activate this configuration and ${result#will activate and } (listed above, to <path>.pre-system)")
      ;;
    *) fail "unexpected result from bootstrap/home.sh check: '${result:-none}'" ;;
  esac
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

preview_login_shell() {
  local zsh_path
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
  printf 'Current: %s\n' "${SHELL:-unknown}"
  login_zsh=$zsh_path
  plan+=("Make $zsh_path your login shell (chsh may ask for your password)")
}

print_plan() {
  local item
  step 'Plan'
  for item in "${plan[@]}"; do printf '  - %s\n' "$item"; done
}

# Ask once for the whole plan, unless --yes. Without a terminal there is no
# one to ask, so stop and say how to proceed.
confirm_plan() {
  local reply
  ((assume_yes)) && return 0
  [[ -t 0 ]] || fail 'no terminal to confirm the plan; run ./install.sh --yes to proceed without asking'
  read -r -p 'Proceed? [y/N] ' reply || reply=
  case "$reply" in
    y|Y|yes|YES) ;;
    *) printf 'Nothing was changed.\n'; exit 1 ;;
  esac
}

run_nix_install() {
  step 'Installing Nix'
  # The plan was confirmed above, so the guide does not ask again.
  bash "$repo_root/bootstrap/install-nix.sh" --yes ${nix_options[@]+"${nix_options[@]}"} ||
    fail 'Nix installation did not finish; fix the problem above and run ./install.sh again'
  locate_nix ||
    fail 'Nix was installed but this shell cannot find it; open a new terminal and run ./install.sh again'
  printf 'Installed: %s\n' "$("$nix_bin" --version)"
}

run_switch() {
  step 'Activating'
  bash "$repo_root/bootstrap/home.sh" switch ||
    fail 'activation stopped; fix the problem above and run ./install.sh again'
}

# Trusting an already trusted file changes nothing, so this runs every time.
trust_tasks() {
  local mise_bin=$HOME/.nix-profile/bin/mise
  if [[ ! -x "$mise_bin" ]]; then
    printf 'Warning: mise is not in %s/.nix-profile/bin; run "mise trust mise.toml" later.\n' "$HOME" >&2
    return 0
  fi
  # Running this installer already trusts this checkout's scripts; mise.toml
  # only names commands from the same checkout.
  "$mise_bin" trust "$repo_root/mise.toml" ||
    fail 'could not trust mise.toml; fix the problem above and run ./install.sh again'
}

run_chsh() {
  step 'Login shell'
  if chsh -s "$login_zsh"; then
    printf 'Login shell set to %s.\n' "$login_zsh"
  else
    printf 'Warning: chsh failed; run it yourself: chsh -s %s\n' "$login_zsh" >&2
  fi
}

step 'Nix'
if locate_nix; then
  printf 'Found: %s\n' "$("$nix_bin" --version)"
  preview_configuration
else
  printf 'Not installed.\n'
  preview_nix_install
  install_nix=1
  activate=1
  plan+=('Install Nix as in the Nix install plan above (the installer asks for your administrator password)')
  plan+=('Build and activate this configuration; paths in the way move to <path>.pre-system')
fi
preview_login_shell

if ((${#plan[@]} == 0)); then
  trust_tasks
  printf '\nEverything is already set up; nothing was changed.\n'
  exit 0
fi
print_plan
if ((dry_run)); then
  printf '\nDry run complete. Nothing was changed.\n'
  exit 0
fi
confirm_plan
if ((install_nix)); then run_nix_install; fi
if ((activate)); then run_switch; fi
trust_tasks
if [[ -n "$login_zsh" ]]; then run_chsh; fi
printf '\nDone. Open a new terminal, or run: exec zsh -l\nManage this machine from now on with sys (sys --help).\n'
