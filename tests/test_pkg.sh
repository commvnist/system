#!/usr/bin/env bash
# Run with: bash tests/test_pkg.sh. Runs bin/pkg against a scratch checkout
# whose Home Manager wrapper is a stub and whose nix is a mock, in a temporary
# home; then evaluates nix/package-status.nix with the real Nix against this
# repository's pinned flake (no packages are built).
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
checkout=$test_dir/checkout
test_home=$test_dir/home
mock_bin=$test_dir/bin
log=$test_dir/calls.log
scenarios=0
real_nix=$(command -v nix || true)
real_jq=$(command -v jq) || { printf 'jq is required for this test\n' >&2; exit 1; }

mkdir -p "$checkout/bootstrap" "$checkout/nix" "$mock_bin" "$test_home"
touch "$checkout/flake.nix"
cp "$repo_root/bootstrap/lib.sh" "$checkout/bootstrap/lib.sh"
cp "$repo_root/nix/package-status.nix" "$checkout/nix/"
ln -s "$real_jq" "$mock_bin/jq"
cat > "$checkout/bootstrap/home.sh" <<'EOF'
if [ -n "${MOCK_SWITCH_SIGNAL:-}" ]; then kill -s "$MOCK_SWITCH_SIGNAL" "$PPID"; fi
if [ -n "${MOCK_SWITCH_SLEEP:-}" ]; then
  printf 'start\n' >> "$MOCK_LOG"; sleep "$MOCK_SWITCH_SLEEP"; printf 'end\n' >> "$MOCK_LOG"
fi
printf 'home %s list=%s\n' "$*" "$(grep -c '^  "' "$(dirname "$0")/../nix/packages.nix")" >> "$MOCK_LOG"
exit "${MOCK_SWITCH_STATUS:-0}"
EOF
# The mock answers the three Nix calls pkg makes from fixture files.
cat > "$mock_bin/nix" <<'EOF'
#!/bin/sh
printf 'nix %s\n' "$*" >> "$MOCK_LOG"
case "$*" in
  *package-status.nix*) printf 'names=%s\n' "$PKG_STATUS_NAMES" >> "$MOCK_LOG"; cat "$MOCK_STATUS_JSON" ;;
  search*) cat "$MOCK_SEARCH_JSON" ;;
  shell*) printf 'shell ran\n' ;;
  *) printf 'unexpected nix call: %s\n' "$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$mock_bin/nix"

base_list='# My packages.
# Second comment line.
[
  "bat"
  "ripgrep"
]
'
all_ok='{"hello":{"x86_64-linux":"ok","aarch64-darwin":"ok"},"jq":{"x86_64-linux":"ok","aarch64-darwin":"ok"}}'
printf '%s' "$all_ok" > "$test_dir/status.json"
cat > "$test_dir/search.json" <<'EOF'
{"legacyPackages.x86_64-linux.ripgrep":{"description":"Fast grep","pname":"ripgrep","version":"15.1.0"},
 "legacyPackages.x86_64-linux.python3Packages.rich":{"description":"","pname":"rich","version":"14.0.0"}}
EOF

assert_contains() {
  [[ "$1" == *"$2"* ]] || { printf 'Missing expected text: %s\n---\n%s\n' "$2" "$1" >&2; exit 1; }
}
assert_not_contains() {
  [[ "$1" != *"$2"* ]] || { printf 'Unexpected text: %s\n---\n%s\n' "$2" "$1" >&2; exit 1; }
}
assert_status() {
  [[ "$1" == "$2" ]] || { printf 'Expected status %s, got %s\n%s\n' "$2" "$1" "$3" >&2; exit 1; }
}
assert_list() {
  local actual
  actual=$(cat "$checkout/nix/packages.nix")
  [[ "$actual" == "$1" ]] || { printf 'packages.nix differs.\nExpected:\n%s\nActual:\n%s\n' "$1" "$actual" >&2; exit 1; }
}

# Run pkg with a fresh list and log. Leading VAR=value arguments are
# environment settings; the rest are pkg's arguments.
run_pkg() {
  local -a settings=()
  while (($#)) && [[ "$1" == *=* ]]; do settings+=("$1"); shift; done
  printf '%s' "$base_list" > "$checkout/nix/packages.nix"
  : > "$log"
  status=0
  output=$(env -i HOME="$test_home" PATH="$mock_bin:/usr/bin:/bin" SHELL=/bin/sh \
    SYSTEM_CHECKOUT="$checkout" MOCK_LOG="$log" \
    MOCK_STATUS_JSON="$test_dir/status.json" MOCK_SEARCH_JSON="$test_dir/search.json" \
    ${settings[@]+"${settings[@]}"} bash "$repo_root/bin/pkg" "$@" 2>&1) || status=$?
  calls=$(cat "$log")
  scenarios=$((scenarios + 1))
}

run_pkg list
assert_status "$status" 0 "$output"
[[ "$output" == $'bat\nripgrep' ]] || { printf 'list printed: %s\n' "$output" >&2; exit 1; }

# Add: checked on every system, inserted in sorted order with comments kept,
# switched once with the new list, and the commit reminder printed.
run_pkg add jq hello
assert_status "$status" 0 "$output"
assert_contains "$calls" 'names=jq hello'
assert_contains "$calls" 'home switch list=4'
assert_list '# My packages.
# Second comment line.
[
  "bat"
  "hello"
  "jq"
  "ripgrep"
]'
assert_contains "$output" 'Commit '

# A package already listed is not checked or switched again.
run_pkg add ripgrep
assert_status "$status" 0 "$output"
assert_contains "$output" 'Already in the list: ripgrep'
assert_not_contains "$calls" 'home '
assert_not_contains "$calls" 'nix '

# A package that does not install everywhere changes nothing.
printf '%s' '{"hello":{"x86_64-linux":"ok","aarch64-darwin":"ok"},"vscode":{"x86_64-linux":"unfree","aarch64-darwin":"ok"}}' \
  > "$test_dir/status.json"
run_pkg add hello vscode
assert_status "$status" 1 "$output"
assert_contains "$output" 'vscode on x86_64-linux: unfree'
assert_not_contains "$output" 'hello on'
assert_not_contains "$calls" 'home '
assert_list "${base_list%$'\n'}"
printf '%s' "$all_ok" > "$test_dir/status.json"

# A failed switch restores the list exactly.
run_pkg MOCK_SWITCH_STATUS=1 add hello
assert_status "$status" 1 "$output"
assert_contains "$calls" 'home switch list=3'
assert_contains "$output" 'switch failed'
assert_list "${base_list%$'\n'}"

# An interrupted switch restores the list as well.
run_pkg MOCK_SWITCH_SIGNAL=INT add hello
assert_status "$status" 130 "$output"
assert_list "${base_list%$'\n'}"

# Remove matches whole names: removing git keeps lazygit.
saved_base_list=$base_list
base_list=$'[\n  "git"\n  "lazygit"\n]\n'
run_pkg remove git
assert_status "$status" 0 "$output"
assert_list $'[\n  "lazygit"\n]'
base_list=$saved_base_list

# Remove: listed names only; a failed switch restores, a good one keeps.
run_pkg remove bat
assert_status "$status" 0 "$output"
assert_contains "$calls" 'home switch list=1'
assert_list '# My packages.
# Second comment line.
[
  "ripgrep"
]'
run_pkg remove neovim
assert_status "$status" 1 "$output"
assert_contains "$output" 'not in '
assert_not_contains "$calls" 'home '
# Matching is by whole name: a prefix of a listed package is not listed.
run_pkg remove rip
assert_status "$status" 1 "$output"
assert_contains "$output" 'not in '
run_pkg MOCK_SWITCH_STATUS=1 remove bat
assert_status "$status" 1 "$output"
assert_list "${base_list%$'\n'}"

# Names are attribute paths only; anything else never reaches Nix.
for bad in 'foo;touch x' '../x' 'nixpkgs#hello' '.hello' 'a..b' '-v'; do
  run_pkg add "$bad"
  assert_status "$status" 1 "$output"
  assert_contains "$output" 'not a nixpkgs attribute name'
  assert_not_contains "$calls" 'nix '
done

# A hand edit outside the canonical form is refused with its line.
run_pkg list
printf '[\n  "bat"\n  pkgs.ripgrep\n]\n' > "$checkout/nix/packages.nix"
output=$(env -i HOME="$test_home" PATH="$mock_bin:/usr/bin:/bin" SYSTEM_CHECKOUT="$checkout" \
  bash "$repo_root/bin/pkg" list 2>&1) && status=0 || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'packages.nix:3: unexpected line'

# Search strips the system prefix, marks installed packages, keeps dotted names.
run_pkg search grep
assert_status "$status" 0 "$output"
assert_contains "$calls" "nix search --quiet --json --inputs-from path:$checkout nixpkgs grep"
assert_contains "$output" $'ripgrep (15.1.0) [installed]\n    Fast grep'
assert_contains "$output" 'python3Packages.rich (14.0.0)'
assert_not_contains "$output" 'legacyPackages'
printf '{}' > "$test_dir/search.json"
run_pkg search nothing-matches
assert_status "$status" 1 "$output"
assert_contains "$output" 'no packages match: nothing-matches'

# Try runs the package from the pinned nixpkgs without changing the list.
run_pkg try hello hello --version
assert_status "$status" 0 "$output"
assert_contains "$calls" "nix shell --inputs-from path:$checkout nixpkgs#hello --command hello --version"
assert_list "${base_list%$'\n'}"

# Another live pkg holds the lock: refused, nothing changed. A stale lock
# (its process gone) is replaced. The lock is a symlink to the holder's pid.
lock=$test_home/.local/state/system/pkg.lock
mkdir -p "$(dirname "$lock")"
sleep 30 &
holder=$!
ln -s "$holder" "$lock"
run_pkg add hello
assert_status "$status" 1 "$output"
assert_contains "$output" "another pkg change is running (process $holder)"
assert_not_contains "$calls" 'home '
kill "$holder"
wait "$holder" 2>/dev/null || true
run_pkg add hello
assert_status "$status" 0 "$output"
assert_contains "$calls" 'home switch list=3'
[[ ! -e "$lock" && ! -L "$lock" ]] || { printf 'lock left behind after a successful run\n' >&2; exit 1; }

# Concurrent changes after a stale lock: exactly the runs that report
# success have their names in the list, and no two switches overlap. Before
# the guard, every waiting run replaced the stale lock and all of them
# switched at once, keeping one name.
ln -s "$holder" "$lock"
printf '%s' "$base_list" > "$checkout/nix/packages.nix"
: > "$log"
race_dir=$test_dir/race
mkdir -p "$race_dir"
printf '{' > "$test_dir/race-status.json"
for i in 1 2 3 4 5 6 7 8; do
  [[ $i == 1 ]] || printf ',' >> "$test_dir/race-status.json"
  printf '"race%s":{"x86_64-linux":"ok"}' "$i" >> "$test_dir/race-status.json"
done
printf '}' >> "$test_dir/race-status.json"
for i in 1 2 3 4 5 6 7 8; do
  env -i HOME="$test_home" PATH="$mock_bin:/usr/bin:/bin" SYSTEM_CHECKOUT="$checkout" \
    MOCK_LOG="$log" MOCK_STATUS_JSON="$test_dir/race-status.json" MOCK_SWITCH_SLEEP=0.5 \
    bash "$repo_root/bin/pkg" add "race$i" > "$race_dir/out.$i" 2>&1 &
done
wait
reported=$(grep -l '^Added' "$race_dir"/out.* | wc -l | tr -d ' ')
kept=$(grep -c '"race' "$checkout/nix/packages.nix" || true)
overlap=$(awk '/^start/{n++; if (n>1) bad=1} /^end/{n--} END{print bad+0}' "$log")
[[ "$reported" -ge 1 && "$reported" == "$kept" && "$overlap" == 0 ]] || {
  printf 'concurrent adds: %s reported added, %s kept, overlapping switches=%s\n' "$reported" "$kept" "$overlap" >&2
  cat "$race_dir"/out.* >&2
  exit 1
}
scenarios=$((scenarios + 1))

# Without SYSTEM_CHECKOUT, pkg acts on the checkout it lives in.
mkdir -p "$checkout/bin"
cp "$repo_root/bin/pkg" "$checkout/bin/pkg"
printf '%s' "$base_list" > "$checkout/nix/packages.nix"
output=$(env -i HOME="$test_home" PATH="$mock_bin:/usr/bin:/bin" bash "$checkout/bin/pkg" list 2>&1) &&
  status=0 || status=$?
assert_status "$status" 0 "$output"
[[ "$output" == $'bat\nripgrep' ]] || { printf 'list from its own checkout printed: %s\n' "$output" >&2; exit 1; }
output=$(env -i HOME="$test_home" PATH="$mock_bin:/usr/bin:/bin" SYSTEM_CHECKOUT="$test_dir/missing" \
  bash "$checkout/bin/pkg" list 2>&1) && status=0 || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" "$test_dir/missing is not a system checkout"
scenarios=$((scenarios + 2))

# The real checker against the pinned flake.
if [[ -z "$real_nix" ]]; then
  printf 'nix is required for the package-status check\n' >&2
  exit 1
fi
statuses=$(PKG_STATUS_FLAKE="path:$repo_root" PKG_STATUS_NAMES="ripgrep python3Packages.requests no-such-package-xyz vscode wl-clipboard lib strace makehuman" \
  "$real_nix" --extra-experimental-features 'nix-command flakes' eval --json --impure \
  --file "$repo_root/nix/package-status.nix" 2>/dev/null)
check_status() {
  local actual
  actual=$(printf '%s' "$statuses" | jq -r --arg n "$1" --arg s "$2" '.[$n][$s]')
  [[ "$actual" == "$3" ]] || { printf 'status of %s on %s: expected %s, got %s\n' "$1" "$2" "$3" "$actual" >&2; exit 1; }
}
for system in x86_64-linux aarch64-linux x86_64-darwin aarch64-darwin; do
  check_status ripgrep "$system" ok
  check_status python3Packages.requests "$system" ok
  check_status no-such-package-xyz "$system" missing
  check_status vscode "$system" unfree
  check_status lib "$system" 'not a package'
done
check_status wl-clipboard x86_64-linux ok
check_status wl-clipboard aarch64-darwin 'fails to evaluate'
check_status strace x86_64-linux ok
check_status strace aarch64-darwin unsupported
check_status makehuman x86_64-linux broken
scenarios=$((scenarios + 1))

# The installed pkg carries its own jq: with only nix on PATH it still
# reaches the checker and reports the package as missing.
system=$("$real_nix" --extra-experimental-features 'nix-command flakes' eval --raw --impure --expr builtins.currentSystem)
activation=$("$real_nix" --extra-experimental-features 'nix-command flakes' build --no-update-lock-file \
  --no-link --print-out-paths "path:$repo_root#checks.$system.activation")
mkdir -p "$test_dir/only-nix" "$test_dir/wrapper-home"
ln -s "$real_nix" "$test_dir/only-nix/nix"
status=0
output=$(env -i HOME="$test_dir/wrapper-home" PATH="$test_dir/only-nix:/usr/bin:/bin" SYSTEM_CHECKOUT="$repo_root" \
  "$activation/home-files/.local/bin/pkg" add no-such-package-xyz 2>&1) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" "no-such-package-xyz on $system: missing"
scenarios=$((scenarios + 1))

printf 'pkg tests passed (%s scenarios).\n' "$scenarios"
