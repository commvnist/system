#!/usr/bin/env bash
# Run with: bash tests/test_sys.sh. Runs bin/sys against a scratch checkout
# with a real Git remote, whose home.sh, update.sh, install.sh and pkg are
# stubs that log their calls, in a temporary home.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
checkout=$test_dir/checkout
remote=$test_dir/remote.git
test_home=$test_dir/home
log=$test_dir/calls.log
scenarios=0

git_quiet() { git -c init.defaultBranch=main -c user.name=test -c user.email=test@example.invalid "$@" >/dev/null 2>&1; }

mkdir -p "$checkout/bootstrap" "$checkout/bin" "$test_home"
printf '{ }\n' > "$checkout/flake.nix"
printf 'lock 1\n' > "$checkout/flake.lock"
cat > "$checkout/bootstrap/home.sh" <<'EOF'
printf 'home %s\n' "$*" >> "$MOCK_LOG"
exit "${MOCK_HOME_STATUS:-0}"
EOF
cat > "$checkout/bootstrap/update.sh" <<'EOF'
printf 'update %s\n' "$*" >> "$MOCK_LOG"
printf 'lock 2\n' > "$(dirname "$0")/../flake.lock"
[ -z "${MOCK_UPDATE_SIGNAL:-}" ] || kill -"$MOCK_UPDATE_SIGNAL" "$PPID"
exit "${MOCK_UPDATE_STATUS:-0}"
EOF
cat > "$checkout/install.sh" <<'EOF'
printf 'install %s\n' "$*" >> "$MOCK_LOG"
EOF
cat > "$checkout/bin/pkg" <<'EOF'
printf 'pkg %s checkout=%s\n' "$*" "$SYSTEM_CHECKOUT" >> "$MOCK_LOG"
EOF
git_quiet init "$checkout"
git_quiet -C "$checkout" add -A
git_quiet -C "$checkout" commit -m initial
git_quiet clone --bare "$checkout" "$remote"
git_quiet -C "$checkout" remote add origin "$remote"
git_quiet -C "$checkout" fetch origin
git_quiet -C "$checkout" branch --set-upstream-to=origin/main main
# A second clone pushes new commits to the remote.
git_quiet clone "$remote" "$test_dir/other"

record_checkout() {
  mkdir -p "$test_home/.config/system"
  printf '%s\n' "$1" > "$test_home/.config/system/checkout"
}
push_remote_commit() {
  printf '%s\n' "$1" > "$test_dir/other/$1"
  git_quiet -C "$test_dir/other" add -A
  git_quiet -C "$test_dir/other" commit -m "$1"
  git_quiet -C "$test_dir/other" push origin main
}

assert_contains() {
  [[ "$1" == *"$2"* ]] || { printf 'Missing expected text: %s\n---\n%s\n' "$2" "$1" >&2; exit 1; }
}
assert_not_contains() {
  [[ "$1" != *"$2"* ]] || { printf 'Unexpected text: %s\n---\n%s\n' "$2" "$1" >&2; exit 1; }
}
assert_status() {
  [[ "$1" == "$2" ]] || { printf 'Expected status %s, got %s\n%s\n' "$2" "$1" "$3" >&2; exit 1; }
}

# Leading VAR=value arguments are environment settings; the rest are sys's.
run_sys() {
  local -a settings=()
  while (($#)) && [[ "$1" == *=* ]]; do settings+=("$1"); shift; done
  : > "$log"
  status=0
  output=$(env -i HOME="$test_home" PATH="/usr/bin:/bin" MOCK_LOG="$log" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    ${settings[@]+"${settings[@]}"} bash "$repo_root/bin/sys" "$@" 2>&1) || status=$?
  calls=$(cat "$log")
  scenarios=$((scenarios + 1))
}

# Checkout discovery: none recorded, recorded, overridden, and not a checkout.
run_sys path
assert_status "$status" 1 "$output"
assert_contains "$output" 'no checkout recorded'
assert_contains "$output" 'run ./install.sh'

record_checkout "$checkout"
run_sys path
assert_status "$status" 0 "$output"
[[ "$output" == "$checkout" ]] || { printf 'path printed: %s\n' "$output" >&2; exit 1; }

run_sys SYSTEM_CHECKOUT="$test_dir/other" path
assert_status "$status" 0 "$output"
[[ "$output" == "$test_dir/other" ]] || { printf 'SYSTEM_CHECKOUT path printed: %s\n' "$output" >&2; exit 1; }

record_checkout "$test_dir/missing"
run_sys path
assert_status "$status" 1 "$output"
assert_contains "$output" "$test_dir/missing is not a system checkout"
record_checkout "$checkout"

# Configuration commands run the checkout's home.sh; generations is its status.
for command in switch check rollback doctor; do
  run_sys "$command"
  assert_status "$status" 0 "$output"
  [[ "$calls" == "home $command" ]] || { printf '%s called: %s\n' "$command" "$calls" >&2; exit 1; }
done
run_sys generations
[[ "$calls" == 'home status' ]] || { printf 'generations called: %s\n' "$calls" >&2; exit 1; }
run_sys MOCK_HOME_STATUS=1 switch
assert_status "$status" 1 "$output"
run_sys switch now
assert_status "$status" 1 "$output"
assert_contains "$output" 'switch takes no arguments'
[[ -z "$calls" ]] || { printf 'switch with an argument still called: %s\n' "$calls" >&2; exit 1; }

# pkg and setup run the checkout's own scripts with the arguments unchanged.
run_sys pkg add 'two words'
assert_status "$status" 0 "$output"
[[ "$calls" == "pkg add two words checkout=$checkout" ]] || { printf 'pkg called: %s\n' "$calls" >&2; exit 1; }
run_sys setup --yes
[[ "$calls" == 'install --yes' ]] || { printf 'setup called: %s\n' "$calls" >&2; exit 1; }

run_sys frobnicate
assert_status "$status" 2 "$output"
assert_contains "$output" 'unknown command: frobnicate'
run_sys
assert_status "$status" 2 "$output"
run_sys --help
assert_status "$status" 0 "$output"
assert_contains "$output" 'Usage: sys <command>'

# Status reads Git state from the last fetch, then runs doctor.
run_sys SHELL=/bin/zsh status
assert_status "$status" 0 "$output"
assert_contains "$output" "Checkout: $checkout"
assert_contains "$output" 'Branch: main, no uncommitted changes'
assert_contains "$output" 'Upstream: origin/main, 0 behind and 0 ahead'
assert_contains "$output" 'Login shell: /bin/zsh'
assert_contains "$calls" 'home doctor'

push_remote_commit remote-1
git_quiet -C "$checkout" fetch origin
printf 'edit\n' >> "$checkout/flake.nix"
run_sys status
assert_contains "$output" 'Branch: main, 1 uncommitted change(s)'
assert_contains "$output" '1 behind and 0 ahead'
assert_contains "$output" 'Run sys update to pull and apply 1 commit(s).'

# Update refuses over local edits and changes nothing.
run_sys update
assert_status "$status" 1 "$output"
assert_contains "$output" 'has uncommitted changes'
[[ -z "$calls" ]] || { printf 'update over local edits called: %s\n' "$calls" >&2; exit 1; }
git_quiet -C "$checkout" checkout -- flake.nix

# Untracked files do not block it; it fast-forwards, then switches.
printf 'scratch\n' > "$checkout/untracked.txt"
push_remote_commit remote-2
run_sys update
assert_status "$status" 0 "$output"
[[ -f "$checkout/remote-2" ]] || { printf 'update did not pull remote-2\n%s\n' "$output" >&2; exit 1; }
[[ "$calls" == 'home switch' ]] || { printf 'update called: %s\n' "$calls" >&2; exit 1; }
rm "$checkout/untracked.txt"

# A diverged branch is not merged, and nothing is switched.
push_remote_commit remote-3
printf 'local\n' > "$checkout/local-change"
git_quiet -C "$checkout" add -A
git_quiet -C "$checkout" commit -m local
head_before=$(git -C "$checkout" rev-parse HEAD)
# Even with Git set to merge on pull, and able to make the merge commit,
# update must not merge.
run_sys GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=pull.rebase GIT_CONFIG_VALUE_0=false \
  GIT_CONFIG_KEY_1=user.name GIT_CONFIG_VALUE_1=test \
  GIT_CONFIG_KEY_2=user.email GIT_CONFIG_VALUE_2=test@example.invalid GIT_MERGE_AUTOEDIT=no update
assert_status "$status" 1 "$output"
assert_contains "$output" 'pull failed'
[[ -z "$calls" ]] || { printf 'diverged update called: %s\n' "$calls" >&2; exit 1; }
[[ "$(git -C "$checkout" rev-parse HEAD)" == "$head_before" ]] || { printf 'diverged update moved HEAD\n' >&2; exit 1; }
git_quiet -C "$checkout" reset --hard origin/main

git_quiet -C "$checkout" branch --unset-upstream
run_sys update
assert_status "$status" 1 "$output"
assert_contains "$output" 'has no upstream'
run_sys status
assert_contains "$output" 'Upstream: none'
git_quiet -C "$checkout" branch --set-upstream-to=origin/main main

# Upgrade: success keeps the new lock; a failed update or switch restores it.
printf 'lock 1\n' > "$checkout/flake.lock"
run_sys upgrade nixpkgs
assert_status "$status" 0 "$output"
[[ "$calls" == $'update nixpkgs\nhome switch' ]] || { printf 'upgrade called: %s\n' "$calls" >&2; exit 1; }
[[ "$(cat "$checkout/flake.lock")" == 'lock 2' ]] || { printf 'upgrade did not keep the new lock\n' >&2; exit 1; }
assert_contains "$output" 'Commit flake.lock'

for failing in MOCK_UPDATE_STATUS=1 MOCK_HOME_STATUS=1; do
  printf 'lock 1\n' > "$checkout/flake.lock"
  run_sys "$failing" upgrade
  assert_status "$status" 1 "$output"
  assert_contains "$output" 'flake.lock was restored'
  [[ "$(cat "$checkout/flake.lock")" == 'lock 1' ]] || { printf '%s: flake.lock not restored\n' "$failing" >&2; exit 1; }
done
# An interrupt or a closed terminal also puts flake.lock back.
for signal_status in TERM:143 HUP:129 INT:130; do
  printf 'lock 1\n' > "$checkout/flake.lock"
  run_sys MOCK_UPDATE_SIGNAL="${signal_status%%:*}" TMPDIR="$test_dir" upgrade
  assert_status "$status" "${signal_status##*:}" "$output"
  [[ "$(cat "$checkout/flake.lock")" == 'lock 1' ]] || { printf '%s: flake.lock not restored\n' "$signal_status" >&2; exit 1; }
  [[ -z "$(find "$test_dir" -maxdepth 1 -name 'sys-flake-lock.*')" ]] || { printf '%s left a lock copy behind\n' "$signal_status" >&2; exit 1; }
done
[[ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ]] ||
  { printf 'upgrade left files in the checkout:\n%s\n' "$(git -C "$checkout" status --porcelain)" >&2; exit 1; }
git_quiet -C "$checkout" checkout -- flake.lock

# Edit opens the checkout in the editor, with the editor's own arguments.
# shellcheck disable=SC2016 # expanded by the stub editor
printf '#!/bin/sh\nprintf "editor %%s in %%s\\n" "$*" "$PWD" >> "$MOCK_LOG"\nexit "${MOCK_EDITOR_STATUS:-0}"\n' \
  > "$test_dir/editor"
chmod +x "$test_dir/editor"
run_sys EDITOR="$test_dir/editor --wait" edit
assert_status "$status" 0 "$output"
[[ "$calls" == "editor --wait . in $checkout" ]] || { printf 'edit called: %s\n' "$calls" >&2; exit 1; }
assert_contains "$output" 'Run sys switch'
run_sys EDITOR="$test_dir/editor" MOCK_EDITOR_STATUS=3 edit
assert_status "$status" 1 "$output"
assert_contains "$output" 'exited with an error'

# The installed sys brings its own Bash and Git: with an empty PATH it still
# finds the checkout and reads its Git state.
if real_nix=$(command -v nix); then
  system=$("$real_nix" --extra-experimental-features 'nix-command flakes' eval --raw --impure --expr builtins.currentSystem)
  activation=$("$real_nix" --extra-experimental-features 'nix-command flakes' build --no-update-lock-file \
    --no-link --print-out-paths "path:$repo_root#checks.$system.activation")
  mkdir -p "$test_dir/empty-path"
  status=0
  output=$(env -i HOME="$test_home" PATH="$test_dir/empty-path" SYSTEM_CHECKOUT="$checkout" MOCK_LOG="$log" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    "$activation/home-files/.local/bin/sys" update 2>&1) || status=$?
  assert_status "$status" 0 "$output"
  assert_contains "$output" "Pulling $checkout"
  scenarios=$((scenarios + 1))
else
  printf 'nix is required for the installed sys check\n' >&2
  exit 1
fi

printf 'sys tests passed (%s scenarios).\n' "$scenarios"
