#!/usr/bin/env bash
# Guide a fresh upstream Nix install without taking over existing accounts.
# Bash 3.2 compatible for the Bash shipped with macOS.
set -euo pipefail

# Pin the official release script. Update both values from releases.nixos.org.
NIX_VERSION=2.35.2
INSTALLER_URL="https://releases.nixos.org/nix/nix-${NIX_VERSION}/install"
INSTALLER_SHA256=9adda97297d9e8ab360df95c729eabff4f4f93d6db091953c3a68f29e3fb130c
mode=auto
dry_run=0
assume_yes=0
# Upstream's own variables choose the IDs too, so ./install.sh users can set
# them; a command-line option wins over the variable.
first_uid=${NIX_FIRST_BUILD_UID:-}
group_gid=${NIX_BUILD_GROUP_ID:-}
user_count=${NIX_USER_COUNT:-32}
first_uid_option=
group_gid_option=
ids_supplied=0
[[ -z "${NIX_FIRST_BUILD_UID:-}${NIX_BUILD_GROUP_ID:-}${NIX_USER_COUNT:-}" ]] || ids_supplied=1
# Build accounts left by an earlier install that this plan keeps; their IDs
# are fixed, so they are never replaced by suggested ones.
reused_group=0
reused_users=0
selinux_enforce_file=/sys/fs/selinux/enforce
# Ranges handed to users for rootless containers; an ID inside one is taken
# even though no account owns it.
subuid_file=/etc/subuid
subgid_file=/etc/subgid
temp_dir=
users_file=
groups_file=
conflicts=()

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: bootstrap/install-nix.sh [options]

Options:
  --mode auto|multi|single   Default: multi on macOS or Linux with systemd;
                             single on Linux without systemd or with enforcing SELinux.
  --first-uid NUMBER         First Nix build user UID (multi-user only).
  --group-gid NUMBER         nixbld group GID (multi-user only).
  --user-count NUMBER        Build users, 1-64 (default: 32).
                             These three can also be set with upstream's
                             NIX_FIRST_BUILD_UID, NIX_BUILD_GROUP_ID and
                             NIX_USER_COUNT; options win over variables.
  --dry-run                  Check the host and print the plan; install nothing.
  --yes                      Do not ask: accept suggested free IDs and run the
                             installer. With --dry-run, resolve those IDs and
                             print the plan and its options line, which
                             ./install.sh shows before its one confirmation
                             and then passes back with --yes.
  -h, --help                 Show this help.

Run as your normal user. The wrapper inspects accounts and subordinate ID
ranges (/etc/subuid, /etc/subgid), offers replacement IDs when defaults
collide, and asks for confirmation before downloading and running the upstream
Nix installer. A nixbld group or build users left by an earlier install are
reused at their IDs. It never deletes or renumbers existing accounts. IDs your
organisation reserves but has not assigned yet cannot be seen: pass free ones
explicitly.
EOF
}

parse_args() {
  while (($#)); do
    case "$1" in
      --mode|--first-uid|--group-gid|--user-count)
        (($# >= 2)) || fail "$1 needs a value"
        [[ -n "$2" ]] || fail "$1 needs a value"
        case "$1" in
          --mode) mode=$2 ;;
          --first-uid) first_uid=$2; ids_supplied=1 ;;
          --group-gid) group_gid=$2; ids_supplied=1 ;;
          --user-count) user_count=$2; ids_supplied=1 ;;
        esac
        shift 2
        ;;
      --dry-run) dry_run=1; shift ;;
      --yes) assume_yes=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) fail "unknown option: $1" ;;
    esac
  done
  case "$mode" in auto|multi|single) ;; *) fail "invalid mode: $mode" ;; esac
  # The IDs chosen explicitly, before defaults fill the rest in.
  first_uid_option=$first_uid
  group_gid_option=$group_gid
}

check_number() {
  local label=$1 value=$2 minimum=$3 maximum=$4
  case "$value" in
    ''|*[!0-9]*) fail "$label must be a decimal integer from $minimum to $maximum" ;;
  esac
  # Reject leading zeroes to avoid octal arithmetic and ambiguous plans.
  case "$value" in 0|[1-9]|[1-9][0-9]*) ;; *) fail "$label must not have leading zeroes" ;; esac
  ((${#value} <= ${#maximum})) || fail "$label must be at most $maximum"
  ((value >= minimum && value <= maximum)) || fail "$label must be from $minimum to $maximum"
}

cleanup() {
  if [[ -n "$temp_dir" ]]; then
    rm -rf "$temp_dir"
  fi
}

detect_platform() {
  platform=$(uname -s)
  case "$platform" in
    Darwin)
      default_first_uid=351
      default_group_gid=350
      user_prefix=_nixbld
      systemd=0
      ;;
    Linux)
      default_first_uid=30001
      default_group_gid=30000
      user_prefix=nixbld
      systemd=0
      [[ -d /run/systemd/system ]] && systemd=1
      ;;
    *) fail "unsupported platform: $platform (expected macOS or Linux)" ;;
  esac

  select_install_mode

  [[ "$mode" != single || "$ids_supplied" == 0 ]] ||
    fail 'UID/GID options and NIX_FIRST_BUILD_UID, NIX_BUILD_GROUP_ID or NIX_USER_COUNT apply only to --mode multi'

  [[ -n "$first_uid" ]] || first_uid=$default_first_uid
  [[ -n "$group_gid" ]] || group_gid=$default_group_gid
}

select_install_mode() {
  local selinux_state=Disabled enforce_flag
  if [[ "$platform" == Linux && "$systemd" == 1 && "$mode" != single ]]; then
    if [[ -r "$selinux_enforce_file" ]]; then
      enforce_flag=$(cat "$selinux_enforce_file") || fail 'could not read SELinux enforcement state'
      case "$enforce_flag" in
        1) selinux_state=Enforcing ;;
        0) selinux_state=Permissive ;;
        *) fail "unexpected SELinux enforcement value: $enforce_flag" ;;
      esac
    elif [[ -e "$selinux_enforce_file" ]]; then
      fail 'could not read SELinux enforcement state'
    elif command -v getenforce >/dev/null 2>&1; then
      selinux_state=$(getenforce) || fail 'could not determine SELinux state with getenforce'
      case "$selinux_state" in
        Enforcing|Permissive|Disabled) ;;
        *) fail "unexpected SELinux state from getenforce: $selinux_state" ;;
      esac
    fi
  fi

  if [[ "$mode" == auto ]]; then
    if [[ "$platform" == Darwin ]]; then
      mode=multi
    elif [[ "$systemd" == 1 && "$selinux_state" != Enforcing ]]; then
      mode=multi
    else
      mode=single
      if [[ "$selinux_state" == Enforcing ]]; then
        printf 'Enforcing SELinux detected; selecting single-user Nix.\n'
      fi
    fi
  fi
  [[ "$mode" != multi || "$platform" != Linux || "$systemd" == 1 ]] ||
    fail 'multi-user Nix on Linux needs running systemd. Enable systemd in WSL2, restart the distro, or use --mode single.'
  [[ "$mode" != multi || "$platform" != Linux || "$selinux_state" != Enforcing ]] ||
    fail 'the upstream shell installer rejects enforcing SELinux in multi-user mode. Use --mode single or the NixOS community nix-installer.'
  [[ "$mode" != single || "$platform" != Darwin ]] ||
    fail 'the upstream macOS installer supports multi-user installation only'
}

check_fresh_host() {
  if [[ -e /nix || -L /nix || -e /etc/nix || -L /etc/nix ]] || command -v nix >/dev/null 2>&1; then
    fail 'Nix files or a Nix command already exist. Inspect the current/partial installation and use its repair or uninstall instructions before a fresh install; this guide will not overwrite it.'
  fi
}

check_prerequisites() {
  command -v curl >/dev/null 2>&1 || fail 'curl is required to download Nix'
  command -v sudo >/dev/null 2>&1 || fail 'sudo is required for the fresh Nix installation'
  command -v tar >/dev/null 2>&1 || fail 'tar is required to unpack Nix'
  if [[ "$platform" == Linux ]]; then
    command -v xz >/dev/null 2>&1 || fail 'xz is required to unpack Nix on Linux (install xz or xz-utils)'
  fi
  if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    fail 'sha256sum or shasum is required to verify the installer'
  fi
}

load_accounts() {
  if [[ "$platform" == Linux ]]; then
    command -v getent >/dev/null 2>&1 || fail 'getent is needed to check Linux accounts'
  else
    command -v dscl >/dev/null 2>&1 || fail 'dscl is needed to check macOS accounts'
    users_file=$temp_dir/users
    groups_file=$temp_dir/groups
    dscl /Search -list /Users UniqueID > "$users_file" || fail 'could not list macOS users with dscl /Search'
    dscl /Search -list /Groups PrimaryGroupID > "$groups_file" || fail 'could not list macOS groups with dscl /Search'
  fi
}

# Each lookup prints the owner and returns 0 when occupied, 1 when free, 2 on
# account-service failure. Linux uses keyed NSS lookups so non-enumerable LDAP
# accounts still block conflicting IDs.
lookup_account() {
  local kind=$1 key=$2 entry status owner file
  if [[ "$platform" == Linux ]]; then
    if entry=$(getent "$kind" "$key"); then
      [[ -n "$entry" ]] || return 2
      printf '%s\n' "${entry%%:*}"
      return 0
    else
      status=$?
      [[ "$status" == 2 ]] && return 1
      return 2
    fi
  fi

  if [[ "$kind" == passwd ]]; then file=$users_file; else file=$groups_file; fi
  if [[ "$key" == *[!0-9]* ]]; then
    owner=$(awk -v key="$key" '$1 == key { print $1; exit }' "$file") || return 2
  else
    owner=$(awk -v key="$key" '$NF == key { print $1; exit }' "$file") || return 2
  fi
  [[ -n "$owner" ]] || return 1
  printf '%s\n' "$owner"
}

# Print the numeric ID of a named account: returns 0 when it exists, 1 when
# it does not, 2 on account-service failure.
account_id() {
  local kind=$1 name=$2 entry status file id
  if [[ "$platform" == Linux ]]; then
    if entry=$(getent "$kind" "$name"); then
      id=$(printf '%s\n' "$entry" | cut -d: -f3)
    else
      status=$?
      [[ "$status" == 2 ]] && return 1
      return 2
    fi
  else
    if [[ "$kind" == passwd ]]; then file=$users_file; else file=$groups_file; fi
    id=$(awk -v key="$name" '$1 == key { print $NF; exit }' "$file") || return 2
    [[ -n "$id" ]] || return 1
  fi
  case "$id" in ''|*[!0-9]*) return 2 ;; esac
  printf '%s\n' "$id"
}

# Print who holds a subordinate range containing an ID (Linux only): returns
# 0 when one does, 1 when none does or there is no such file, and 2 (with the
# reason on stderr) for a file or line it cannot read, since guessing could
# hand out an ID already in use. Callers run it in $(...), where fail would
# only end the subshell, so the caller stops on status 2.
subordinate_owner() {
  local kind=$1 id=$2 file label status owner
  [[ "$platform" == Linux ]] || return 1
  if [[ "$kind" == passwd ]]; then file=$subuid_file label=UID; else file=$subgid_file label=GID; fi
  [[ -e "$file" ]] || return 1
  [[ -r "$file" ]] || { printf 'Error: could not read %s to check subordinate %ss\n' "$file" "$label" >&2; return 2; }
  owner=$(awk -F: -v id="$id" -v label="$label" -v file="$file" '
    /^[[:space:]]*(#|$)/ { next }
    NF != 3 || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ { bad = NR; exit }
    id + 0 >= $2 + 0 && id + 0 < $2 + $3 {
      printf "%s'"'"'s subordinate %s range %d-%d (%s)\n", $1, label, $2, $2 + $3 - 1, file
      found = 1
      exit
    }
    END { if (bad) exit 3; if (!found) exit 1 }
  ' "$file") && { printf '%s\n' "$owner"; return 0; }
  status=$?
  [[ "$status" == 1 ]] && return 1
  printf 'Error: could not read %s: expected name:start:count on every line\n' "$file" >&2
  return 2
}

# Describe what holds an ID: an account, or a subordinate range. Returns 0
# when taken, 1 when free, 2 on account-service failure. An ID held by the
# build account this plan reuses for it counts as free.
id_owner() {
  local kind=$1 id=$2 expected=$3 owner status
  if owner=$(lookup_account "$kind" "$id"); then
    [[ -n "$expected" && "$owner" == "$expected" ]] ||
      { if [[ "$kind" == passwd ]]; then printf 'user %s\n' "$owner"; else printf 'group %s\n' "$owner"; fi; return 0; }
  else
    status=$?
    [[ "$status" == 1 ]] || return 2
  fi
  subordinate_owner "$kind" "$id"
}

# Reuse the nixbld group and build users an earlier install left behind, as
# upstream does: the group at its GID, the users at the UIDs they already
# have, which must follow one another from nixbld1. Missing users are created
# by upstream in the same sequence. IDs chosen explicitly must agree.
adopt_existing_accounts() {
  local id status i start found_start='' found_user=''
  if id=$(account_id group nixbld); then
    if [[ -n "$group_gid_option" && "$group_gid_option" != "$id" ]]; then
      fail "group nixbld already exists with GID $id, not $group_gid_option; use --group-gid $id or leave it out"
    fi
    ((id >= 200 && id <= 60000)) ||
      fail "group nixbld already exists with GID $id, outside 200-60000; fix or remove it first"
    group_gid=$id
    reused_group=1
    printf 'Reusing the existing group nixbld (GID %s).\n' "$id"
  else
    status=$?
    [[ "$status" == 1 ]] || fail 'could not query the nixbld group'
  fi
  for ((i=1; i<=user_count; i++)); do
    if id=$(account_id passwd "${user_prefix}${i}"); then
      start=$((id - i + 1))
      if [[ -z "$found_start" ]]; then
        found_start=$start found_user=${user_prefix}${i}
      elif [[ "$start" != "$found_start" ]]; then
        fail "existing build users are not numbered in one sequence: $found_user implies first UID $found_start, ${user_prefix}${i} (UID $id) implies $start; fix or remove them first"
      fi
    else
      status=$?
      [[ "$status" == 1 ]] || fail "could not query user ${user_prefix}${i}"
    fi
  done
  [[ -n "$found_start" ]] || return 0
  ((found_start >= 200 && found_start + user_count - 1 <= 60000)) ||
    fail "existing build user $found_user implies UIDs $found_start-$((found_start + user_count - 1)), outside 200-60000; fix or remove it first"
  if [[ -n "$first_uid_option" && "$first_uid_option" != "$found_start" ]]; then
    fail "existing build users start at UID $found_start, not $first_uid_option; use --first-uid $found_start or leave it out"
  fi
  first_uid=$found_start
  reused_users=1
  printf 'Reusing the existing build users from UID %s; upstream gives them its build-user settings.\n' "$found_start"
}

check_ids() {
  local uid owner status i
  conflicts=()
  gid_taken=0
  uid_taken=0
  if owner=$(id_owner group "$group_gid" nixbld); then
    conflicts+=("GID $group_gid belongs to $owner")
    gid_taken=1
  else
    status=$?
    [[ "$status" == 1 ]] || fail "could not query GID $group_gid"
  fi
  for ((i=0; i<user_count; i++)); do
    uid=$((first_uid + i))
    if owner=$(id_owner passwd "$uid" "${user_prefix}$((i + 1))"); then
      conflicts+=("UID $uid belongs to $owner")
      uid_taken=1
    else
      status=$?
      [[ "$status" == 1 ]] || fail "could not query UID $uid"
    fi
  done
}

suggest_ids() {
  local candidate i owner status free limit search_limit
  suggested_first_uid=
  suggested_group_gid=
  if [[ "$platform" == Darwin ]]; then limit=399; else limit=60000; fi
  search_limit=$((first_uid + 1024))
  ((search_limit < limit)) && limit=$search_limit

  candidate=$first_uid
  while ((candidate + user_count - 1 <= limit)); do
    free=1
    for ((i=0; i<user_count; i++)); do
      if owner=$(id_owner passwd "$((candidate+i))" ''); then
        free=0
        candidate=$((candidate + i + 1))
        break
      else
        status=$?
        [[ "$status" == 1 ]] || fail "could not query UID $((candidate+i))"
      fi
    done
    if [[ "$free" == 1 ]]; then
      suggested_first_uid=$candidate
      break
    fi
  done

  if [[ "$platform" == Darwin ]]; then
    limit=399
  else
    limit=$((group_gid + 1024))
    ((limit > 60000)) && limit=60000
  fi
  for ((candidate=group_gid; candidate<=limit; candidate++)); do
    if owner=$(id_owner group "$candidate" ''); then
      continue
    else
      status=$?
      [[ "$status" == 1 ]] || fail "could not query GID $candidate"
      suggested_group_gid=$candidate
      break
    fi
  done
  # Reused accounts keep their IDs; only the other part may move.
  ((reused_users)) && suggested_first_uid=$first_uid
  ((reused_group)) && suggested_group_gid=$group_gid
  return 0
}

# Check the IDs as given (options, NIX_* variables or defaults) before any
# lookup uses them: bash evaluates arithmetic operands as expressions, so an
# unchecked value could fail obscurely or run text as code.
check_id_inputs() {
  check_number 'first UID' "$first_uid" 200 60000
  check_number 'group GID' "$group_gid" 200 60000
  check_number 'user count' "$user_count" 1 64
}

choose_ids() {
  local line response
  while :; do
    ((first_uid + user_count - 1 <= 60000)) || fail 'the final build UID must be at most 60000'
    check_ids
    if ((${#conflicts[@]} == 0)); then
      if [[ "$platform" == Darwin ]] &&
        ((first_uid < 351 || first_uid + user_count - 1 > 399 || group_gid > 399)); then
        printf 'Caution: upstream Nix targets macOS role-user IDs around 200-399; review this custom range.\n' >&2
      fi
      return 0
    fi
    printf 'Account conflicts for this plan:\n' >&2
    for line in "${conflicts[@]}"; do printf '  - %s\n' "$line" >&2; done
    if ((reused_group && gid_taken)) || ((reused_users && uid_taken)); then
      fail 'the reused nixbld accounts overlap IDs listed above; resolve that by hand, then run the guide again'
    fi
    suggest_ids
    if [[ "$assume_yes" == 1 ]]; then
      if [[ "$ids_supplied" == 1 ]]; then
        fail 'the IDs given on the command line or in NIX_* variables are taken; choose free ones (see the conflicts above)'
      fi
      if [[ -z "$suggested_first_uid" || -z "$suggested_group_gid" ]]; then
        fail 'no free IDs found in the search range; choose IDs manually with CLI options or reduce --user-count'
      fi
      printf 'Using the suggested free IDs: first UID %s, group GID %s\n' "$suggested_first_uid" "$suggested_group_gid"
      first_uid=$suggested_first_uid
      group_gid=$suggested_group_gid
      continue
    fi
    if [[ "$dry_run" == 1 ]]; then
      if [[ -n "$suggested_first_uid" && -n "$suggested_group_gid" ]]; then
        printf 'Try --first-uid %s --group-gid %s (then run --dry-run again).\n' \
          "$suggested_first_uid" "$suggested_group_gid" >&2
      else
        printf 'No free IDs found in the search range; choose IDs manually or reduce --user-count.\n' >&2
      fi
      exit 2
    fi
    if [[ -z "$suggested_first_uid" || -z "$suggested_group_gid" ]]; then
      fail 'no free IDs found in the search range; choose IDs manually with CLI options or reduce --user-count'
    fi
    [[ -t 0 ]] || fail 'conflicts require an interactive terminal or explicit free IDs'
    printf 'Suggested first UID: %s; suggested group GID: %s\n' "$suggested_first_uid" "$suggested_group_gid"
    if ((reused_users)); then
      first_uid=$suggested_first_uid
    else
      read -r -p "First build UID [$suggested_first_uid]: " response || fail 'input ended'
      first_uid=${response:-$suggested_first_uid}
    fi
    if ((reused_group)); then
      group_gid=$suggested_group_gid
    else
      read -r -p "Build group GID [$suggested_group_gid]: " response || fail 'input ended'
      group_gid=${response:-$suggested_group_gid}
    fi
    check_number 'first UID' "$first_uid" 200 60000
    check_number 'group GID' "$group_gid" 200 60000
  done
}

print_plan() {
  printf 'Platform: %s\nMode: %s-user\n' "$platform" "$mode"
  if [[ "$platform" == Linux && "$systemd" == 0 ]]; then
    printf 'No running systemd detected. Enable it before choosing multi-user mode.\n'
  fi
  if [[ "$mode" == multi ]]; then
    printf 'Build users: %s1 through %s%s\n' "$user_prefix" "$user_prefix" "$user_count"
    printf 'UID range: %s-%s\nBuild group: nixbld (GID %s)\n' \
      "$first_uid" "$((first_uid + user_count - 1))" "$group_gid"
  else
    printf 'No nixbld users or group will be created.\n'
  fi
  printf 'Nix version: %s\nInstaller: %s\nSHA-256: %s\n' \
    "$NIX_VERSION" "$INSTALLER_URL" "$INSTALLER_SHA256"
  printf 'The upstream installer will request administrator access and change system files.\n'
}

# The options that reproduce this plan exactly. ./install.sh reads this line
# from a dry run and passes it back, so the install matches what was shown.
print_install_options() {
  if [[ "$mode" == multi ]]; then
    printf 'Install options: --mode multi --first-uid %s --group-gid %s --user-count %s\n' \
      "$first_uid" "$group_gid" "$user_count"
  else
    printf 'Install options: --mode single\n'
  fi
}

verify_installer() {
  local installer=$1 checksum
  [[ -s "$installer" ]] || fail 'downloaded installer was empty'
  if command -v sha256sum >/dev/null 2>&1; then
    checksum=$(sha256sum "$installer") || fail 'could not hash the downloaded installer'
  else
    checksum=$(shasum -a 256 "$installer") || fail 'could not hash the downloaded installer'
  fi
  checksum=${checksum%% *}
  [[ "$checksum" == "$INSTALLER_SHA256" ]] ||
    fail "installer SHA-256 mismatch: expected $INSTALLER_SHA256, got $checksum"
  sh -n "$installer" || fail 'downloaded installer failed shell syntax check'
  printf 'Verified installer SHA-256: %s\n' "$checksum"
}

install_nix() {
  local installer reply
  [[ "$(id -u)" != 0 ]] || fail 'run this guide as your normal user; the upstream installer will request sudo'
  if [[ "$assume_yes" != 1 ]]; then
    [[ -t 0 ]] || fail 'installation requires an interactive terminal or --yes; use --dry-run for a noninteractive check'
    read -r -p 'Type install to download and run the upstream installer: ' reply || fail 'input ended'
    [[ "$reply" == install ]] || fail 'installation cancelled'
  fi

  installer=$temp_dir/nix-install.sh
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --connect-timeout 15 --max-time 180 -fsSL \
    "$INSTALLER_URL" -o "$installer" || fail "download failed: $INSTALLER_URL"
  verify_installer "$installer"

  check_fresh_host
  if [[ "$mode" == multi ]]; then
    load_accounts
    check_ids
    ((${#conflicts[@]} == 0)) || fail 'account IDs changed during download; run the guide again'
  fi
  run_upstream_installer "$installer"
  printf 'Installer finished. ./install.sh continues by itself; when running this guide alone, open a new shell, then run: nix --version\n'
}

run_upstream_installer() {
  local installer=$1
  if [[ "$mode" == multi ]]; then
    export NIX_FIRST_BUILD_UID=$first_uid NIX_BUILD_GROUP_ID=$group_gid NIX_USER_COUNT=$user_count
    # The upstream macOS installer selects daemon mode by default.
    if [[ "$platform" == Darwin ]]; then sh "$installer"; else sh "$installer" --daemon; fi
  else
    sh "$installer" --no-daemon
  fi
}

main() {
  parse_args "$@"
  detect_platform
  check_fresh_host
  check_prerequisites
  temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/nix-guide.XXXXXX") || fail 'could not create temporary directory'
  trap cleanup EXIT
  if [[ "$mode" == multi ]]; then
    check_id_inputs
    load_accounts
    adopt_existing_accounts
    choose_ids
  fi
  print_plan
  if [[ "$dry_run" == 1 ]]; then
    print_install_options
    return 0
  fi
  install_nix
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
