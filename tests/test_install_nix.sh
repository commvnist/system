#!/usr/bin/env bash
# Run with: bash tests/test_install_nix.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# Sourcing exposes the preflight and handoff functions without running main.
source "$repo_root/bootstrap/install-nix.sh"
# Keep getenforce tests independent of the host's SELinux state.
selinux_enforce_file=/nonexistent/system-test-selinux-enforce
# Keep ID checks independent of the host's subordinate ranges.
subuid_file=/nonexistent/system-test-subuid
subgid_file=/nonexistent/system-test-subgid
user_prefix=nixbld

assert_status() {
  [[ "$1" == "$2" ]] || { printf 'Expected status %s, got %s\n%s\n' "$2" "$1" "$3" >&2; exit 1; }
}

assert_contains() {
  [[ "$1" == *"$2"* ]] || { printf 'Missing expected text: %s\n%s\n' "$2" "$1" >&2; exit 1; }
}

status=0
output=$(
  (
    platform=Linux first_uid=30001 group_gid=30000 user_count=32
    lookup_account() {
      if [[ "$1:$2" == group:30000 ]]; then
        printf 'othergroup\n'
        return 0
      fi
      if [[ "$1:$2" == passwd:30002 ]]; then
        printf 'otheruser\n'
        return 0
      fi
      return 1
    }
    check_ids
    printf '%s\n' "${conflicts[@]}"
    suggest_ids
    printf 'suggested=%s,%s\n' "$suggested_first_uid" "$suggested_group_gid"
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'GID 30000 belongs to group othergroup'
assert_contains "$output" 'UID 30002 belongs to user otheruser'
assert_contains "$output" 'suggested=30003,30001'

status=0
output=$(
  (
    platform=Linux mode=multi systemd=1 user_prefix=nixbld
    first_uid=30001 group_gid=30000 user_count=32
    lookup_account() { return 1; }
    choose_ids
    print_plan
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'UID range: 30001-30032'
assert_contains "$output" 'Build group: nixbld (GID 30000)'

status=0
output=$(
  (
    platform=Darwin first_uid=351 group_gid=350 user_count=32
    temp_dir=$(mktemp -d)
    trap 'rm -rf "$temp_dir"' EXIT
    dscl() {
      if [[ "$*" == '/Search -list /Users UniqueID' ]]; then
        printf 'existing 351\n'
      elif [[ "$*" == '/Search -list /Groups PrimaryGroupID' ]]; then
        printf 'staff 350\n'
      else
        return 1
      fi
    }
    load_accounts
    check_ids
    printf '%s\n' "${conflicts[@]}"
    suggest_ids
    printf 'suggested=%s,%s\n' "$suggested_first_uid" "$suggested_group_gid"
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'UID 351 belongs to user existing'
assert_contains "$output" 'GID 350 belongs to group staff'
assert_contains "$output" 'suggested=352,351'

# A nixbld group and build users left by an earlier install are reused at
# their IDs, and the IDs they hold do not count as conflicts.
status=0
output=$(
  (
    platform=Linux mode=multi systemd=1 user_prefix=nixbld user_count=32
    first_uid=30001 group_gid=30000 first_uid_option='' group_gid_option=''
    # Each pattern opens with '(': macOS Bash 3.2 cannot parse a case
    # inside $(...) whose patterns end in an unmatched ')'.
    getent() {
      case "$1:$2" in
        (group:nixbld) printf 'nixbld:x:30500:\n' ;;
        (passwd:nixbld1) printf 'nixbld1:x:31001:30500::/var/empty:/sbin/nologin\n' ;;
        (passwd:nixbld2) printf 'nixbld2:x:31002:30500::/var/empty:/sbin/nologin\n' ;;
        (group:30500) printf 'nixbld:x:30500:\n' ;;
        (passwd:31001) printf 'nixbld1:x:31001:30500::/var/empty:/sbin/nologin\n' ;;
        (passwd:31002) printf 'nixbld2:x:31002:30500::/var/empty:/sbin/nologin\n' ;;
        (*) return 2 ;;
      esac
    }
    adopt_existing_accounts
    choose_ids < /dev/null
    print_plan
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'Reusing the existing group nixbld (GID 30500).'
assert_contains "$output" 'Reusing the existing build users from UID 31001'
assert_contains "$output" 'UID range: 31001-31032'
assert_contains "$output" 'Build group: nixbld (GID 30500)'

# The same on macOS, read from dscl.
status=0
output=$(
  (
    platform=Darwin user_prefix=_nixbld user_count=32 first_uid=351 group_gid=350
    first_uid_option='' group_gid_option=''
    temp_dir=$(mktemp -d)
    trap 'rm -rf "$temp_dir"' EXIT
    dscl() {
      if [[ "$*" == '/Search -list /Users UniqueID' ]]; then
        printf '_nixbld3 363\n_other 400\n'
      else
        printf 'nixbld 360\n'
      fi
    }
    load_accounts
    adopt_existing_accounts
    printf 'ids=%s,%s\n' "$first_uid" "$group_gid"
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'ids=361,360'

# Existing build users out of sequence cannot be reused.
status=0
output=$(
  (
    platform=Linux user_prefix=nixbld user_count=32 first_uid_option='' group_gid_option=''
    # '(' before each pattern, for Bash 3.2 as above.
    account_id() {
      case "$1:$2" in
        (passwd:nixbld1) printf '31001\n' ;;
        (passwd:nixbld2) printf '31005\n' ;;
        (*) return 1 ;;
      esac
    }
    adopt_existing_accounts
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'existing build users are not numbered in one sequence: nixbld1 implies first UID 31001, nixbld2 (UID 31005) implies 31004'

# An explicit ID that disagrees with a reused account is refused, never
# silently replaced.
for case in group user; do
  status=0
  output=$(
    (
      platform=Linux user_prefix=nixbld user_count=32 first_uid_option=30001 group_gid_option=30000
      account_id() {
        [[ "$case:$1:$2" == group:group:nixbld ]] && { printf '30500\n'; return 0; }
        [[ "$case:$1:$2" == user:passwd:nixbld1 ]] && { printf '31001\n'; return 0; }
        return 1
      }
      adopt_existing_accounts
    ) 2>&1
  ) || status=$?
  assert_status "$status" 1 "$output"
  if [[ "$case" == group ]]; then
    assert_contains "$output" 'group nixbld already exists with GID 30500, not 30000; use --group-gid 30500'
  else
    assert_contains "$output" 'existing build users start at UID 31001, not 30001; use --first-uid 31001'
  fi
done

# A taken UID range moves while a reused group keeps its GID.
status=0
output=$(
  (
    platform=Linux mode=multi systemd=1 user_prefix=nixbld assume_yes=1 ids_supplied=0
    first_uid=30001 group_gid=30500 user_count=32 reused_group=1
    lookup_account() {
      [[ "$1:$2" == group:30500 ]] && { printf 'nixbld\n'; return 0; }
      [[ "$1:$2" == passwd:30001 ]] && { printf 'someone\n'; return 0; }
      return 1
    }
    choose_ids < /dev/null
    print_plan
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'Using the suggested free IDs: first UID 30002, group GID 30500'

# A reused account's ID that is also taken stops the guide instead of
# looping on a suggestion that cannot move it.
status=0
output=$(
  (
    platform=Linux mode=multi systemd=1 user_prefix=nixbld assume_yes=1 ids_supplied=0
    first_uid=30001 group_gid=30500 user_count=32 reused_group=1
    lookup_account() { [[ "$1:$2" == group:30500 ]] && { printf 'nixbld\n'; return 0; }; return 1; }
    subgid_file=$(mktemp)
    trap 'rm -f "$subgid_file"' EXIT
    printf 'alice:30400:200\n' > "$subgid_file"
    choose_ids < /dev/null
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" "GID 30500 belongs to alice's subordinate GID range 30400-30599"
assert_contains "$output" 'the reused nixbld accounts overlap IDs listed above'

# Subordinate ranges for rootless containers count as taken, and the
# suggestion moves past them.
status=0
output=$(
  (
    platform=Linux first_uid=30001 group_gid=30000 user_count=32
    lookup_account() { return 1; }
    subuid_file=$(mktemp) subgid_file=$(mktemp)
    trap 'rm -f "$subuid_file" "$subgid_file"' EXIT
    printf '# comment\n\nalice:30010:100\n' > "$subuid_file"
    printf 'alice:29000:1001\n' > "$subgid_file"
    check_ids
    printf '%s\n' "${conflicts[@]}"
    suggest_ids
    printf 'suggested=%s,%s\n' "$suggested_first_uid" "$suggested_group_gid"
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" "UID 30010 belongs to alice's subordinate UID range 30010-30109"
assert_contains "$output" "GID 30000 belongs to alice's subordinate GID range 29000-30000"
[[ "$output" != *'UID 30009 '* && "$output" != *'UID 30110 '* ]] ||
  { printf 'range edges misread:\n%s\n' "$output" >&2; exit 1; }
assert_contains "$output" 'suggested=30110,30001'

# A subordinate ID file that cannot be read stops the check.
status=0
output=$(
  (
    platform=Linux first_uid=30001 group_gid=30000 user_count=1
    lookup_account() { return 1; }
    subuid_file=$(mktemp)
    trap 'rm -f "$subuid_file"' EXIT
    printf 'alice:100000\n' > "$subuid_file"
    check_ids
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'expected name:start:count on every line'

# Upstream's NIX_* variables choose the IDs, count as explicit, and an
# option wins over them.
status=0
output=$(
  NIX_FIRST_BUILD_UID=40001 NIX_BUILD_GROUP_ID=40000 NIX_USER_COUNT=8 bash -c '
    source "$1"
    subuid_file=/nonexistent subgid_file=/nonexistent
    detect_platform() { platform=Linux systemd=1 user_prefix=nixbld mode=multi
      [[ -n "$first_uid" ]] || first_uid=30001; [[ -n "$group_gid" ]] || group_gid=30000; }
    check_fresh_host() { :; }
    check_prerequisites() { :; }
    load_accounts() { :; }
    lookup_account() { return 1; }
    account_id() { return 1; }
    main --dry-run --yes --group-gid 40100 < /dev/null
    printf "supplied=%s
" "$ids_supplied"
  ' _ "$repo_root/bootstrap/install-nix.sh" 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'Install options: --mode multi --first-uid 40001 --group-gid 40100 --user-count 8'
assert_contains "$output" 'supplied=1'

status=0
output=$(
  (
    platform=Linux first_uid=30001 group_gid=30000 user_count=32
    lookup_account() { return 2; }
    check_ids
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'could not query GID 30000'

status=0
output=$(
  (
    platform=Linux mode=auto systemd=1
    getenforce() { printf 'Enforcing\n'; }
    select_install_mode
    printf 'mode=%s\n' "$mode"
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'mode=single'
assert_contains "$output" 'Enforcing SELinux detected'

status=0
output=$(
  (
    platform=Linux mode=multi systemd=1
    getenforce() { printf 'Enforcing\n'; }
    select_install_mode
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'rejects enforcing SELinux in multi-user mode'

status=0
output=$(
  (
    platform=Linux mode=auto systemd=1
    getenforce() { printf 'Permissive\n'; }
    select_install_mode
    printf 'mode=%s\n' "$mode"
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'mode=multi'

status=0
output=$(
  (
    platform=Linux mode=auto systemd=1
    getenforce() { return 1; }
    select_install_mode
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'could not determine SELinux state'

status=0
output=$(
  (
    platform=Linux mode=auto systemd=1
    getenforce() { printf 'unknown\n'; }
    select_install_mode
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'unexpected SELinux state'

status=0
output=$(
  (
    platform=Linux mode=auto systemd=0
    getenforce() { return 1; }
    select_install_mode
    printf 'mode=%s\n' "$mode"
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'mode=single'

status=0
output=$(
  (
    temp_dir=$(mktemp -d)
    trap 'rm -rf "$temp_dir"' EXIT
    printf '1\n' > "$temp_dir/enforce"
    selinux_enforce_file=$temp_dir/enforce
    platform=Linux mode=auto systemd=1
    select_install_mode
    printf 'mode=%s\n' "$mode"
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'mode=single'

status=0
output=$(
  (
    check_number 'first UID' 030001 200 60000
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'must not have leading zeroes'

status=0
output=$(
  (
    platform=Linux mode=multi first_uid=31001 group_gid=31000 user_count=16
    sh() { printf 'args=%s,%s ids=%s,%s,%s\n' "$1" "${2:-}" "$NIX_FIRST_BUILD_UID" "$NIX_BUILD_GROUP_ID" "$NIX_USER_COUNT"; }
    run_upstream_installer /tmp/mock-installer
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'args=/tmp/mock-installer,--daemon ids=31001,31000,16'

status=0
output=$(
  (
    platform=Darwin mode=multi first_uid=360 group_gid=355 user_count=16
    sh() { printf 'args=%s,%s ids=%s,%s,%s\n' "$1" "${2:-}" "$NIX_FIRST_BUILD_UID" "$NIX_BUILD_GROUP_ID" "$NIX_USER_COUNT"; }
    run_upstream_installer /tmp/mock-installer
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'args=/tmp/mock-installer, ids=360,355,16'

status=0
output=$(
  (
    platform=Linux mode=single
    sh() { printf 'args=%s,%s\n' "$1" "${2:-}"; }
    run_upstream_installer /tmp/mock-installer
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'args=/tmp/mock-installer,--no-daemon'

status=0
output=$(
  (
    temp_dir=$(mktemp -d)
    trap 'rm -rf "$temp_dir"' EXIT
    printf '#!/bin/sh\nexit 0\n' > "$temp_dir/install"
    if command -v sha256sum >/dev/null 2>&1; then
      INSTALLER_SHA256=$(sha256sum "$temp_dir/install")
    else
      INSTALLER_SHA256=$(shasum -a 256 "$temp_dir/install")
    fi
    INSTALLER_SHA256=${INSTALLER_SHA256%% *}
    verify_installer "$temp_dir/install"
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'Verified installer SHA-256:'

status=0
output=$(
  (
    temp_dir=$(mktemp -d)
    trap 'rm -rf "$temp_dir"' EXIT
    printf '#!/bin/sh\nexit 0\n' > "$temp_dir/install"
    INSTALLER_SHA256=0000000000000000000000000000000000000000000000000000000000000000
    verify_installer "$temp_dir/install"
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'installer SHA-256 mismatch'

# --yes takes the suggested free IDs without a terminal.
status=0
output=$(
  (
    platform=Linux mode=multi systemd=1 user_prefix=nixbld assume_yes=1 ids_supplied=0
    first_uid=30001 group_gid=30000 user_count=32
    lookup_account() { [[ "$1:$2" == group:30000 ]] && { printf 'othergroup\n'; return 0; }; return 1; }
    choose_ids < /dev/null
    print_plan
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'Using the suggested free IDs: first UID 30001, group GID 30001'
assert_contains "$output" 'Build group: nixbld (GID 30001)'

# A dry run with --yes resolves the same IDs and prints the options that
# reproduce the plan.
status=0
output=$(
  (
    platform=Linux mode=multi systemd=1 user_prefix=nixbld assume_yes=1 ids_supplied=0 dry_run=1
    first_uid=30001 group_gid=30000 user_count=32
    lookup_account() { [[ "$1:$2" == group:30000 ]] && { printf 'othergroup\n'; return 0; }; return 1; }
    choose_ids < /dev/null
    print_plan
    print_install_options
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'Install options: --mode multi --first-uid 30001 --group-gid 30001 --user-count 32'
output=$( (mode=single; print_install_options) )
assert_contains "$output" 'Install options: --mode single'

# The guide's own dry run, as ./install.sh calls it, ends with that line.
status=0
output=$(
  (
    detect_platform() { platform=Linux systemd=1 user_prefix=nixbld mode=multi first_uid=30001 group_gid=30000; }
    check_fresh_host() { :; }
    check_prerequisites() { :; }
    lookup_account() { [[ "$1:$2" == group:30000 ]] && { printf 'othergroup\n'; return 0; }; return 1; }
    account_id() { return 1; }
    load_accounts() { :; }
    main --dry-run --yes < /dev/null
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
[[ "$output" == *$'\nInstall options: --mode multi --first-uid 30001 --group-gid 30001 --user-count 32' ]] ||
  { printf 'dry run did not end with its options:\n%s\n' "$output" >&2; exit 1; }

# --yes never replaces IDs the user chose explicitly.
status=0
output=$(
  (
    platform=Linux mode=multi systemd=1 user_prefix=nixbld assume_yes=1 ids_supplied=1
    first_uid=30001 group_gid=30000 user_count=32
    lookup_account() { [[ "$1:$2" == group:30000 ]] && { printf 'othergroup\n'; return 0; }; return 1; }
    choose_ids < /dev/null
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'the IDs given on the command line or in NIX_* variables are taken'

# --yes runs the verified installer without the typed confirmation; without
# it, no terminal means no install.
for yes in 1 0; do
  status=0
  output=$(
    (
      platform=Linux mode=single assume_yes=$yes temp_dir=$(mktemp -d)
      trap 'rm -rf "$temp_dir"' EXIT
      id() { printf '1000\n'; }
      curl() { printf '#!/bin/sh\n' > "${@: -1}"; }
      verify_installer() { :; }
      check_fresh_host() { :; }
      run_upstream_installer() { printf 'upstream installer ran\n'; }
      install_nix < /dev/null
    ) 2>&1
  ) || status=$?
  if [[ "$yes" == 1 ]]; then
    assert_status "$status" 0 "$output"
    assert_contains "$output" 'upstream installer ran'
  else
    assert_status "$status" 1 "$output"
    assert_contains "$output" 'requires an interactive terminal or --yes'
  fi
done

# IDs from NIX_* variables alone are explicit too: --yes stops when they are
# taken instead of replacing them.
status=0
output=$(
  NIX_FIRST_BUILD_UID=40001 bash -c '
    source "$1"
    subuid_file=/nonexistent subgid_file=/nonexistent
    detect_platform() { platform=Linux systemd=1 user_prefix=nixbld mode=multi
      [[ -n "$first_uid" ]] || first_uid=30001; [[ -n "$group_gid" ]] || group_gid=30000; }
    check_fresh_host() { :; }
    check_prerequisites() { :; }
    load_accounts() { :; }
    lookup_account() { [[ "$1:$2" == passwd:40001 ]] && { printf "someone\n"; return 0; }; return 1; }
    account_id() { return 1; }
    main --dry-run --yes < /dev/null
  ' _ "$repo_root/bootstrap/install-nix.sh" 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'the IDs given on the command line or in NIX_* variables are taken'

# Through the whole dry run, a leftover nixbld group is reused at its GID
# even though the platform default differs: defaults are not explicit IDs.
status=0
# main calls the lookup_account stub through id_owner.
# shellcheck disable=SC2329
output=$(
  (
    # No ID was chosen, so the real detect_platform fills in both defaults.
    detect_platform() { platform=Linux systemd=1 user_prefix=nixbld mode=multi first_uid=30001 group_gid=30000; }
    check_fresh_host() { :; }
    check_prerequisites() { :; }
    load_accounts() { :; }
    lookup_account() { [[ "$1:$2" == group:30500 ]] && { printf 'nixbld\n'; return 0; }; return 1; }
    account_id() { [[ "$1:$2" == group:nixbld ]] && { printf '30500\n'; return 0; }; return 1; }
    main --dry-run --yes < /dev/null
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'Install options: --mode multi --first-uid 30001 --group-gid 30500 --user-count 32'

# A malformed NIX_USER_COUNT is refused by name before any lookup uses it.
for count in abc 08 '1+1'; do
  status=0
  output=$(
    NIX_USER_COUNT=$count bash -c '
      source "$1"
      detect_platform() { platform=Linux systemd=1 user_prefix=nixbld mode=multi first_uid=30001 group_gid=30000; }
      check_fresh_host() { :; }
      check_prerequisites() { :; }
      load_accounts() { printf "accounts looked up\n"; }
      account_id() { printf "accounts looked up\n" >&2; return 1; }
      main --dry-run --yes < /dev/null
    ' _ "$repo_root/bootstrap/install-nix.sh" 2>&1
  ) || status=$?
  assert_status "$status" 1 "$output"
  assert_contains "$output" 'Error: user count must'
  [[ "$output" != *'accounts looked up'* ]] ||
    { printf 'accounts were looked up before the count was checked:\n%s\n' "$output" >&2; exit 1; }
done

# A taken GID moves while reused build users keep their UIDs.
status=0
output=$(
  (
    platform=Linux mode=multi systemd=1 user_prefix=nixbld assume_yes=1 ids_supplied=0
    first_uid=31001 group_gid=30000 user_count=32 reused_users=1
    lookup_account() {
      [[ "$1:$2" == group:30000 ]] && { printf 'other\n'; return 0; }
      [[ "$1:$2" == passwd:31001 ]] && { printf 'nixbld1\n'; return 0; }
      return 1
    }
    choose_ids < /dev/null
  ) 2>&1
) || status=$?
assert_status "$status" 0 "$output"
assert_contains "$output" 'Using the suggested free IDs: first UID 31001, group GID 30001'

# A reused build user's UID that is also taken stops the guide.
status=0
output=$(
  (
    platform=Linux mode=multi systemd=1 user_prefix=nixbld assume_yes=1 ids_supplied=0
    first_uid=31001 group_gid=30000 user_count=32 reused_users=1
    lookup_account() { [[ "$1:$2" == passwd:31001 ]] && { printf 'nixbld1\n'; return 0; }; return 1; }
    subuid_file=$(mktemp)
    trap 'rm -f "$subuid_file"' EXIT
    printf 'alice:31010:5\n' > "$subuid_file"
    choose_ids < /dev/null
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" "UID 31010 belongs to alice's subordinate UID range 31010-31014"
assert_contains "$output" 'the reused nixbld accounts overlap IDs listed above'

# A failing account service is an error, never "no leftover accounts".
status=0
output=$(
  (
    platform=Linux user_prefix=nixbld user_count=32 first_uid_option='' group_gid_option=''
    getent() { return 3; }
    adopt_existing_accounts
  ) 2>&1
) || status=$?
assert_status "$status" 1 "$output"
assert_contains "$output" 'could not query the nixbld group'

# An unreadable subordinate ID file stops the check. Root can read any file,
# so this case runs only as another user (as on CI).
if [[ "$(id -u)" != 0 ]]; then
  status=0
  output=$(
    (
      platform=Linux first_uid=30001 group_gid=30000 user_count=1
      lookup_account() { return 1; }
      subuid_file=$(mktemp)
      trap 'rm -f "$subuid_file"' EXIT
      chmod 000 "$subuid_file"
      check_ids
    ) 2>&1
  ) || status=$?
  assert_status "$status" 1 "$output"
  assert_contains "$output" 'to check subordinate UIDs'
fi

# IDs taken from leftover accounts are range-checked like given ones, and
# the error names the account.
for leftover in user group; do
  status=0
  output=$(
    (
      detect_platform() { platform=Linux systemd=1 user_prefix=nixbld mode=multi first_uid=30001 group_gid=30000; }
      check_fresh_host() { :; }
      check_prerequisites() { :; }
      load_accounts() { :; }
      lookup_account() { return 1; }
      account_id() {
        [[ "$leftover:$1:$2" == user:passwd:nixbld5 ]] && { printf '3\n'; return 0; }
        [[ "$leftover:$1:$2" == group:group:nixbld ]] && { printf '100\n'; return 0; }
        return 1
      }
      main --dry-run --yes < /dev/null
    ) 2>&1
  ) || status=$?
  assert_status "$status" 1 "$output"
  if [[ "$leftover" == user ]]; then
    assert_contains "$output" 'existing build user nixbld5 implies UIDs -1-30, outside 200-60000'
  else
    assert_contains "$output" 'group nixbld already exists with GID 100, outside 200-60000'
  fi
done

printf 'Guided Nix installer tests passed (45 scenarios).\n'
