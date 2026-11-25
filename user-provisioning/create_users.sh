#!/usr/bin/env bash
#
# create_users.sh - Create Linux user accounts from a CSV file.
#
# SAFE BY DEFAULT: the script runs in dry-run mode and changes nothing
# unless you pass --apply. See README.md next to this file.
#
# CSV format (header row required):
#   username,full_name,groups,shell
#   alice,Alice Johnson,devteam;qa,/bin/bash
#
# Exit codes:
#   0  every row was created (or would be, in dry-run) or skipped as existing
#   1  one or more rows failed validation or creation
#   2  fatal error or aborted (bad arguments, unreadable CSV, not root, ...)

set -uo pipefail
# -u          : using an unset variable is an error (catches typos).
# -o pipefail : a pipeline fails if ANY command in it fails, not just the last.
# We deliberately do NOT use `set -e`: one bad CSV row should be logged and
# skipped rather than abort the run, so every command's exit status is
# checked explicitly instead.

# Bash 4.4+ is needed for associative arrays and for expanding empty arrays
# safely under `set -u`.
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
  echo "$0: bash 4.4 or newer is required" >&2
  exit 2
fi

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------
readonly SCRIPT_NAME="${0##*/}"
readonly EXPECTED_HEADER="username,full_name,groups,shell"
# A lowercase letter or underscore first, then up to 31 lowercase letters,
# digits, underscores or hyphens. This is the conservative, portable rule used
# by Debian/Ubuntu tooling (32 characters maximum).
readonly NAME_REGEX='^[a-z_][a-z0-9_-]{0,31}$'
readonly DEFAULT_SHELL="/bin/bash"
readonly PASSWORD_LENGTH=16
readonly EXIT_OK=0
readonly EXIT_ROW_ERRORS=1
readonly EXIT_FATAL=2

# Set to 0 only by the test suite, which replaces useradd & co. with stubs.
# It cannot be used to bypass anything: without root the real commands fail.
readonly REQUIRE_ROOT="${CREATE_USERS_REQUIRE_ROOT:-1}"

# ---------------------------------------------------------------------------
# Options (set by parse_args) and run state
# ---------------------------------------------------------------------------
APPLY=0
ASSUME_YES=0
LOG_FILE="./create_users.log"
CREDS_FILE=""
CSV_FILE=""

COUNT_OK=0
COUNT_SKIPPED=0
COUNT_FAILED=0

declare -A SEEN_USERS=()       # username -> CSV line it first appeared on
declare -A HANDLED_GROUPS=()   # groups created (or simulated) in this run
# The "plan": one entry per valid row, filled in phase 1, executed in phase 2.
PLAN_LINE=() PLAN_USER=() PLAN_NAME=() PLAN_GROUPS=() PLAN_SHELL=()

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options] <users.csv>

Create Linux user accounts from a CSV file. Runs in DRY-RUN mode by default.

Options:
  -n, --dry-run            Show what would be done; change nothing (default).
  -a, --apply              Actually create users and groups (requires root).
  -y, --yes                With --apply, skip the interactive confirmation.
  -l, --log FILE           Append the log to FILE (default: ./create_users.log).
  -c, --credentials FILE   Where to write generated temporary passwords
                           (default: ./credentials_<timestamp>.txt, mode 600).
  -h, --help               Show this help and exit.

The CSV header must be exactly:
  $EXPECTED_HEADER
Separate multiple groups with ';'. An empty shell defaults to $DEFAULT_SHELL.
EOF
}

usage_error() {
  printf '%s: %s\n' "$SCRIPT_NAME" "$1" >&2
  printf "Run '%s --help' for usage.\n" "$SCRIPT_NAME" >&2
  exit "$EXIT_FATAL"
}

mode_name() { if (( APPLY )); then echo "APPLY"; else echo "DRY-RUN"; fi; }

# log LEVEL message...  -> timestamped line on the terminal and in the log file.
# WARN and ERROR go to stderr so they stand out and can be redirected.
log() {
  local level="$1"; shift
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') [$(printf '%-7s' "$level")] $*"
  if [[ "$level" == "ERROR" || "$level" == "WARN" ]]; then
    printf '%s\n' "$line" >&2
  else
    printf '%s\n' "$line"
  fi
  printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
}

die() { log ERROR "$*"; exit "$EXIT_FATAL"; }

# trim STRING -> STRING without leading/trailing whitespace.
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# shell_quote ARGS... -> the arguments as you would type them in a shell.
# Plain words are left alone; anything else is wrapped in single quotes.
shell_quote() {
  local arg out=""
  for arg in "$@"; do
    if [[ "$arg" =~ ^[A-Za-z0-9_./,:=@%+-]+$ ]]; then
      out+="$arg "
    else
      out+="'${arg//\'/\'\\\'\'}' "
    fi
  done
  printf '%s' "${out% }"
}

# run "explanation" command [args...]
# The core safety wrapper. It ALWAYS explains the command and shows it exactly
# as it would be typed. In dry-run it stops there; in apply mode it runs the
# command, captures its output and returns its exit status.
run() {
  local explanation="$1"; shift
  local pretty output rc
  pretty="$(shell_quote "$@")"
  log EXPLAIN "$explanation"
  if (( ! APPLY )); then
    log DRY-RUN "would run: $pretty"
    return 0
  fi
  log RUN "$pretty"
  output="$("$@" 2>&1)"
  rc=$?
  if (( rc != 0 )); then
    log ERROR "command failed (exit $rc): $pretty${output:+ -> $output}"
    return "$rc"
  fi
  [[ -n "$output" ]] && log INFO "output: $output"
  return 0
}

# ---------------------------------------------------------------------------
# Argument parsing and preflight checks
# ---------------------------------------------------------------------------
parse_args() {
  local saw_dry_run=0 saw_apply=0
  while (( $# > 0 )); do
    case "$1" in
      -n|--dry-run) saw_dry_run=1 ;;
      -a|--apply)   saw_apply=1 ;;
      -y|--yes)     ASSUME_YES=1 ;;
      -l|--log)
        (( $# >= 2 )) || usage_error "$1 needs a file argument"
        LOG_FILE="$2"; shift ;;
      -c|--credentials)
        (( $# >= 2 )) || usage_error "$1 needs a file argument"
        CREDS_FILE="$2"; shift ;;
      -h|--help) usage; exit "$EXIT_OK" ;;
      --) shift; break ;;
      -*) usage_error "unknown option: $1" ;;
      *)
        [[ -z "$CSV_FILE" ]] || usage_error "only one CSV file may be given"
        CSV_FILE="$1" ;;
    esac
    shift
  done
  if (( $# > 0 )); then   # anything after "--" is the CSV file
    [[ -z "$CSV_FILE" && $# -eq 1 ]] || usage_error "only one CSV file may be given"
    CSV_FILE="$1"
  fi
  if (( saw_dry_run && saw_apply )); then
    usage_error "--dry-run and --apply cannot be used together"
  fi
  APPLY=$saw_apply
  [[ -n "$CSV_FILE" ]] || usage_error "missing CSV file"
}

preflight() {
  # Make sure the log is writable before anything else, so nothing goes unlogged.
  if ! { : >> "$LOG_FILE"; } 2>/dev/null; then
    printf '%s: cannot write log file: %s\n' "$SCRIPT_NAME" "$LOG_FILE" >&2
    exit "$EXIT_FATAL"
  fi

  log INFO "===== $SCRIPT_NAME started (mode: $(mode_name), csv: $CSV_FILE, run by: $(id -un)) ====="

  [[ -e "$CSV_FILE" ]] || die "CSV file not found: $CSV_FILE"
  [[ -f "$CSV_FILE" ]] || die "not a regular file: $CSV_FILE"
  [[ -r "$CSV_FILE" ]] || die "CSV file is not readable: $CSV_FILE"
  [[ -s "$CSV_FILE" ]] || die "CSV file is empty: $CSV_FILE"

  # getent is needed even for a dry-run (it is how we detect existing users).
  command -v getent >/dev/null 2>&1 || die "required command not found: getent"
  local cmd missing=()
  for cmd in useradd groupadd userdel chpasswd chage; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if (( ${#missing[@]} > 0 )); then
    (( APPLY )) && die "required command(s) not found: ${missing[*]}"
    log WARN "command(s) not found, needed for --apply: ${missing[*]}"
  fi

  if (( APPLY && REQUIRE_ROOT && EUID != 0 )); then
    die "--apply must be run as root (try: sudo $0 --apply $CSV_FILE)"
  fi

  local header=""
  IFS= read -r header < "$CSV_FILE"
  header="${header%$'\r'}"                # Windows line ending
  header="${header#$'\xEF\xBB\xBF'}"      # byte-order mark added by Excel
  header="$(trim "$header")"
  [[ "$header" == "$EXPECTED_HEADER" ]] \
    || die "unexpected CSV header: '$header' (expected '$EXPECTED_HEADER')"
}

# ---------------------------------------------------------------------------
# Phase 1: validate every row and build the plan. Nothing is changed here.
# ---------------------------------------------------------------------------
row_error() {
  local line_no="$1"; shift
  log ERROR "line $line_no: $*"
  COUNT_FAILED=$((COUNT_FAILED + 1))
}

shell_is_allowed() {
  local shell="$1"
  [[ -x "$shell" ]] || return 1
  grep -Fxq -- "$shell" /etc/shells 2>/dev/null && return 0
  # nologin is deliberately absent from /etc/shells but is valid for
  # service accounts that must never log in interactively.
  [[ "$shell" == "/usr/sbin/nologin" || "$shell" == "/sbin/nologin" ]]
}

validate_row() {
  local line_no="$1" line="$2"
  local username full_name groups shell commas g

  if [[ "$line" == *'"'* ]]; then
    row_error "$line_no" "quoted fields are not supported; remove the double quotes (and any commas inside names)"
    return
  fi
  # Count commas instead of fields: `read -a` silently drops empty trailing fields.
  commas="${line//[^,]/}"
  if (( ${#commas} != 3 )); then
    row_error "$line_no" "expected 4 comma-separated fields, found $(( ${#commas} + 1 ))"
    return
  fi
  IFS=',' read -r username full_name groups shell <<< "$line"
  username="$(trim "$username")"
  full_name="$(trim "$full_name")"
  groups="$(trim "$groups")"
  shell="$(trim "$shell")"

  # --- username -----------------------------------------------------------
  if [[ -z "$username" ]]; then
    row_error "$line_no" "username is empty"
    return
  fi
  if ! [[ "$username" =~ $NAME_REGEX ]]; then
    row_error "$line_no" "invalid username '$username' (lowercase letters, digits, '_' or '-'; must start with a letter or '_'; max 32 characters)"
    return
  fi
  if [[ -n "${SEEN_USERS[$username]:-}" ]]; then
    row_error "$line_no" "duplicate username '$username' in CSV (first seen on line ${SEEN_USERS[$username]})"
    return
  fi
  SEEN_USERS[$username]="$line_no"

  # --- full name (stored in the GECOS field of /etc/passwd) ---------------
  if [[ "$full_name" == *:* || "$full_name" == *[[:cntrl:]]* ]]; then
    row_error "$line_no" "full_name for '$username' must not contain ':' or control characters"
    return
  fi

  # --- supplementary groups ----------------------------------------------
  local -a raw_groups=() group_list=()
  local -A seen_groups=()
  if [[ -n "$groups" ]]; then
    IFS=';' read -r -a raw_groups <<< "$groups"
    for g in "${raw_groups[@]}"; do
      g="$(trim "$g")"
      [[ -z "$g" ]] && continue
      if ! [[ "$g" =~ $NAME_REGEX ]]; then
        row_error "$line_no" "invalid group name '$g' for '$username'"
        return
      fi
      [[ -n "${seen_groups[$g]:-}" ]] && continue   # ignore repeats like "qa;qa"
      seen_groups[$g]=1
      group_list+=("$g")
    done
  fi

  # --- login shell -------------------------------------------------------
  [[ -z "$shell" ]] && shell="$DEFAULT_SHELL"
  if ! shell_is_allowed "$shell"; then
    row_error "$line_no" "shell '$shell' for '$username' is not an executable listed in /etc/shells"
    return
  fi

  # --- checks against the live system ------------------------------------
  if getent passwd "$username" >/dev/null; then
    log WARN "line $line_no: user '$username' already exists - skipping (no changes)"
    COUNT_SKIPPED=$((COUNT_SKIPPED + 1))
    return
  fi
  if getent group "$username" >/dev/null; then
    row_error "$line_no" "a group named '$username' already exists; useradd would fail to create the user's private group"
    return
  fi

  local groups_joined
  groups_joined="$(IFS=,; printf '%s' "${group_list[*]}")"
  PLAN_LINE+=("$line_no")
  PLAN_USER+=("$username")
  PLAN_NAME+=("$full_name")
  PLAN_GROUPS+=("$groups_joined")
  PLAN_SHELL+=("$shell")
  log INFO "line $line_no: '$username' is valid (groups: ${groups_joined:-none}, shell: $shell)"
}

read_csv() {
  local line line_no=1 header trimmed
  log INFO "Phase 1/2: validating rows in $CSV_FILE (no changes are made in this phase)"
  {
    IFS= read -r -u 3 header   # header was already checked in preflight
    # `|| [[ -n $line ]]` also processes a last line with no trailing newline.
    while IFS= read -r -u 3 line || [[ -n "$line" ]]; do
      line_no=$((line_no + 1))
      line="${line%$'\r'}"
      trimmed="$(trim "$line")"
      [[ -z "$trimmed" || "$trimmed" == \#* ]] && continue   # blank or comment
      validate_row "$line_no" "$line"
    done
  } 3< "$CSV_FILE"
}

# ---------------------------------------------------------------------------
# Phase 2: execute (or simulate) the plan.
# ---------------------------------------------------------------------------
confirm() {
  (( APPLY )) || return 0
  if (( ASSUME_YES )); then
    log INFO "--yes given: skipping the confirmation prompt"
    return 0
  fi
  [[ -t 0 ]] || die "no terminal available to confirm; re-run with --yes to proceed non-interactively"
  printf '\nAbout to create %d user(s) on %s. Type "yes" to continue: ' \
    "${#PLAN_USER[@]}" "${HOSTNAME:-this host}" >&2
  local answer=""
  read -r answer || answer=""
  if [[ "$answer" != "yes" ]]; then
    log WARN "Aborted by operator - no changes were made"
    exit "$EXIT_FATAL"
  fi
  log INFO "Operator confirmed"
}

generate_password() {
  local raw
  # 96 random bytes -> base64 -> keep letters and digits only.
  raw="$(head -c 96 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')" || return 1
  (( ${#raw} >= PASSWORD_LENGTH )) || return 1
  printf '%s' "${raw:0:PASSWORD_LENGTH}"
}

set_password() {
  local user="$1" password="$2" output rc
  log EXPLAIN "chpasswd sets a random temporary password for '$user'. It reads 'user:password' from stdin, so the password never appears in the process list or in this log."
  if (( ! APPLY )); then
    log DRY-RUN "would run: printf '$user:<random password>' | chpasswd"
    return 0
  fi
  log RUN "printf '$user:********' | chpasswd"
  output="$(printf '%s:%s\n' "$user" "$password" | chpasswd 2>&1)"
  rc=$?
  if (( rc != 0 )); then
    log ERROR "chpasswd failed (exit $rc)${output:+: $output}"
    return "$rc"
  fi
}

record_credentials() {
  local user="$1" password="$2"
  if [[ ! -e "$CREDS_FILE" ]]; then
    # umask 077 in a subshell: the file is created readable by its owner only.
    ( umask 077 && : > "$CREDS_FILE" ) || return 1
    log INFO "Temporary passwords are written to $CREDS_FILE (mode 600)"
  fi
  chmod 600 "$CREDS_FILE" || return 1
  printf '%s:%s\n' "$user" "$password" >> "$CREDS_FILE"
}

ensure_group() {
  local group="$1"
  getent group "$group" >/dev/null && return 0
  [[ -n "${HANDLED_GROUPS[$group]:-}" ]] && return 0
  run "Group '$group' does not exist yet. groupadd creates it so users can be added to it." \
    groupadd "$group" || return 1
  HANDLED_GROUPS[$group]=1
}

rollback_user() {
  local user="$1"
  log WARN "Rolling back: removing partially created user '$user'"
  run "userdel --remove deletes the half-created account '$user' and its home directory, leaving the system as it was." \
    userdel --remove "$user" \
    || log ERROR "rollback failed - remove it manually with: sudo userdel --remove $user"
}

fail_user() {
  local line_no="$1" user="$2" reason="$3"
  log ERROR "line $line_no: '$user' was NOT created: $reason"
  COUNT_FAILED=$((COUNT_FAILED + 1))
}

create_user() {
  local i="$1"
  local line_no="${PLAN_LINE[i]}" user="${PLAN_USER[i]}" name="${PLAN_NAME[i]}"
  local groups="${PLAN_GROUPS[i]}" shell="${PLAN_SHELL[i]}"
  local g password=""

  log INFO "----- line $line_no: $user -----"

  # 1. Make sure every supplementary group exists.
  if [[ -n "$groups" ]]; then
    local -a glist=()
    IFS=',' read -r -a glist <<< "$groups"
    for g in "${glist[@]}"; do
      if ! ensure_group "$g"; then
        fail_user "$line_no" "$user" "could not create group '$g'"
        return
      fi
    done
  fi

  # 2. Create the account.
  local -a cmd=(useradd --create-home --shell "$shell")
  [[ -n "$name" ]] && cmd+=(--comment "$name")
  [[ -n "$groups" ]] && cmd+=(--groups "$groups")
  cmd+=("$user")
  local explanation="useradd creates the account '$user'. --create-home makes /home/$user (copied from /etc/skel); --shell sets the login shell"
  [[ -n "$name" ]] && explanation+="; --comment stores the full name"
  [[ -n "$groups" ]] && explanation+="; --groups adds the supplementary groups"
  if ! run "$explanation." "${cmd[@]}"; then
    fail_user "$line_no" "$user" "useradd failed"
    return
  fi

  # 3. Give it a random temporary password. From here on, any failure
  #    rolls the account back so we never leave a half-configured user.
  if (( APPLY )); then
    if ! password="$(generate_password)"; then
      rollback_user "$user"
      fail_user "$line_no" "$user" "could not generate a password"
      return
    fi
  fi
  if ! set_password "$user" "$password"; then
    rollback_user "$user"
    fail_user "$line_no" "$user" "could not set the password"
    return
  fi

  # 4. Force a password change at first login.
  if ! run "chage -d 0 marks the password as expired, so '$user' must choose their own at first login." \
      chage -d 0 "$user"; then
    rollback_user "$user"
    fail_user "$line_no" "$user" "could not expire the temporary password"
    return
  fi

  # 5. Save the temporary password for hand-over.
  if (( APPLY )) && ! record_credentials "$user" "$password"; then
    rollback_user "$user"
    fail_user "$line_no" "$user" "could not write $CREDS_FILE"
    return
  fi

  COUNT_OK=$((COUNT_OK + 1))
  if (( APPLY )); then
    log INFO "line $line_no: created user '$user'"
  else
    log INFO "line $line_no: user '$user' would be created"
  fi
}

summary() {
  local verb="Created"
  (( APPLY )) || verb="Would create"
  log INFO "===== Summary ($(mode_name)): $verb: $COUNT_OK | Skipped (already exist): $COUNT_SKIPPED | Failed: $COUNT_FAILED ====="
  if (( ! APPLY )); then
    log INFO "Dry-run only - nothing was changed. Re-run as root with --apply to make these changes."
  elif (( COUNT_OK > 0 )); then
    log INFO "Hand over the temporary passwords in $CREDS_FILE securely, then delete that file."
  fi
  if (( COUNT_FAILED > 0 )); then exit "$EXIT_ROW_ERRORS"; fi
  exit "$EXIT_OK"
}

main() {
  parse_args "$@"
  [[ -n "$CREDS_FILE" ]] || CREDS_FILE="./credentials_$(date +%Y%m%d_%H%M%S).txt"
  trap 'log WARN "Interrupted - stopping. Check $LOG_FILE for what was already done."; exit 130' INT TERM

  preflight
  read_csv

  local planned=${#PLAN_USER[@]} i
  log INFO "Validation finished: $planned to create, $COUNT_SKIPPED already exist, $COUNT_FAILED invalid"

  # All-or-nothing validation: never apply a partially broken file.
  if (( APPLY && COUNT_FAILED > 0 )); then
    die "Refusing to apply: fix the $COUNT_FAILED invalid row(s) above and re-run. No changes were made."
  fi
  if (( planned == 0 )); then
    log INFO "Nothing to create."
    summary
  fi

  confirm
  if (( APPLY )); then
    log INFO "Phase 2/2: creating $planned user(s)"
  else
    log INFO "Phase 2/2: simulating $planned user(s) - every command is explained and shown, none are run"
  fi
  for (( i = 0; i < planned; i++ )); do
    create_user "$i"
  done
  summary
}

main "$@"
