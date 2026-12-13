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
STAGE_BIN="$HOME/Library/Application Support/slurp-to-s3/slurp-to-s3-stage"
# The menu bar item moved to the Slurp app. These are only used to remove the
# copy that older versions of this repo installed.
OLD_MENU_BIN="$STATE_DIR/slurp-to-s3-menu"
OLD_MENU_LABEL="com.slurp-to-s3.menu"
OLD_MENU_PLIST="$HOME/Library/LaunchAgents/$OLD_MENU_LABEL.plist"
MIN_AWS_CLI="2.32.0"
# Slurp account mode: the Slurp app writes this file when the Mac is connected
# to a Slurp account. While it exists, the bucket, region and folder come from
# it and the uploads use short-lived credentials from the Slurp service, so
# config.env, the CloudFormation stack and the long-lived backup key are not
# needed. SLURP_ACCOUNT=0 ignores the file.
ACCOUNT_FILE="${SLURP_ACCOUNT_FILE:-$STATE_DIR/account.env}"
# SLURP_ACCOUNT_KEYCHAIN is for testing only.
ACCOUNT_KEYCHAIN_SERVICE="${SLURP_ACCOUNT_KEYCHAIN:-com.slurpbackup.Slurp${VARIANT:+.$VARIANT}}"
ACCOUNT_CREDENTIALS_HELPER="$REPO_DIR/scripts/account-credentials.sh"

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
keychain_put() {
  local account="$1" value="$2"
  printf 'add-generic-password -U -s %s -a %s -l %s -T /usr/bin/security -w %s\n' \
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
  printf '[default]\nregion = %s\ncredential_process = "%s"\n' "$REGION" "$ACCOUNT_CREDENTIALS_HELPER" >"$cfg"
  export AWS_CONFIG_FILE="$cfg" AWS_SHARED_CREDENTIALS_FILE=/dev/null
  export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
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

remote_root() { printf 's3://%s/%s/home' "$BUCKET" "$1"; }

notify() {
  # Best effort macOS notification; never fail the caller.
  osascript -e "display notification \"${2//\"/\\\"}\" with title \"${1//\"/\\\"}\"" >/dev/null 2>&1 || true
}

# Build the staging helper (helper/slurp-to-s3-stage.c) if it's missing or its
# source changed. It needs no Full Disk Access of its own: it runs under the launcher.
build_stage_helper() {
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
