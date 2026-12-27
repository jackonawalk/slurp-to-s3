#!/usr/bin/env bash
# Variables defined here are used by the scripts that source this file.
# shellcheck disable=SC2034
#
# Shared helpers for slurp-to-s3. Source this file; don't execute it.
# Written for the bash 3.2 that ships with macOS (no associative arrays, no mapfile).

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${SLURP_CONFIG:-$REPO_DIR/config.env}"
STATE_FILE="$REPO_DIR/.stack-outputs.env"
TEMPLATE_FILE="$REPO_DIR/infra/template.yaml"
EXCLUDES_DIR="$REPO_DIR/excludes"   # every *.txt in it, one file per kind of exclusion
# SLURP_VARIANT (for example "dev") runs a second setup beside the normal one:
# its own state, logs, Keychain entries and agent, so the two never mix. The
# Slurp app's development build uses it.
VARIANT="${SLURP_VARIANT:-}"
if ! [[ "$VARIANT" =~ ^[a-z]{0,12}$ ]]; then
  printf '✗ SLURP_VARIANT must be up to 12 lowercase letters (got "%s").\n' "$VARIANT" >&2
  exit 1
fi
# SLURP_LOG_DIR / SLURP_STATE_DIR are for testing only.
LOG_DIR="${SLURP_LOG_DIR:-$HOME/Library/Logs/slurp-to-s3${VARIANT:+-$VARIANT}}"
STATE_DIR="${SLURP_STATE_DIR:-$HOME/Library/Application Support/slurp-to-s3${VARIANT:+-$VARIANT}}"
STATUS_FILE="$STATE_DIR/status.json"     # written by backup.sh, read by the Slurp app's menu bar item
LAUNCHER_SRC="$REPO_DIR/launcher/slurp-to-s3-backup.c"
LAUNCHER_BIN="$STATE_DIR/slurp-to-s3-backup"
AGENT_LABEL="com.slurp-to-s3.backup${VARIANT:+.$VARIANT}"
AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
STAGE_SRC="$REPO_DIR/helper/slurp-to-s3-stage.c"
# SLURP_STAGE_BIN: a prebuilt staging helper to use instead of compiling one
# (the Slurp app ships it signed inside the app).
STAGE_BIN="${SLURP_STAGE_BIN:-$HOME/Library/Application Support/slurp-to-s3/slurp-to-s3-stage}"
# The menu bar item moved to the Slurp app. These are only used to remove the
# copy that older versions of this repo installed.
OLD_MENU_BIN="$STATE_DIR/slurp-to-s3-menu"
OLD_MENU_LABEL="com.slurp-to-s3.menu"
OLD_MENU_PLIST="$HOME/Library/LaunchAgents/$OLD_MENU_LABEL.plist"
MIN_AWS_CLI="2.32.0"
# SLURP_AWS_CLI: an AWS CLI to use instead of the one on PATH. The Slurp app
# downloads its own copy with scripts/install-aws-cli.sh and points this at it.
if [[ -n "${SLURP_AWS_CLI:-}" ]]; then
  if [[ "$(basename "$SLURP_AWS_CLI")" != aws || ! -x "$SLURP_AWS_CLI" ]]; then
    printf '✗ SLURP_AWS_CLI must point to an aws program (got "%s").\n' "$SLURP_AWS_CLI" >&2
    exit 1
  fi
  PATH="$(dirname "$SLURP_AWS_CLI"):$PATH"
  export PATH
fi
# SLURP_RCLONE: the rclone program that encrypts and uploads in Slurp account
# mode (default: the one on PATH). scripts/install-rclone.sh downloads it.
RCLONE="${SLURP_RCLONE:-rclone}"
if [[ -n "${SLURP_RCLONE:-}" && ( "$(basename "$SLURP_RCLONE")" != rclone || ! -x "$SLURP_RCLONE" ) ]]; then
  printf '✗ SLURP_RCLONE must point to an rclone program (got "%s").\n' "$SLURP_RCLONE" >&2
  exit 1
fi
# Slurp account mode: the Slurp app writes this file when the Mac is connected
# to a Slurp account. While it exists, the bucket, region and folder come from
# it and the uploads use short-lived credentials from the Slurp service, so
# config.env, the CloudFormation stack and the long-lived backup key are not
# needed. SLURP_ACCOUNT=0 ignores the file.
ACCOUNT_FILE="${SLURP_ACCOUNT_FILE:-$STATE_DIR/account.env}"
# SLURP_ACCOUNT_KEYCHAIN is for testing only.
ACCOUNT_KEYCHAIN_SERVICE="${SLURP_ACCOUNT_KEYCHAIN:-com.slurpbackup.Slurp${VARIANT:+.$VARIANT}}"
ACCOUNT_CREDENTIALS_HELPER="$REPO_DIR/scripts/account-credentials.sh"
# Reports queued for the Slurp service (Slurp account mode only; see report_event).
REPORT_QUEUE="$STATE_DIR/report-queue.jsonl"
REPORT_QUEUE_MAX=500

# ---------- output ----------
if [[ -t 1 ]]; then
  _B=$'\033[1m'; _R=$'\033[31m'; _G=$'\033[32m'; _Y=$'\033[33m'; _C=$'\033[36m'; _N=$'\033[0m'
else
  _B=""; _R=""; _G=""; _Y=""; _C=""; _N=""
fi
info() { printf '%s==>%s %s\n' "$_C" "$_N" "$*"; }
ok()   { printf '%s✓%s %s\n' "$_G" "$_N" "$*"; }
warn() { printf '%s!%s %s\n' "$_Y" "$_N" "$*" >&2; }
die()  { printf '%s✗ %s%s\n' "$_R" "$*" "$_N" >&2; exit 1; }
bold() { printf '%s%s%s' "$_B" "$*" "$_N"; }

# confirm "Question?" [default y|n]  -> returns 0 for yes. YES=1 auto-confirms.
confirm() {
  local prompt="$1" def="${2:-y}" reply hint="[Y/n]"
  [[ "$def" == "n" ]] && hint="[y/N]"
  if [[ "${YES:-}" == "1" ]]; then return 0; fi
  [[ -t 0 ]] || die "Need confirmation for: $prompt (re-run with YES=1 to auto-confirm)"
  read -r -p "$prompt $hint " reply || true
  reply="${reply:-$def}"
  [[ "$reply" =~ ^[Yy] ]]
}

# ---------- prerequisites ----------
require_macos() { [[ "$(uname -s)" == "Darwin" ]] || die "slurp-to-s3 only supports macOS."; }

# version_ge 2.34.1 2.32.0 -> true
version_ge() {
  local IFS=. i a b
  read -r -a a <<<"$1"; read -r -a b <<<"$2"
  for i in 0 1 2; do
    if (( ${a[i]:-0} > ${b[i]:-0} )); then return 0; fi
    if (( ${a[i]:-0} < ${b[i]:-0} )); then return 1; fi
  done
  return 0
}

require_aws_cli() {
  command -v aws >/dev/null 2>&1 || die "AWS CLI not found. Install it: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
  local v
  v="$(aws --version 2>&1 | sed -E 's#^aws-cli/([0-9.]+).*#\1#')"
  version_ge "$v" "$MIN_AWS_CLI" || die "AWS CLI $v is too old (need >= $MIN_AWS_CLI for 'aws login'). Update: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
}

# ---------- Slurp account ----------
account_mode() { [[ "${SLURP_ACCOUNT:-1}" != 0 && -f "$ACCOUNT_FILE" ]]; }

# Reads the account file into ACCOUNT_API_URL, ACCOUNT_BUCKET, ACCOUNT_REGION
# and ACCOUNT_DIRECTORY. The file is parsed, never sourced, and every value is
# checked, so nothing in it can run as a command.
load_account() {
  local key value
  ACCOUNT_API_URL=""; ACCOUNT_BUCKET=""; ACCOUNT_REGION=""; ACCOUNT_DIRECTORY=""
  while IFS='=' read -r key value || [[ -n "$key" ]]; do
    case "$key" in
      SLURP_API_URL) ACCOUNT_API_URL="$value" ;;
      BUCKET)        ACCOUNT_BUCKET="$value" ;;
      REGION)        ACCOUNT_REGION="$value" ;;
      DIRECTORY)     ACCOUNT_DIRECTORY="$value" ;;
    esac
  done <"$ACCOUNT_FILE"
  local hint="Reconnect this Mac from the Slurp menu."
  [[ "$ACCOUNT_API_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ || "$ACCOUNT_API_URL" =~ ^http://(localhost|127\.0\.0\.1)(:[0-9]+)?$ ]] \
    || die "$ACCOUNT_FILE has no valid SLURP_API_URL. $hint"
  [[ "$ACCOUNT_BUCKET" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die "$ACCOUNT_FILE has no valid BUCKET. $hint"
  [[ "$ACCOUNT_REGION" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || die "$ACCOUNT_FILE has no valid REGION. $hint"
  [[ "$ACCOUNT_DIRECTORY" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "$ACCOUNT_FILE has no valid DIRECTORY. $hint"
}

# ---------- config ----------
load_config() {
  if account_mode; then
    load_account
    # config.env is optional here; it can still set the schedule.
    # shellcheck source=/dev/null
    if [[ -f "$CONFIG_FILE" ]]; then source "$CONFIG_FILE"; fi
    ADMIN_PROFILE="${ADMIN_PROFILE:-}"
    REGION="$ACCOUNT_REGION"
    BACKUP_NAME="$ACCOUNT_DIRECTORY"
  else
    [[ -f "$CONFIG_FILE" ]] || die "No config found at $CONFIG_FILE. Run ./setup.sh (or copy config.env.example to config.env)."
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
    : "${ADMIN_PROFILE:?ADMIN_PROFILE must be set in config.env}"
    : "${REGION:?REGION must be set in config.env}"
  fi
  STACK_NAME="${STACK_NAME:-slurp-to-s3}"
  BUDGET_EMAIL="${BUDGET_EMAIL:-}"
  BUDGET_USD="${BUDGET_USD:-10}"
  RETENTION_DAYS="${RETENTION_DAYS:-365}"
  MAX_VERSIONS_PER_FILE="${MAX_VERSIONS_PER_FILE:-30}"
  BACKUP_INTERVAL_MINUTES="${BACKUP_INTERVAL_MINUTES:-60}"
  SKIP_ON_BATTERY="${SKIP_ON_BATTERY:-false}"
  FULL_SYNC_HOURS="${FULL_SYNC_HOURS:-24}"
  if ! [[ "$FULL_SYNC_HOURS" =~ ^[0-9]+$ ]] || (( FULL_SYNC_HOURS < 1 )); then
    die "FULL_SYNC_HOURS must be a whole number of hours, 1 or more (got '$FULL_SYNC_HOURS')."
  fi
  if [[ -z "${BACKUP_NAME:-}" ]]; then
    BACKUP_NAME="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
  fi
  KEYCHAIN_SERVICE="$STACK_NAME"
  if account_mode; then KEYCHAIN_SERVICE="$ACCOUNT_KEYCHAIN_SERVICE"; fi
}

# Run the AWS CLI as the admin profile (used for deploy and key management only).
aws_admin() { aws --profile "$ADMIN_PROFILE" --region "$REGION" "$@"; }

require_admin_login() {
  if ! aws_admin sts get-caller-identity >/dev/null 2>&1; then
    die "Profile '$ADMIN_PROFILE' has no valid session. Run: aws login --profile $ADMIN_PROFILE"
  fi
}

load_state() {
  if account_mode; then BUCKET="$ACCOUNT_BUCKET"; BACKUP_USER=""; return 0; fi
  [[ -f "$STATE_FILE" ]] || die "Stack outputs not found. Run 'make deploy' first."
  # shellcheck source=/dev/null
  source "$STATE_FILE"
  : "${BUCKET:?BUCKET missing from $STATE_FILE; run make deploy}"
  : "${BACKUP_USER:?BACKUP_USER missing from $STATE_FILE; run make deploy}"
}

# ---------- Keychain-held backup credentials ----------
keychain_get() { security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$1" -w 2>/dev/null; }

# Stores a secret without putting it on any process's argv: `security -i` reads
# the command from stdin, and printf is a bash builtin (no child process).
# No -T: an item trusts the program that created it, /usr/bin/security, anyway.
# With -T, updating an item also changes who may read it, and macOS asks for the
# login password each time (or fails, when the Mac is awake with its lid shut).
keychain_put() {
  local account="$1" value="$2"
  printf 'add-generic-password -U -s %s -a %s -l %s -w %s\n' \
    "$KEYCHAIN_SERVICE" "$account" "$KEYCHAIN_SERVICE:$account" "$value" | security -i >/dev/null
  [[ "$(keychain_get "$account")" == "$value" ]] || die "Failed to store '$account' in Keychain."
}

keychain_delete() { security delete-generic-password -s "$KEYCHAIN_SERVICE" -a "$1" >/dev/null 2>&1 || true; }

have_backup_credentials() {
  if account_mode; then keychain_get computer-token >/dev/null; return; fi
  keychain_get access-key-id >/dev/null && keychain_get secret-access-key >/dev/null
}

# Export the backup user's key into this process's environment so plain `aws`
# calls use it. The user's ~/.aws/config is never touched or read: the job gets
# its own minimal CLI config. Upload concurrency is the AWS CLI's default (10).
use_backup_credentials() {
  if account_mode; then use_account_credentials; return; fi
  have_backup_credentials || die "No backup credentials in Keychain. Run 'make credentials'."
  unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SESSION_TOKEN
  local cfg="$REPO_DIR/.aws-backup-config"
  printf '[default]\nregion = %s\n' "$REGION" >"$cfg"
  export AWS_CONFIG_FILE="$cfg" AWS_SHARED_CREDENTIALS_FILE=/dev/null
  AWS_ACCESS_KEY_ID="$(keychain_get access-key-id)"
  AWS_SECRET_ACCESS_KEY="$(keychain_get secret-access-key)"
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
  export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
}

# Slurp account mode: no AWS key is held here. The AWS CLI asks the helper for
# credentials whenever it needs them (and again before they expire); they last
# an hour and only reach this Mac's folder in the bucket.
use_account_credentials() {
  have_backup_credentials || die "This Mac isn't connected to a Slurp account. Choose 'Connect to Slurp' in the Slurp menu."
  unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  local cfg="$STATE_DIR/aws-account-config"
  mkdir -p "$STATE_DIR"
  # Spaces in the helper's path are escaped, not quoted: rclone's AWS SDK runs
  # the line through a shell without the quotes, and the AWS CLI accepts both.
  printf '[default]\nregion = %s\ncredential_process = %s\n' "$REGION" "${ACCOUNT_CREDENTIALS_HELPER// /\\ }" >"$cfg"
  export AWS_CONFIG_FILE="$cfg" AWS_SHARED_CREDENTIALS_FILE=/dev/null
  export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
}

# ---------- encryption (Slurp account mode) ----------
# In Slurp account mode every file is encrypted on this Mac before it is
# uploaded, contents and name, with rclone's crypt format. The key is made by
# the Slurp app and kept in the Keychain; the Slurp service never has it, so
# nobody but the account's owner can read the backup. Files go to
# <folder>/encrypted in the bucket, one object per file.
encrypted_mode() { account_mode; }

require_rclone() {
  command -v "$RCLONE" >/dev/null 2>&1 || die "rclone not found. Run scripts/install-rclone.sh, or reinstall Slurp."
}

# Points rclone at this Mac's encrypted folder as the remote "slurp:". All of
# rclone's settings come from the environment set here; it reads no config
# file. Call use_backup_credentials first. Never run this with tracing on.
use_encryption() {
  require_rclone
  local password salt
  if ! { password="$(keychain_get encryption-password)" && salt="$(keychain_get encryption-salt)"; }; then
    die "This Mac has no encryption key yet. Open Slurp to finish setting it up."
  fi
  : >"$STATE_DIR/rclone.conf"
  export RCLONE_CONFIG="$STATE_DIR/rclone.conf"
  export RCLONE_CONFIG_SLURPS3_TYPE=s3 RCLONE_CONFIG_SLURPS3_PROVIDER=AWS RCLONE_CONFIG_SLURPS3_ENV_AUTH=true
  export RCLONE_CONFIG_SLURPS3_REGION="$REGION" RCLONE_CONFIG_SLURPS3_STORAGE_CLASS=INTELLIGENT_TIERING
  # The bucket exists already, and this Mac isn't allowed to create or check one.
  export RCLONE_CONFIG_SLURPS3_NO_CHECK_BUCKET=true
  export RCLONE_CONFIG_SLURP_TYPE=crypt RCLONE_CONFIG_SLURP_REMOTE="slurps3:$BUCKET/$BACKUP_NAME/encrypted"
  # base64 names are shorter than the default, so long paths still fit in S3's key limit.
  export RCLONE_CONFIG_SLURP_FILENAME_ENCODING=base64
  # rclone wants its passwords "obscured"; they go in on stdin, never as arguments.
  RCLONE_CONFIG_SLURP_PASSWORD="$(printf '%s' "$password" | "$RCLONE" obscure -)" || die "rclone couldn't read the encryption key."
  RCLONE_CONFIG_SLURP_PASSWORD2="$(printf '%s' "$salt" | "$RCLONE" obscure -)" || die "rclone couldn't read the encryption key."
  export RCLONE_CONFIG_SLURP_PASSWORD RCLONE_CONFIG_SLURP_PASSWORD2
}

# For restores: prefer the backup key, fall back to the admin profile (e.g. on a
# brand-new Mac where the Keychain is empty but you can `aws login`).
use_restore_credentials() {
  if account_mode; then
    use_account_credentials
  elif have_backup_credentials; then
    use_backup_credentials
  else
    warn "No backup key in Keychain; using admin profile '$ADMIN_PROFILE'."
    require_admin_login
    export AWS_PROFILE="$ADMIN_PROFILE" AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
  fi
}

# This copy's version: the commit the Slurp app bundled (VERSION), or git's.
cli_version() {
  if [[ -f "$REPO_DIR/VERSION" ]]; then
    cut -c1-12 "$REPO_DIR/VERSION"
  elif [[ -e "$REPO_DIR/.git" ]] && xcode-select -p >/dev/null 2>&1; then
    # Only with the developer tools: otherwise the `git` stub pops up an install dialog.
    git -C "$REPO_DIR" describe --always --dirty 2>/dev/null || echo unknown
  else
    echo unknown
  fi
}

# ---------- reports to the Slurp service ----------
# In Slurp account mode, runs report what happened (a summary of each run,
# warnings and errors) so problems can be spotted and fixed. Reports never
# include file names or paths: callers pass fixed wording and counts only.
# SLURP_REPORTING=0 turns this off. See README → "What Slurp reports".
reporting_enabled() { account_mode && [[ "${SLURP_REPORTING:-1}" != 0 && -z "${DRYRUN:-}" ]]; }

json_string() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\n'/ }"; s="${s//$'\r'/ }"; s="${s//$'\t'/ }"
  printf '"%s"' "$(printf '%s' "$s" | tr -d '\000-\037')"
}

# report_event <info|warning|error> <event.name> <message> [key=value ...]
# Queues one report; nothing is sent until send_reports. Never fails the caller.
report_event() {
  reporting_enabled || return 0
  local level="$1" event="$2" message="$3" data="" pair key value
  shift 3
  [[ "$event" =~ ^[a-z][a-z0-9_.]{0,63}$ ]] || return 0
  for pair in "$@"; do
    key="${pair%%=*}"; value="${pair#*=}"
    [[ "$key" =~ ^[a-z][a-z0-9_]{0,63}$ ]] || continue
    if [[ "$value" =~ ^-?[0-9]{1,15}$ || "$value" == true || "$value" == false ]]; then
      data+="${data:+,}\"$key\":$value"
    else
      data+="${data:+,}\"$key\":$(json_string "${value:0:500}")"
    fi
  done
  {
    mkdir -p "$STATE_DIR"
    printf '{"time":%d,"level":%s,"event":%s,"message":%s,"data":{%s}}\n' \
      "$(date +%s)" "$(json_string "$level")" "$(json_string "$event")" "$(json_string "${message:0:1000}")" "$data" \
      >>"$REPORT_QUEUE"
    if (( $(wc -l <"$REPORT_QUEUE") > REPORT_QUEUE_MAX )); then
      tail -n "$REPORT_QUEUE_MAX" "$REPORT_QUEUE" >"$REPORT_QUEUE.tmp" && mv -f "$REPORT_QUEUE.tmp" "$REPORT_QUEUE"
    fi
  } 2>/dev/null || true
}

# Sends queued reports, 50 at a time. Reports the service didn't take stay
# queued for the next run, so a Mac that's offline reports later. Best effort:
# never fails the caller, and gives up after a few slow requests.
send_reports() {
  reporting_enabled || return 0
  [[ -s "$REPORT_QUEUE" ]] || return 0
  local token batch body code sent=0
  token="$(security find-generic-password -s "$KEYCHAIN_SERVICE" -a computer-token -w 2>/dev/null)" || return 0
  batch="$(mktemp)"; body="$(mktemp)"
  while [[ -s "$REPORT_QUEUE" ]] && (( sent < 10 )); do
    head -n 50 "$REPORT_QUEUE" >"$batch"
    { printf '{"cli_version":%s,"events":[' "$(json_string "$(cli_version)")"
      paste -sd, "$batch"
      printf ']}'; } >"$body"
    # The token goes to curl on stdin, so it never appears in a process's arguments.
    code="$(printf 'Authorization: Bearer %s\n' "$token" \
      | curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -X POST -H @- \
          -H 'Content-Type: application/json' -H 'Accept: application/json' \
          --data-binary "@$body" "$ACCOUNT_API_URL/api/computer/events" 2>/dev/null)" || code=000
    case "$code" in
      2??|422) ;;   # sent, or refused as malformed: either way don't send this batch again
      *) break ;;   # offline, signed out or rate limited: try again next run
    esac
    tail -n +51 "$REPORT_QUEUE" >"$REPORT_QUEUE.tmp" && mv -f "$REPORT_QUEUE.tmp" "$REPORT_QUEUE"
    sent=$((sent + 1))
  done
  rm -f "$batch" "$body"
  return 0
}

# Removes anything shaped like a credential from text on stdin. The Slurp
# service applies the same rules to support logs as a second line of defence.
redact_credentials() {
  /usr/bin/perl -pe '
    s/(\bauthorization\b["\x27]?\s*[:=]\s*).*/$1\[redacted\]/i;
    s/(\b(?:x-amz-security-token|aws_session_token|aws_secret_access_key|sessiontoken|secretaccesskey|session_token|secret_access_key)\b["\x27]?\s*[:=]\s*b?["\x27]?)[^\s"\x27,}]+/$1\[redacted\]/ig;
    s/(\bRCLONE_CONFIG_[A-Z0-9_]*PASSWORD2?\b["\x27]?\s*[:=]\s*["\x27]?)[^\s"\x27,}]+/$1\[redacted\]/g;
    s/IQoJb3JpZ2lu[A-Za-z0-9\/+=%]+/\[redacted\]/g;
    s/\bBearer\s+\S+/Bearer \[redacted\]/ig;
    s/\b\d+\|[A-Za-z0-9]{40,}\b/\[redacted\]/g;
  '
}

# Where a machine's files live in the bucket: encrypted in Slurp account mode.
remote_root() {
  if encrypted_mode; then printf 's3://%s/%s/encrypted' "$BUCKET" "$1"; else printf 's3://%s/%s/home' "$BUCKET" "$1"; fi
}

notify() {
  # Best effort macOS notification; never fail the caller.
  osascript -e "display notification \"${2//\"/\\\"}\" with title \"${1//\"/\\\"}\"" >/dev/null 2>&1 || true
}

# Build the staging helper (helper/slurp-to-s3-stage.c) if it's missing or its
# source changed. It needs no Full Disk Access of its own: it runs under the launcher.
build_stage_helper() {
  if [[ -n "${SLURP_STAGE_BIN:-}" ]]; then
    [[ -x "$STAGE_BIN" ]] || die "The staging helper $STAGE_BIN is missing. Reinstall Slurp."
    return 0
  fi
  local id; id="$(shasum -a 256 <"$STAGE_SRC" | cut -d' ' -f1)"
  if [[ -x "$STAGE_BIN" && "$(cat "$STAGE_BIN.build-id" 2>/dev/null)" == "$id" ]]; then return 0; fi
  xcode-select -p >/dev/null 2>&1 || die "Xcode Command Line Tools are needed. Install them with: xcode-select --install"
  mkdir -p "$(dirname "$STAGE_BIN")"
  cc -Wall -Wextra -Werror -O2 -o "$STAGE_BIN.new" "$STAGE_SRC" || die "Failed to build the staging helper."
  mv -f "$STAGE_BIN.new" "$STAGE_BIN"
  printf '%s\n' "$id" >"$STAGE_BIN.build-id"
  ok "Built staging helper: $STAGE_BIN"
}

# Remove the menu bar item that older versions installed. Returns 0 if one was there.
remove_old_menubar() {
  [[ -e "$OLD_MENU_PLIST" || -e "$OLD_MENU_BIN" ]] || return 1
  launchctl bootout "gui/$(id -u)/$OLD_MENU_LABEL" 2>/dev/null || true
  rm -f "$OLD_MENU_PLIST" "$OLD_MENU_BIN"
}
