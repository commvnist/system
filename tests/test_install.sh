#!/usr/bin/env bash
# Run with: bash tests/test_install.sh. Runs install.sh from a temporary copy
# of the repository whose Nix installer and Home Manager wrapper are stubs, in
# a temporary home, so no host state is read or changed.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
checkout=$test_dir/checkout
test_home=$test_dir/home
mock_bin=$test_dir/bin
log=$test_dir/calls.log
scenarios=0

mkdir -p "$checkout/bootstrap" "$mock_bin" "$test_dir/os"
cp "$repo_root/install.sh" "$repo_root/mise.toml" "$checkout/"
# Point the host paths at test fixtures; fail loudly if either constant moves.
sed "s|^nix_default_profile=/nix/var/nix/profiles/default$|nix_default_profile=$test_dir/default-profile|" \
  "$repo_root/bootstrap/lib.sh" > "$checkout/bootstrap/lib.sh"
sed -i.orig -e "s|^shells_file=/etc/shells$|shells_file=$test_dir/shells|" \
  -e "s|^nix_store_root=/nix$|nix_store_root=$test_dir/nix|" "$checkout/install.sh"
grep -q "^nix_default_profile=$test_dir/default-profile$" "$checkout/bootstrap/lib.sh"
grep -q "^shells_file=$test_dir/shells$" "$checkout/install.sh"
grep -q "^nix_store_root=$test_dir/nix$" "$checkout/install.sh"

# The stub installer "installs" Nix the way single-user Nix does: a profile
# script that puts ~/.nix-profile/bin on PATH.
cat > "$checkout/bootstrap/install-nix.sh" <<'EOF'
printf 'install-nix %s\n' "$*" >> "$MOCK_LOG"
if [[ "$*" == '--dry-run --yes' ]]; then
  printf 'Build users: nixbld1 through nixbld32\nInstall options: --mode multi --first-uid 351 --group-gid 350 --user-count 32\n'
  exit "${MOCK_NIX_PLAN_STATUS:-0}"
fi
if [[ "${MOCK_NIX_INSTALL_CREATES:-}" == 1 ]]; then
  mkdir -p "$HOME/.nix-profile/bin" "$HOME/.nix-profile/etc/profile.d"
  printf '#!/bin/sh\nprintf "nix (mock) 2.35.2\\n"\n' > "$HOME/.nix-profile/bin/nix"
  chmod +x "$HOME/.nix-profile/bin/nix"
  printf 'export PATH="$HOME/.nix-profile/bin:$PATH" NIX_SSL_CERT_FILE=from-profile\n' \
    > "$HOME/.nix-profile/etc/profile.d/nix.sh"
fi
exit "${MOCK_NIX_INSTALL_STATUS:-0}"
EOF
# The stub wrapper records which nix it would use, and a successful switch
# provides mise the way the real profile does.
cat > "$checkout/bootstrap/home.sh" <<'EOF'
printf 'home %s nix=%s cert=%s\n' "$*" "$(command -v nix || printf none)" \
  "${NIX_SSL_CERT_FILE:-unset}" >> "$MOCK_LOG"
if [[ "$1" == check ]]; then
  printf 'mock preview\nResult: %s\n' "${MOCK_CHECK_RESULT:-will activate}"
  exit "${MOCK_CHECK_STATUS:-0}"
fi
if [[ "$1" == switch && "${MOCK_HOME_STATUS:-0}" == 0 ]]; then
  mkdir -p "$HOME/.nix-profile/bin"
  printf '#!/bin/sh\nprintf "mise %%s\\n" "$*" >> "$MOCK_LOG"\nexit "${MOCK_MISE_STATUS:-0}"\n' \
    > "$HOME/.nix-profile/bin/mise"
  chmod +x "$HOME/.nix-profile/bin/mise"
  # Home Manager also installs Zsh; it must never become the login shell.
  printf '#!/bin/sh\nexit 0\n' > "$HOME/.nix-profile/bin/zsh"
  chmod +x "$HOME/.nix-profile/bin/zsh"
fi
exit "${MOCK_HOME_STATUS:-0}"
EOF
printf '#!/bin/sh\nprintf "nix (mock) 2.35.2\\n"\n' > "$test_dir/present-nix"
chmod +x "$test_dir/present-nix"
printf '#!/bin/sh\nexit 0\n' > "$test_dir/os/zsh"
chmod +x "$test_dir/os/zsh"
# A real store Zsh is executable and may be listed in /etc/shells.
nix_zsh=$test_dir/nix/store/abc-zsh/bin/zsh
mkdir -p "$(dirname "$nix_zsh")"
cp "$test_dir/os/zsh" "$nix_zsh"
printf '# valid shells\n/bin/sh\n%s\n%s\n%s\n%s\n' "$nix_zsh" \
  "$test_home/.nix-profile/bin/zsh" "$test_dir/os/missing/zsh" "$test_dir/os/zsh" > "$test_dir/shells"
# chsh is a stub that records its arguments; MOCK_CHSH_STATUS makes it fail.
cat > "$mock_bin/chsh" <<'EOF'
#!/bin/sh
printf 'chsh %s\n' "$*" >> "$MOCK_LOG"
exit "${MOCK_CHSH_STATUS:-0}"
EOF
chmod +x "$mock_bin/chsh"

assert_contains() {
  [[ "$1" == *"$2"* ]] || { printf 'Missing expected text: %s\n---\n%s\n' "$2" "$1" >&2; exit 1; }
}
assert_not_contains() {
  [[ "$1" != *"$2"* ]] || { printf 'Unexpected text: %s\n---\n%s\n' "$2" "$1" >&2; exit 1; }
}
assert_status() {
  [[ "$1" == "$2" ]] || { printf 'Expected status %s, got %s\n%s\n' "$2" "$1" "$3" >&2; exit 1; }
}

# Each scenario starts from an empty home. Extra arguments are VAR=value
# settings, then -- and the installer's arguments.
run_install() {
  local -a settings=()
  while (($#)) && [[ "$1" != -- ]]; do settings+=("$1"); shift; done
  shift
  rm -rf "$test_home" "$log"
  mkdir -p "$test_home"
  : > "$log"
  status=0
  output=$(env -i HOME="$test_home" PATH="$mock_bin:/usr/bin:/bin" SHELL=/bin/bash \
    MOCK_LOG="$log" ${settings[@]+"${settings[@]}"} \
    bash "$checkout/install.sh" "$@" 2>&1 < /dev/null) || status=$?
  calls=$(cat "$log")
  scenarios=$((scenarios + 1))
}

# As run_install, with a terminal on stdin that receives $1 and a newline.
run_install_tty() {
  local answer=$1; shift
  local -a settings=()
  while (($#)) && [[ "$1" != -- ]]; do settings+=("$1"); shift; done
  shift
  rm -rf "$test_home" "$log"
  mkdir -p "$test_home"
  : > "$log"
  status=0
  output=$(env -i HOME="$test_home" PATH="$mock_bin:/usr/bin:/bin" SHELL=/bin/bash \
    MOCK_LOG="$log" ${settings[@]+"${settings[@]}"} \
    python3 -c '
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash"] + sys.argv[2:])
os.write(fd, sys.argv[1].encode() + b"\n")
out = b""
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
sys.stdout.write(out.decode(errors="replace"))
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
' "$answer" "$checkout/install.sh" "$@" 2>&1) || status=$?
  calls=$(cat "$log")
  scenarios=$((scenarios + 1))
}

ln -sf "$test_dir/present-nix" "$mock_bin/nix"

# Nix present, configuration not active, login shell Bash: one plan names the
# activation and the OS Zsh (never a Nix one). Without a terminal or --yes
# nothing changes.
run_install --
assert_status "$status" 1 "$output"
assert_contains "$calls" "home check nix=$mock_bin/nix"
assert_contains "$output" '  - Activate this configuration'
assert_contains "$output" "  - Make $test_dir/os/zsh your login shell"
assert_not_contains "$output" "$nix_zsh your login shell"
assert_not_contains "$output" "$test_home/.nix-profile/bin/zsh your login shell"
assert_contains "$output" 'run ./install.sh --yes'
assert_not_contains "$calls" 'home switch'
assert_not_contains "$calls" 'chsh'

# --yes carries out the whole plan without asking.
run_install -- --yes
assert_status "$status" 0 "$output"
assert_contains "$calls" "home switch nix=$mock_bin/nix"
assert_contains "$calls" "mise trust $checkout/mise.toml"
assert_contains "$calls" "chsh -s $test_dir/os/zsh"
assert_contains "$output" "Login shell set to $test_dir/os/zsh"
assert_contains "$output" 'Manage this machine from now on with sys'

# At a terminal, one "y" carries out the plan; anything else changes nothing.
run_install_tty y --
assert_status "$status" 0 "$output"
assert_contains "$output" 'Proceed? [y/N]'
assert_contains "$calls" 'home switch'
assert_contains "$calls" "chsh -s $test_dir/os/zsh"
for answer in '' n; do
  run_install_tty "$answer" --
  assert_status "$status" 1 "$output"
  assert_contains "$output" 'Nothing was changed'
  assert_not_contains "$calls" 'home switch'
  assert_not_contains "$calls" 'chsh'
done

# Everything already set up: no question, no switch, no chsh.
run_install MOCK_CHECK_RESULT='already active' SHELL=/usr/bin/zsh --
assert_status "$status" 0 "$output"
assert_contains "$output" 'Already Zsh: /usr/bin/zsh'
assert_contains "$output" 'Everything is already set up; nothing was changed.'
assert_not_contains "$output" 'Plan'
assert_not_contains "$calls" 'home switch'
assert_not_contains "$calls" 'chsh'

# Only the login shell is left: the plan and run touch nothing else.
run_install MOCK_CHECK_RESULT='already active' -- --yes
assert_status "$status" 0 "$output"
assert_not_contains "$output" 'Activate this configuration'
assert_not_contains "$calls" 'home switch'
assert_contains "$calls" "chsh -s $test_dir/os/zsh"

# Paths in the way are named in the plan as moved aside.
run_install MOCK_CHECK_RESULT='will activate and move 2 path(s) aside' SHELL=/usr/bin/zsh -- --dry-run
assert_status "$status" 0 "$output"
assert_contains "$output" '  - Activate this configuration and move 2 path(s) aside (listed above, to <path>.pre-system)'
assert_contains "$output" 'Dry run complete. Nothing was changed.'
assert_not_contains "$calls" 'home switch'
run_install MOCK_CHECK_RESULT='will activate and move 2 path(s) aside' SHELL=/usr/bin/zsh -- --yes
assert_status "$status" 0 "$output"
assert_contains "$calls" 'home switch'

# A configuration that cannot be applied, or an unreadable check, stops early.
run_install MOCK_CHECK_STATUS=1 -- --yes
assert_status "$status" 1 "$output"
assert_contains "$output" 'cannot be applied yet'
assert_not_contains "$calls" 'home switch'
run_install MOCK_CHECK_RESULT='something new' -- --yes
assert_status "$status" 1 "$output"
assert_contains "$output" "unexpected result from bootstrap/home.sh check: 'something new'"
assert_not_contains "$calls" 'home switch'

# A login shell inside Nix is not accepted as done: warn and plan the OS Zsh.
run_install SHELL="$nix_zsh" -- --yes
assert_status "$status" 0 "$output"
assert_contains "$output" "login shell $nix_zsh is inside Nix"
assert_contains "$calls" "chsh -s $test_dir/os/zsh"

# A failed chsh is reported and does not fail the install.
run_install MOCK_CHSH_STATUS=1 -- --yes
assert_status "$status" 0 "$output"
assert_contains "$output" "chsh failed; run it yourself: chsh -s $test_dir/os/zsh"

# A failed mise trust stops with the resume hint before the login shell.
run_install MOCK_MISE_STATUS=1 -- --yes
assert_status "$status" 1 "$output"
assert_contains "$output" 'could not trust mise.toml'
assert_not_contains "$calls" 'chsh'

# A failed switch stops before trusting tasks and says how to resume.
run_install MOCK_HOME_STATUS=1 -- --yes
assert_status "$status" 1 "$output"
assert_contains "$output" 'activation stopped'
assert_not_contains "$calls" 'mise'
assert_not_contains "$calls" 'chsh'
rm "$mock_bin/nix"

# Fresh host: the guide runs with --yes after the one confirmation, its
# profile script is loaded in the same process, and the switch sees the new
# nix without a new shell.
run_install MOCK_NIX_INSTALL_CREATES=1 -- --yes
assert_status "$status" 0 "$output"
assert_contains "$output" 'Build users: nixbld1 through nixbld32'
assert_contains "$output" '  - Install Nix as in the Nix install plan above'
assert_contains "$calls" 'install-nix --yes --mode multi --first-uid 351 --group-gid 350 --user-count 32'
assert_contains "$calls" "home switch nix=$test_home/.nix-profile/bin/nix cert=from-profile"
assert_contains "$output" 'Installed: nix (mock) 2.35.2'

# A failed Nix install stops before activation.
run_install MOCK_NIX_INSTALL_STATUS=1 -- --yes
assert_status "$status" 1 "$output"
assert_contains "$output" 'Nix installation did not finish'
assert_not_contains "$calls" 'home '

# An install that reports success but leaves no nix says to open a new shell.
run_install -- --yes
assert_status "$status" 1 "$output"
assert_contains "$output" 'open a new terminal'
assert_not_contains "$calls" 'home '

# On a fresh host the Nix account plan comes before the one question, and
# nothing is installed when it is declined.
run_install_tty n --
assert_status "$status" 1 "$output"
[[ "$output" == *'Build users: nixbld1 through nixbld32'*'Proceed? [y/N]'* ]] ||
  { printf 'Nix plan not shown before the question:\n%s\n' "$output" >&2; exit 1; }
[[ "$calls" == 'install-nix --dry-run --yes' ]] || { printf 'declined fresh install called: %s\n' "$calls" >&2; exit 1; }

# A host where Nix cannot be installed stops before the question.
run_install MOCK_NIX_PLAN_STATUS=1 -- --yes
assert_status "$status" 1 "$output"
assert_contains "$output" 'Nix cannot be installed on this host yet'
[[ "$calls" == 'install-nix --dry-run --yes' ]] || { printf 'failed Nix plan called: %s\n' "$calls" >&2; exit 1; }

# Dry run on a fresh host shows the plan only.
run_install -- --dry-run
assert_status "$status" 0 "$output"
[[ "$calls" == 'install-nix --dry-run --yes' ]] || { printf 'fresh dry run called: %s\n' "$calls" >&2; exit 1; }
assert_contains "$output" 'Dry run complete. Nothing was changed.'

# No OS Zsh listed: say how to get one instead of offering a Nix path.
printf '/bin/sh\n%s\n%s\n' "$nix_zsh" "$test_home/.nix-profile/bin/zsh" > "$test_dir/shells"
ln -sf "$test_dir/present-nix" "$mock_bin/nix"
run_install -- --yes
assert_status "$status" 0 "$output"
assert_contains "$output" 'Install zsh with the host package manager'
assert_not_contains "$output" 'your login shell'
assert_not_contains "$calls" 'chsh'

run_install -- --bogus
assert_status "$status" 2 "$output"
assert_contains "$output" 'Usage: ./install.sh'

printf 'Installer tests passed (%s scenarios).\n' "$scenarios"
