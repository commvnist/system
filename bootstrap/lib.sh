# shellcheck shell=bash
# Shared helpers for the bootstrap scripts. Source this file; it only defines
# functions and constants. Bash 3.2 compatible for the Bash shipped with macOS.

# Where the multi-user Nix installer puts the default profile. Single-user
# installs use ~/.nix-profile instead.
nix_default_profile=/nix/var/nix/profiles/default

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

# Source Nix's own profile script so a Nix installed earlier in this same
# process (or by a host whose shell startup files do not load it) is usable:
# it sets PATH and, on multi-user installs, the TLS certificate variables.
# Returns 1 when no profile script exists.
load_nix_profile() {
  local script had_nounset=0
  for script in \
    "$nix_default_profile/etc/profile.d/nix-daemon.sh" \
    "$HOME/.nix-profile/etc/profile.d/nix.sh"; do
    [[ -r "$script" ]] || continue
    # The upstream scripts are not written for `set -u`.
    case $- in *u*) had_nounset=1; set +u ;; esac
    # shellcheck disable=SC1090
    . "$script"
    if ((had_nounset)); then set -u; fi
    return 0
  done
  return 1
}

# Set nix_bin to a usable nix command, put its directory first on PATH (Home
# Manager calls nix, nix-env and nix-instantiate itself), and enable flakes
# for child processes. Returns 1 when no Nix installation is found.
locate_nix() {
  if ! command -v nix >/dev/null 2>&1; then
    load_nix_profile || true
  fi
  if command -v nix >/dev/null 2>&1; then
    nix_bin=$(command -v nix)
  elif [[ -x "$nix_default_profile/bin/nix" ]]; then
    nix_bin=$nix_default_profile/bin/nix
  elif [[ -x "$HOME/.nix-profile/bin/nix" ]]; then
    nix_bin=$HOME/.nix-profile/bin/nix
  else
    return 1
  fi
  PATH="$(dirname "$nix_bin"):$PATH"
  export PATH
  export NIX_CONFIG="${NIX_CONFIG:+$NIX_CONFIG
}extra-experimental-features = nix-command flakes"
}

# locate_nix, or stop with the installation pointer.
find_nix() {
  locate_nix || fail 'Nix was not found; run ./install.sh or see docs/nix/README.md'
}
