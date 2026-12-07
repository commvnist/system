#!/usr/bin/env bash
# Update selected flake inputs and validate the Home Manager configuration.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=bootstrap/lib.sh
source "$repo_root/bootstrap/lib.sh"
find_nix

cd "$repo_root"
"$nix_bin" --extra-experimental-features 'nix-command flakes' flake update "$@"
"$nix_bin" --extra-experimental-features 'nix-command flakes' flake check \
  --no-update-lock-file path:"$repo_root"
"$nix_bin" --extra-experimental-features 'nix-command flakes' flake check \
  --no-update-lock-file --all-systems --no-build path:"$repo_root"
printf 'Update validated. Review flake.lock before switching.\n'
