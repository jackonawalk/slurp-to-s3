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
EXCLUDES_FILE="$REPO_DIR/excludes.txt"
LOG_DIR="$HOME/Library/Logs/slurp-to-s3"
STATE_DIR="$HOME/Library/Application Support/slurp-to-s3"
LAUNCHER_SRC="$REPO_DIR/launcher/slurp-to-s3-backup.c"
LAUNCHER_BIN="$STATE_DIR/slurp-to-s3-backup"
AGENT_LABEL="com.slurp-to-s3.backup"
AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
MIN_AWS_CLI="2.32.0"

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

# ---------- config ----------
load_config() {
  [[ -f "$CONFIG_FILE" ]] || die "No config found at $CONFIG_FILE. Run ./setup.sh (or copy config.env.example to config.env)."
  # shellcheck source=/dev/null
  source "$CONFIG_FILE"
  : "${ADMIN_PROFILE:?ADMIN_PROFILE must be set in config.env}"
  : "${REGION:?REGION must be set in config.env}"
  STACK_NAME="${STACK_NAME:-slurp-to-s3}"
  BUDGET_EMAIL="${BUDGET_EMAIL:-}"
  BUDGET_USD="${BUDGET_USD:-10}"
  RETENTION_DAYS="${RETENTION_DAYS:-365}"
  MAX_VERSIONS_PER_FILE="${MAX_VERSIONS_PER_FILE:-30}"
  BACKUP_INTERVAL_MINUTES="${BACKUP_INTERVAL_MINUTES:-60}"
  SKIP_ON_BATTERY="${SKIP_ON_BATTERY:-false}"
  UPLOAD_CONCURRENCY="${UPLOAD_CONCURRENCY:-4}"
  if ! [[ "$UPLOAD_CONCURRENCY" =~ ^[0-9]+$ ]] || (( UPLOAD_CONCURRENCY < 1 || UPLOAD_CONCURRENCY > 64 )); then
    die "UPLOAD_CONCURRENCY must be a whole number from 1 to 64 (got '$UPLOAD_CONCURRENCY')."
  fi
  FULL_SYNC_HOURS="${FULL_SYNC_HOURS:-24}"
  if ! [[ "$FULL_SYNC_HOURS" =~ ^[0-9]+$ ]] || (( FULL_SYNC_HOURS < 1 )); then
    die "FULL_SYNC_HOURS must be a whole number of hours, 1 or more (got '$FULL_SYNC_HOURS')."
  fi
  if [[ -z "${BACKUP_NAME:-}" ]]; then
    BACKUP_NAME="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
  fi
  KEYCHAIN_SERVICE="$STACK_NAME"
}

# Run the AWS CLI as the admin profile (used for deploy and key management only).
aws_admin() { aws --profile "$ADMIN_PROFILE" --region "$REGION" "$@"; }

require_admin_login() {
  if ! aws_admin sts get-caller-identity >/dev/null 2>&1; then
    die "Profile '$ADMIN_PROFILE' has no valid session. Run: aws login --profile $ADMIN_PROFILE"
  fi
}

load_state() {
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

have_backup_credentials() { keychain_get access-key-id >/dev/null && keychain_get secret-access-key >/dev/null; }

# Export the backup user's key into this process's environment so plain `aws`
# calls use it. The user's ~/.aws/config is never touched or read: the job gets
# its own minimal CLI config, which is also where upload concurrency is capped.
# Peak memory while uploading is roughly UPLOAD_CONCURRENCY x 8 MB chunk
# buffers plus ~100 MB for the CLI itself.
use_backup_credentials() {
  have_backup_credentials || die "No backup credentials in Keychain. Run 'make credentials'."
  unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SESSION_TOKEN
  local cfg="$REPO_DIR/.aws-backup-config"
  printf '[default]\nregion = %s\ns3 =\n  max_concurrent_requests = %s\n' \
    "$REGION" "$UPLOAD_CONCURRENCY" >"$cfg"
  export AWS_CONFIG_FILE="$cfg" AWS_SHARED_CREDENTIALS_FILE=/dev/null
  AWS_ACCESS_KEY_ID="$(keychain_get access-key-id)"
  AWS_SECRET_ACCESS_KEY="$(keychain_get secret-access-key)"
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
  export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
}

# For restores: prefer the backup key, fall back to the admin profile (e.g. on a
# brand-new Mac where the Keychain is empty but you can `aws login`).
use_restore_credentials() {
  if have_backup_credentials; then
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
