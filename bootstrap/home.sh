#!/usr/bin/env bash
# Manage this user's pinned Home Manager configuration without changing hosts.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: bootstrap/home.sh doctor|check|switch|status|rollback

  doctor    Inspect this host without downloading or changing anything.
  check     Build the pinned configuration and preview what switch would do.
  switch    Check, move files in the way aside, then activate through the
            pinned Home Manager command. Does nothing when the built
            configuration is already active and every managed file is present.
  status    Show the active Home Manager generations, if any.
  rollback  Activate the previous Home Manager generation.

A file in the way of a managed one is moved to <path>.pre-system (or
<path>.pre-system.N when that exists) and logged in
${XDG_STATE_HOME:-~/.local/state}/system/backups.log.
EOF
}

if [[ $# != 1 ]]; then usage >&2; exit 2; fi
case "$1" in
  doctor|check|switch|status|rollback) action=$1 ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=bootstrap/lib.sh
source "$repo_root/bootstrap/lib.sh"
case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) fail 'unsupported operating system (expected Linux or macOS)' ;;
esac
case "$(uname -m)" in
  x86_64) arch=x86_64 ;;
  aarch64|arm64) arch=aarch64 ;;
  *) fail 'unsupported architecture (expected x86_64 or aarch64)' ;;
esac
system=$arch-$os

export USER
USER=$(id -un) || fail 'could not determine the current user'
export HOME
[[ -n "${HOME:-}" && "$HOME" == /* && -d "$HOME" ]] ||
  fail 'HOME must be an existing absolute directory'
[[ "$HOME" != / ]] || fail 'HOME cannot be the filesystem root'
if home_uid=$(stat -L -c '%u' "$HOME" 2>/dev/null); then
  :
elif home_uid=$(stat -L -f '%u' "$HOME" 2>/dev/null); then
  :
else
  fail "could not determine the owner of HOME: $HOME"
fi
[[ "$home_uid" == "$(id -u)" ]] ||
  fail "HOME is owned by UID $home_uid but the current UID is $(id -u); use the intended user's shell"

# Links into a Home Manager generation's files; anything else is foreign.
hm_files_pattern='/nix/store/*-home-manager-files/*'

require_lock() {
  [[ -f "$repo_root/flake.lock" ]] ||
    fail 'flake.lock is missing; restore it from Git before building'
}

show_target() {
  printf 'Target: %s at %s (%s)\n' "$USER" "$HOME" "$system"
}

profile_path() {
  local state_profile=${XDG_STATE_HOME:-$HOME/.local/state}/nix/profiles/home-manager
  local global_profile=/nix/var/nix/profiles/per-user/$USER/home-manager
  if [[ -L "$state_profile" ]]; then
    printf '%s\n' "$state_profile"
  elif [[ -L "$global_profile" ]]; then
    printf '%s\n' "$global_profile"
  fi
}

doctor() {
  local profile path plugin plugin_dir files source relative target count=0 present=0 missing=0 broken=0
  show_target
  find_nix
  "$nix_bin" --version
  require_lock
  profile=$(profile_path)
  if [[ -n "$profile" ]]; then
    printf 'Active profile: %s -> %s\n' "$profile" "$(readlink "$profile")"
    files=$profile/home-files
    [[ -d "$files" ]] || fail "active Home Manager profile has no home-files directory: $profile"
    find -H "$files" \( -type f -o -type l \) -print0 >/dev/null ||
      fail "could not read active home files: $files"
    while IFS= read -r -d '' source; do
      relative=${source#"$files"/}
      target=$HOME/$relative
      count=$((count + 1))
      if [[ -L "$target" && ! -e "$target" ]]; then
        printf 'Broken managed link: %s\n' "$target" >&2
        broken=$((broken + 1))
      elif [[ ! -e "$target" ]]; then
        printf 'Missing managed path: %s\n' "$target" >&2
        missing=$((missing + 1))
      fi
    done < <(find -H "$files" \( -type f -o -type l \) -print0)
    printf 'Active home files: %s checked\n' "$count"
  else
    printf 'Active profile: none (first activation)\n'
    for path in .zshenv .zshrc .tmux.conf .config/nvim/init.lua .config/starship.toml; do
      if [[ -L "$HOME/$path" && ! -e "$HOME/$path" ]]; then
        printf 'Broken link: %s\n' "$HOME/$path" >&2
        broken=$((broken + 1))
      fi
    done
  fi
  for path in .vimrc .local/bin/zsh-plugin-sync; do
    if [[ -L "$HOME/$path" && ! -e "$HOME/$path" ]]; then
      printf 'Broken link: %s\n' "$HOME/$path" >&2
      broken=$((broken + 1))
    fi
  done
  if ((broken > 0)); then
    printf 'Remove or repair %s broken link(s), then run check.\n' "$broken" >&2
  fi
  if ((missing > 0)); then
    printf 'Run check and switch to restore %s missing managed path(s).\n' "$missing" >&2
  fi
  ((broken == 0 && missing == 0)) || return 1
  plugin_dir=$HOME/.local/share/zsh/plugins
  for plugin in fzf-tab zsh-completions zsh-syntax-highlighting; do
    [[ -d "$plugin_dir/$plugin" ]] && present=$((present + 1))
  done
  printf 'Pinned Zsh plugins: %s/3 present in %s\n' "$present" "$plugin_dir"
  if ((present < 3)); then printf 'Switch will provide the pinned plugins.\n'; fi
  printf 'Next: bash bootstrap/home.sh check\n'
}

build_activation() {
  local flake_ref="path:$repo_root"
  require_lock
  find_nix
  printf 'Building %s configuration for %s (%s)\n' "$system" "$USER" "$HOME"
  activation=$(
    "$nix_bin" --extra-experimental-features 'nix-command flakes' build \
      --impure --no-update-lock-file --no-link --print-out-paths \
      "$flake_ref#homeConfigurations.$system.activationPackage"
  ) || fail "Home Manager build failed for $system; inspect the Nix error above"
  [[ -x "$activation/activate" && -d "$activation/home-files" ]] ||
    fail "build did not produce a valid activation package: $activation"
}

# preview_targets sorts every managed path into one of these:
#   conflicts  - cannot be fixed by moving one file (a parent path is in the
#                way); switch refuses.
#   in_the_way - an existing file, directory or foreign link at the path;
#                switch moves it aside first. Entries are "path<TAB>reason".
#   pending    - count of paths switch would create or repair.
conflicts=()
in_the_way=()
pending=0
add_conflict() {
  local entry
  if ((${#conflicts[@]} > 0)); then
    for entry in "${conflicts[@]}"; do
      [[ "$entry" == "$1" ]] && return
    done
  fi
  conflicts+=("$1")
}

check_parent_paths() {
  local relative=$1 parent=$HOME component i
  local -a parts
  IFS=/ read -r -a parts <<< "$relative"
  for ((i=0; i<${#parts[@]}-1; i++)); do
    component=${parts[i]}
    parent=$parent/$component
    if [[ -L "$parent" ]]; then
      add_conflict "$parent (parent directory is a symlink)"
      return 1
    elif [[ -e "$parent" && ! -d "$parent" ]]; then
      add_conflict "$parent (parent path is not a directory)"
      return 1
    fi
  done
  return 0
}

preview_targets() {
  local files=$activation/home-files source relative target link count=0 entry shown=0
  conflicts=()
  in_the_way=()
  pending=0
  find -H "$files" \( -type f -o -type l \) -print0 >/dev/null ||
    fail "could not read generated home files: $files"
  # Home Manager writes one link for each generated leaf. Follow only the
  # home-files root symlink; do not traverse symlinks inside that directory.
  while IFS= read -r -d '' source; do
    relative=${source#"$files"/}
    target=$HOME/$relative
    count=$((count + 1))
    check_parent_paths "$relative" || continue
    if [[ -L "$target" ]]; then
      link=$(readlink "$target")
      # shellcheck disable=SC2254 # the pattern is a glob on purpose
      case "$link" in
        $hm_files_pattern)
          # Home Manager replaces its own links; a broken one only needs a switch.
          if [[ ! -e "$target" ]]; then pending=$((pending + 1)); fi
          ;;
        *) in_the_way+=("$target"$'\t'"managed by another source: $link") ;;
      esac
    elif [[ -e "$target" ]]; then
      if [[ -d "$source" || -d "$target" ]]; then
        in_the_way+=("$target"$'\t'"existing directory or file has a different type")
      elif cmp -s "$source" "$target"; then
        in_the_way+=("$target"$'\t'"existing file matches but is not managed by Home Manager")
      else
        in_the_way+=("$target"$'\t'"existing file differs")
      fi
    else
      pending=$((pending + 1))
    fi
  done < <(find -H "$files" \( -type f -o -type l \) -print0)

  if ((${#conflicts[@]} > 0)); then
    printf '%s managed files checked; %s conflict(s):\n' "$count" "${#conflicts[@]}" >&2
    for entry in "${conflicts[@]}"; do
      if ((shown < 20)); then printf '  %s\n' "$entry" >&2; fi
      shown=$((shown + 1))
    done
    if ((shown > 20)); then printf '  ... and %s more\n' "$((shown - 20))" >&2; fi
    fail 'these parent paths are in the way and are not moved automatically; move them, then run check again'
  fi
  if ((${#in_the_way[@]} > 0)); then
    printf 'Switch will move %s existing path(s) aside (to <path>.pre-system):\n' "${#in_the_way[@]}"
    for entry in "${in_the_way[@]}"; do
      printf '  %s (%s)\n' "${entry%%$'\t'*}" "${entry#*$'\t'}"
    done
  fi
  printf 'Build and file preview succeeded: %s managed files\n' "$count"
}

# Resolve a profile link to the generation it activates (empty if none).
active_generation() {
  local profile
  profile=$(profile_path)
  [[ -n "$profile" && -d "$profile" ]] || return 0
  (cd -P "$profile" && pwd)
}

# True when switching would change nothing: the built generation is the
# active one and every managed path is already in place.
already_active() {
  local built active
  ((${#in_the_way[@]} == 0 && pending == 0)) || return 1
  active=$(active_generation)
  built=$(cd -P "$activation" && pwd)
  [[ -n "$active" && "$active" == "$built" ]]
}

# Print the result line install.sh reads; keep these three forms stable.
print_result() {
  if already_active; then
    printf 'Result: already active\n'
  elif ((${#in_the_way[@]} > 0)); then
    printf 'Result: will activate and move %s path(s) aside\n' "${#in_the_way[@]}"
  else
    printf 'Result: will activate\n'
  fi
}

# Moved paths, newest last, as "original<TAB>backup", for restore_moved.
moved=()

# Move each path in the way to an unused <path>.pre-system[.N] name, log it,
# and remember it so a failed activation can put it back.
move_aside() {
  local entry target backup n log_dir log_file
  ((${#in_the_way[@]} > 0)) || return 0
  log_dir=${XDG_STATE_HOME:-$HOME/.local/state}/system
  log_file=$log_dir/backups.log
  mkdir -p "$log_dir" || fail "could not create $log_dir for the backup log"
  for entry in "${in_the_way[@]}"; do
    target=${entry%%$'\t'*}
    backup=$target.pre-system
    n=1
    while [[ -e "$backup" || -L "$backup" ]]; do
      backup=$target.pre-system.$n
      n=$((n + 1))
    done
    if ! mv "$target" "$backup"; then
      restore_moved
      fail "could not move $target to $backup; nothing was activated and earlier moves were undone"
    fi
    moved+=("$target"$'\t'"$backup")
    printf '%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$target" "$backup" >> "$log_file" ||
      printf 'Warning: could not log the move of %s to %s in %s\n' "$target" "$backup" "$log_file" >&2
    printf 'Moved aside: %s -> %s\n' "$target" "$backup"
  done
}

# Put moved paths back after a failed activation, newest first. Sets
# not_restored to the number left at their backup names.
not_restored=0
restore_moved() {
  local i entry target backup
  not_restored=0
  for ((i=${#moved[@]}-1; i>=0; i--)); do
    entry=${moved[i]}
    target=${entry%%$'\t'*}
    backup=${entry#*$'\t'}
    if [[ -e "$target" || -L "$target" ]]; then
      printf 'Warning: %s exists again; left %s where it is\n' "$target" "$backup" >&2
      not_restored=$((not_restored + 1))
    elif mv "$backup" "$target"; then
      printf 'Restored: %s\n' "$target" >&2
    else
      printf 'Warning: could not restore %s from %s\n' "$target" "$backup" >&2
      not_restored=$((not_restored + 1))
    fi
  done
  moved=()
}

find_home_manager() {
  if [[ -x "$HOME/.nix-profile/bin/home-manager" ]]; then
    hm_bin=$HOME/.nix-profile/bin/home-manager
  elif command -v home-manager >/dev/null 2>&1; then
    hm_bin=$(command -v home-manager)
  else
    hm_bin=
  fi
}

build_pinned_home_manager() {
  require_lock
  find_nix
  local hm_path
  hm_path=$(
    "$nix_bin" --extra-experimental-features 'nix-command flakes' build \
      --no-update-lock-file --no-link --print-out-paths \
      "path:$repo_root#packages.$system.home-manager"
  ) || fail 'could not build the pinned Home Manager command'
  hm_bin=$hm_path/bin/home-manager
  [[ -x "$hm_bin" ]] || fail "Home Manager command is missing: $hm_bin"
}

# Record which checkout the active generation came from, for sys.
record_checkout() {
  local record_dir=${XDG_CONFIG_HOME:-$HOME/.config}/system
  if ! { mkdir -p "$record_dir" && printf '%s\n' "$repo_root" > "$record_dir/checkout"; }; then
    fail "activated, but could not record the checkout in $record_dir/checkout; sys and the installed pkg need it (or SYSTEM_CHECKOUT)"
  fi
  printf 'Recorded checkout for sys: %s\n' "$repo_root"
}

case "$action" in
  doctor) doctor ;;
  check)
    build_activation
    preview_targets
    print_result
    ;;
  switch)
    build_activation
    preview_targets
    if already_active; then
      printf 'Already active: %s\n' "$activation"
      record_checkout
      exit 0
    fi
    build_pinned_home_manager
    # An interrupt after a move still puts the moved paths back.
    trap 'restore_moved; exit 130' INT
    trap 'restore_moved; exit 143' TERM
    move_aside
    printf 'Activating through pinned Home Manager\n'
    if ! "$hm_bin" --extra-experimental-features 'nix-command flakes' \
      --no-update-lock-file --impure --flake "path:$repo_root#$system" switch; then
      restore_moved
      if ((not_restored > 0)); then
        fail "Home Manager activation failed (see the errors above); $not_restored moved path(s) stay at their backup names (listed above)"
      fi
      fail 'Home Manager activation failed (see the errors above); moved paths were put back'
    fi
    trap - INT TERM
    record_checkout
    ;;
  status)
    show_target
    find_nix
    find_home_manager
    [[ -n "$hm_bin" ]] || fail 'Home Manager is not installed for this user; run switch first'
    "$hm_bin" generations
    ;;
  rollback)
    show_target
    find_nix
    find_home_manager
    if [[ -z "$hm_bin" ]]; then build_pinned_home_manager; fi
    [[ -n "$(profile_path)" ]] || fail 'no Home Manager generation is active; nothing to roll back'
    "$hm_bin" --extra-experimental-features 'nix-command flakes' switch --rollback
    ;;
esac
