#!/usr/bin/env bash
# Run with: bash tests/test_home.sh. All activation is mocked in a temporary home.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
test_home=$test_dir/home
mock_bin=$test_dir/bin
activation=$test_dir/activation
hm_path=$test_dir/hm
mkdir -p "$test_home" "$mock_bin" "$activation/home-files/.config/nvim" "$hm_path/bin" "$test_dir/repo"
# Run a copy whose Home Manager link pattern matches this fixture's files.
cp -R "$repo_root/bootstrap" "$repo_root/flake.lock" "$test_dir/repo/"
sed -i.orig "s|^hm_files_pattern='/nix/store/\*-home-manager-files/\*'$|hm_files_pattern='$activation/home-files/*'|" \
  "$test_dir/repo/bootstrap/home.sh"
grep -q "^hm_files_pattern='$activation/home-files/\*'$" "$test_dir/repo/bootstrap/home.sh"
printf 'configured environment\n' > "$activation/home-files/.zshenv"
printf 'configured zsh\n' > "$activation/home-files/.zshrc"
printf 'configured prompt\n' > "$activation/home-files/.config/starship.toml"
printf 'configured Neovim\n' > "$activation/home-files/.config/nvim/init.lua"
mkdir -p "$test_dir/pinned-plugin" "$activation/home-files/.local/share/zsh/plugins"
printf 'pinned plugin\n' > "$test_dir/pinned-plugin/plugin.zsh"
ln -s "$test_dir/pinned-plugin" "$activation/home-files/.local/share/zsh/plugins/fzf-tab"
printf '#!/bin/sh\nexit 0\n' > "$activation/activate"
chmod +x "$activation/activate"

cat > "$mock_bin/uname" <<'EOF'
#!/bin/sh
case "$1" in -s) printf 'Darwin\n' ;; -m) printf 'arm64\n' ;; *) exit 1 ;; esac
EOF
cat > "$mock_bin/nix" <<'EOF'
#!/bin/sh
case "$*" in
  *--version*) printf 'nix (mock) 2.35.2\n' ;;
  *'#homeConfigurations.'*'.activationPackage'*) printf '%s\n' "$MOCK_ACTIVATION" ;;
  *'#packages.'*'.home-manager'*) printf '%s\n' "$MOCK_HM_PATH" ;;
  *) printf 'unexpected Nix arguments: %s\n' "$*" >&2; exit 1 ;;
esac
EOF
cat > "$hm_path/bin/home-manager" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_HM_LOG"
case "$*" in *generations*) printf 'mock generation 1 (current)\n' ;; esac
[ -z "${MOCK_HM_SIGNAL:-}" ] || kill -"$MOCK_HM_SIGNAL" "$PPID"
exit "${MOCK_HM_STATUS:-0}"
EOF
chmod +x "$mock_bin/uname" "$mock_bin/nix" "$hm_path/bin/home-manager"

# A real Home Manager profile for the test runner must not affect this mock home.
cat > "$mock_bin/id" <<'EOF'
#!/bin/sh
case "$1" in
  -un) printf 'system-test\n' ;;
  -u) /usr/bin/id -u ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$mock_bin/id"

assert_contains() {
  [[ "$1" == *"$2"* ]] || { printf 'Missing expected text: %s\n%s\n' "$2" "$1" >&2; exit 1; }
}
assert_not_contains() {
  [[ "$1" != *"$2"* ]] || { printf 'Unexpected text: %s\n%s\n' "$2" "$1" >&2; exit 1; }
}
assert_status() {
  [[ "$1" == "$2" ]] || { printf 'Expected status %s, got %s\n%s\n' "$2" "$1" "$3" >&2; exit 1; }
}
# Leading VAR=value arguments are environment settings; then the action.
run_home() {
  local -a settings=()
  while (($#)) && [[ "$1" == *=* ]]; do settings+=("$1"); shift; done
  status=0
  : > "$test_dir/hm.log"
  # Pin the XDG directories too: CI runners set them, and home.sh reads them.
  output=$(env HOME="$test_home" PATH="$mock_bin:$PATH" \
    XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" \
    MOCK_ACTIVATION="$activation" MOCK_HM_PATH="$hm_path" \
    MOCK_HM_LOG="$test_dir/hm.log" ${settings[@]+"${settings[@]}"} \
    bash "$test_dir/repo/bootstrap/home.sh" "$1" 2>&1) || status=$?
  scenarios=$((scenarios + 1))
}
scenarios=0
backup_log=$test_home/.local/state/system/backups.log

run_home doctor
assert_status "$status" 0 "$output"
assert_contains "$output" 'aarch64-darwin'
assert_contains "$output" 'Active profile: none'

cat > "$mock_bin/stat" <<'EOF'
#!/bin/sh
printf '123456\n'
EOF
chmod +x "$mock_bin/stat"
run_home doctor
assert_status "$status" 1 "$output"
assert_contains "$output" 'HOME is owned by UID 123456'
rm "$mock_bin/stat"

run_home check
assert_status "$status" 0 "$output"
assert_contains "$output" '5 managed files'
[[ "$output" == *$'\nResult: will activate' ]] || { printf 'check result:\n%s\n' "$output" >&2; exit 1; }

# Paths in the way are listed for switch to move aside; check moves nothing.
printf 'my local config\n' > "$test_home/.zshrc"
cp "$activation/home-files/.zshenv" "$test_home/.zshenv"
mkdir -p "$test_home/.config/nvim" "$test_home/.local/share/zsh/plugins/fzf-tab"
printf 'my local config\n' > "$test_home/.config/nvim/init.lua"
ln -s "$repo_root/starship/.config/starship.toml" "$test_home/.config/starship.toml"
run_home check
assert_status "$status" 0 "$output"
assert_contains "$output" '.zshrc (existing file differs)'
assert_contains "$output" '.zshenv (existing file matches but is not managed by Home Manager)'
assert_contains "$output" '.config/nvim/init.lua (existing file differs)'
assert_contains "$output" '.config/starship.toml (managed by another source:'
assert_contains "$output" 'fzf-tab (existing directory or file has a different type)'
assert_contains "$output" 'Result: will activate and move 5 path(s) aside'
[[ "$(cat "$test_home/.zshrc")" == 'my local config' && ! -e "$backup_log" ]] ||
  { printf 'check moved or logged a path\n' >&2; exit 1; }
rm -r "$test_home/.zshrc" "$test_home/.zshenv" "$test_home/.config/nvim/init.lua" "$test_home/.config/starship.toml" \
  "$test_home/.local/share/zsh/plugins/fzf-tab"

# A parent path in the way is not moved: check and switch refuse.
mv "$test_home/.config" "$test_dir/real-config"
ln -s "$test_dir/real-config" "$test_home/.config"
run_home check
assert_status "$status" 1 "$output"
assert_contains "$output" "$test_home/.config (parent directory is a symlink)"
assert_contains "$output" 'not moved automatically'
run_home switch
assert_status "$status" 1 "$output"
[[ ! -s "$test_dir/hm.log" ]] ||
  { printf 'switch acted despite a parent path in the way\n' >&2; exit 1; }
rm "$test_home/.config"
mv "$test_dir/real-config" "$test_home/.config"

ln -s "$test_dir/missing" "$test_home/.zshrc"
run_home doctor
assert_status "$status" 1 "$output"
assert_contains "$output" 'Broken link:'
rm "$test_home/.zshrc"

mkdir -p "$test_home/.local/bin"
ln -s "$repo_root/zsh/.local/bin/zsh-plugin-sync" "$test_home/.local/bin/zsh-plugin-sync"
run_home doctor
assert_status "$status" 1 "$output"
assert_contains "$output" 'zsh-plugin-sync'
rm "$test_home/.local/bin/zsh-plugin-sync"

# An interrupted activation puts every moved path back.
printf 'my local config\n' > "$test_home/.zshrc"
run_home MOCK_HM_SIGNAL=TERM switch
assert_status "$status" 143 "$output"
[[ "$(cat "$test_home/.zshrc")" == 'my local config' && ! -e "$test_home/.zshrc.pre-system" ]] ||
  { printf 'interrupted switch did not restore .zshrc\n%s\n' "$output" >&2; exit 1; }
rm "$test_home/.zshrc"

# A failed activation puts every moved path back and records nothing.
printf 'my local config\n' > "$test_home/.zshrc"
printf 'old backup\n' > "$test_home/.zshrc.pre-system"
run_home MOCK_HM_STATUS=1 switch
assert_status "$status" 1 "$output"
assert_contains "$output" 'moved paths were put back'
[[ "$(cat "$test_home/.zshrc")" == 'my local config' && "$(cat "$test_home/.zshrc.pre-system")" == 'old backup' ]] ||
  { printf 'failed switch did not restore .zshrc\n%s\n' "$output" >&2; exit 1; }
[[ ! -e "$test_home/.zshrc.pre-system.1" && ! -e "$test_home/.config/system/checkout" ]] ||
  { printf 'failed switch left a backup or recorded the checkout\n' >&2; exit 1; }

# Switch moves the path aside without replacing an earlier backup, logs it,
# activates, and records the checkout.
run_home switch
assert_status "$status" 0 "$output"
assert_contains "$output" "Moved aside: $test_home/.zshrc -> $test_home/.zshrc.pre-system.1"
assert_contains "$output" 'Activating through pinned Home Manager'
assert_contains "$(cat "$test_dir/hm.log")" "--flake path:$test_dir/repo#aarch64-darwin switch"
[[ ! -e "$test_home/.zshrc" && "$(cat "$test_home/.zshrc.pre-system.1")" == 'my local config' &&
  "$(cat "$test_home/.zshrc.pre-system")" == 'old backup' ]] ||
  { printf 'switch did not move .zshrc to a fresh backup name\n' >&2; exit 1; }
assert_contains "$(cat "$backup_log")" "$test_home/.zshrc"$'\t'"$test_home/.zshrc.pre-system.1"
[[ "$(cat "$test_home/.config/system/checkout")" == "$test_dir/repo" ]] ||
  { printf 'switch did not record the checkout for pkg\n' >&2; exit 1; }
rm "$test_home/.zshrc.pre-system" "$test_home/.zshrc.pre-system.1"
ln -s "$hm_path/bin/home-manager" "$mock_bin/home-manager"

run_home status
assert_status "$status" 0 "$output"
assert_contains "$output" 'mock generation 1 (current)'

run_home rollback
assert_status "$status" 1 "$output"
assert_contains "$output" 'nothing to roll back'
mkdir -p "$test_home/.local/state/nix/profiles"
ln -s "$activation" "$test_home/.local/state/nix/profiles/home-manager"
run_home rollback
assert_status "$status" 0 "$output"
assert_contains "$(cat "$test_dir/hm.log")" 'switch --rollback'

run_home doctor
assert_status "$status" 1 "$output"
assert_contains "$output" "Missing managed path: $test_home/.zshrc"
assert_contains "$output" 'Run check and switch to restore'

ln -s "$activation/home-files/.zshenv" "$test_home/.zshenv"
ln -s "$activation/home-files/.zshrc" "$test_home/.zshrc"
ln -s "$activation/home-files/.config/starship.toml" "$test_home/.config/starship.toml"
ln -s "$activation/home-files/.config/nvim/init.lua" "$test_home/.config/nvim/init.lua"
ln -s "$activation/home-files/.local/share/zsh/plugins/fzf-tab" "$test_home/.local/share/zsh/plugins/fzf-tab"
run_home doctor
assert_status "$status" 0 "$output"
assert_contains "$output" 'Active home files: 5 checked'

# The built generation is active and every path is in place: nothing to do.
run_home check
assert_contains "$output" 'Result: already active'
run_home switch
assert_status "$status" 0 "$output"
assert_contains "$output" "Already active: $activation"
[[ ! -s "$test_dir/hm.log" ]] || { printf 'switch ran Home Manager with nothing to change\n' >&2; exit 1; }
# A missing managed path still needs the switch.
rm "$test_home/.zshenv"
run_home check
[[ "$output" == *$'\nResult: will activate' ]] || { printf 'check result:\n%s\n' "$output" >&2; exit 1; }
run_home switch
assert_contains "$(cat "$test_dir/hm.log")" 'switch'
ln -s "$activation/home-files/.zshenv" "$test_home/.zshenv"
# Another generation is active with every path in place: the build must still be activated.
mkdir -p "$test_dir/older-generation"
ln -sfn "$test_dir/older-generation" "$test_home/.local/state/nix/profiles/home-manager"
run_home check
[[ "$output" == *$'\nResult: will activate' ]] || { printf 'check with another generation active:\n%s\n' "$output" >&2; exit 1; }
run_home switch
assert_contains "$(cat "$test_dir/hm.log")" 'switch'
ln -sfn "$activation" "$test_home/.local/state/nix/profiles/home-manager"

rm "$test_home/.config/starship.toml"
ln -s "$test_dir/missing" "$test_home/.config/starship.toml"
run_home doctor
assert_status "$status" 1 "$output"
assert_contains "$output" "Broken managed link: $test_home/.config/starship.toml"
assert_contains "$output" 'Remove or repair 1 broken link'

printf 'Home Manager wrapper tests passed (%s scenarios).\n' "$scenarios"
