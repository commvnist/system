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

# Nix already present: no install, switch, trust, and a login-shell hint that
# names the OS Zsh rather than the Nix one listed before it.
ln -sf "$test_dir/present-nix" "$mock_bin/nix"
run_install --
assert_status "$status" 0 "$output"
assert_not_contains "$calls" 'install-nix'
assert_contains "$calls" "home switch nix=$mock_bin/nix"
assert_contains "$calls" "mise trust $checkout/mise.toml"
assert_contains "$output" "run: chsh -s $test_dir/os/zsh"
assert_not_contains "$output" "$nix_zsh"
assert_not_contains "$output" "chsh -s $test_home/.nix-profile"

# At a terminal, "y" runs chsh with the OS Zsh; anything else leaves it.
run_install_tty y --
assert_status "$status" 0 "$output"
assert_contains "$calls" "chsh -s $test_dir/os/zsh"
run_install_tty '' --
assert_status "$status" 0 "$output"
assert_not_contains "$calls" 'chsh'
assert_contains "$output" "Left unchanged. Later: chsh -s $test_dir/os/zsh"
# A failed chsh is reported and does not fail the install.
run_install_tty y MOCK_CHSH_STATUS=1 --
assert_status "$status" 0 "$output"
assert_contains "$output" "chsh failed; run it yourself: chsh -s $test_dir/os/zsh"

# A login shell that is already Zsh is left alone.
run_install SHELL=/usr/bin/zsh --
assert_status "$status" 0 "$output"
assert_contains "$output" 'Already Zsh: /usr/bin/zsh'

# A login shell inside Nix is not accepted as done: warn and offer the OS Zsh.
run_install SHELL="$nix_zsh" --
assert_status "$status" 0 "$output"
assert_contains "$output" "login shell $nix_zsh is inside Nix"
assert_contains "$output" "run: chsh -s $test_dir/os/zsh"

# A failed mise trust stops with the resume hint before the login shell step.
run_install MOCK_MISE_STATUS=1 --
assert_status "$status" 1 "$output"
assert_contains "$output" 'could not trust mise.toml'
assert_not_contains "$output" 'Login shell'

# A failed switch stops before trusting tasks and says how to resume.
run_install MOCK_HOME_STATUS=1 --
assert_status "$status" 1 "$output"
assert_contains "$output" 'activation stopped'
assert_not_contains "$calls" 'mise'

# Dry run with Nix present previews instead of switching.
run_install -- --dry-run
assert_status "$status" 0 "$output"
assert_contains "$calls" 'home check'
assert_not_contains "$calls" 'home switch'
assert_contains "$output" 'Nothing was changed'
rm "$mock_bin/nix"

# Fresh host: the installer runs, its profile script is loaded in the same
# process, and the switch sees the new nix without a new shell.
run_install MOCK_NIX_INSTALL_CREATES=1 --
assert_status "$status" 0 "$output"
assert_contains "$calls" 'install-nix '
assert_contains "$calls" "home switch nix=$test_home/.nix-profile/bin/nix cert=from-profile"
assert_contains "$output" 'Installed: nix (mock) 2.35.2'

# A failed Nix install stops before activation.
run_install MOCK_NIX_INSTALL_STATUS=1 --
assert_status "$status" 1 "$output"
assert_contains "$output" 'Nix installation did not finish'
assert_not_contains "$calls" 'home '

# An install that reports success but leaves no nix says to open a new shell.
run_install --
assert_status "$status" 1 "$output"
assert_contains "$output" 'open a new terminal'
assert_not_contains "$calls" 'home '

# Dry run on a fresh host shows the install plan only.
run_install -- --dry-run
assert_status "$status" 0 "$output"
assert_contains "$calls" 'install-nix --dry-run'
assert_not_contains "$calls" 'home '

# No OS Zsh listed: say how to get one instead of offering a Nix path.
printf '/bin/sh\n%s\n%s\n' "$nix_zsh" "$test_home/.nix-profile/bin/zsh" > "$test_dir/shells"
ln -sf "$test_dir/present-nix" "$mock_bin/nix"
run_install --
assert_status "$status" 0 "$output"
assert_contains "$output" 'Install zsh with the host package manager'
assert_not_contains "$output" 'chsh -s'

run_install -- --bogus
assert_status "$status" 2 "$output"
assert_contains "$output" 'Usage: ./install.sh'

printf 'Installer tests passed (%s scenarios).\n' "$scenarios"
