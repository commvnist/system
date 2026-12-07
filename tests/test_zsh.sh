#!/usr/bin/env bash
# Run with: bash tests/test_zsh.sh. Starts the repository's Zsh startup files in
# a temporary home whose fake Nix profile holds session variables and a
# completion, so the result does not depend on the runner's own profile.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
zsh_bin=$(command -v zsh) || { printf 'zsh is required for this test\n' >&2; exit 1; }
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
test_home=$test_dir/home
profile=$test_home/.nix-profile
mkdir -p "$profile/bin" "$profile/etc/profile.d" "$profile/share/zsh/site-functions"
ln -s "$repo_root/zsh/.zshenv" "$test_home/.zshenv"
ln -s "$repo_root/zsh/.zshrc" "$test_home/.zshrc"

# Same shape as Home Manager's generated script: a guard, then exports.
cat > "$profile/etc/profile.d/hm-session-vars.sh" <<'EOF'
if [ -n "${__HM_SESS_VARS_SOURCED-}" ]; then return; fi
export __HM_SESS_VARS_SOURCED=1
export EDITOR="session-editor"
export VISUAL="session-visual"
export SYSTEM_TEST_SESSION_VAR="loaded"
EOF
cat > "$profile/share/zsh/site-functions/_system-test-tool" <<'EOF'
#compdef system-test-tool
_arguments '--flag[test flag]'
EOF

assert_equal() {
  [[ "$1" == "$2" ]] || { printf '%s: expected %q, got %q\n' "$3" "$2" "$1" >&2; exit 1; }
}

run_zsh() {
  env -i HOME="$test_home" PATH=/usr/bin:/bin TERM=dumb \
    XDG_CACHE_HOME="$test_dir/cache" "$zsh_bin" "$@"
}

# Noninteractive shells (editors, scripts) read only .zshenv. The quoted
# expressions expand inside Zsh, not here.
# shellcheck disable=SC2016
output=$(run_zsh -c 'print -r -- "$SYSTEM_TEST_SESSION_VAR|$EDITOR"')
assert_equal "$output" 'loaded|session-editor' 'noninteractive session variables'

# Interactive shells keep the session values and complete profile commands.
# shellcheck disable=SC2016
output=$(run_zsh -ic 'print -r -- "$SYSTEM_TEST_SESSION_VAR|$EDITOR|$VISUAL|${_comps[system-test-tool]:-missing}"')
assert_equal "$output" 'loaded|session-editor|session-visual|_system-test-tool' 'interactive session variables and completion'

printf 'Zsh startup tests passed (2 scenarios).\n'
