#!/usr/bin/env bash
# Sends this Mac's recent Slurp log to Slurp support and prints a reference
# to quote. Run by the Slurp app's "Send Log to Slurp Support…", after the
# person confirms. Slurp account mode only.
#
# What is sent: the last 3 days of backup logs (these include the names of
# files that were backed up or couldn't be), the backup status and the last
# 50 runs, and the versions of macOS, the AWS CLI and this script. Anything
# shaped like a credential is removed first. At most the newest 1 MB is sent.
#
# Prints the reference (for example SLP-7K3QXM) on stdout; errors go to stderr.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

account_mode || die "This Mac isn't connected to a Slurp account."
load_config
load_state

MAX_BYTES=1000000
token="$(keychain_get computer-token)" || die "This Mac's Slurp token isn't in the Keychain. Reconnect it from the Slurp menu."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

{
  echo "==== Slurp support log, $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  echo "macOS $(sw_vers -productVersion 2>/dev/null) ($(uname -m)) | $(aws --version 2>&1 | cut -d' ' -f1) | CLI $(cli_version)"
  echo "Folder: $BACKUP_NAME | Bucket: $BUCKET | Region: $REGION"
  echo
  echo "==== status.json"
  cat "$STATUS_FILE" 2>/dev/null || echo "(none)"
  echo
  echo "==== Last 50 runs (time, status, mode, files uploaded, duration)"
  tail -n 50 "$STATE_DIR/$BACKUP_NAME.history" 2>/dev/null || echo "(none)"
  echo
  for day in 2 1 0; do
    log_file="$LOG_DIR/backup-$(date -v-"${day}"d +%Y-%m-%d).log"
    if [[ -f "$log_file" ]]; then
      echo "==== $(basename "$log_file")"
      cat "$log_file"
      echo
    fi
  done
} | redact_credentials >"$work/full.log"

# Keep the newest part when it's too big: that's where the problem usually is.
if (( $(wc -c <"$work/full.log") > MAX_BYTES )); then
  { echo "==== (older lines left out: the log was over 1 MB)"; tail -c "$MAX_BYTES" "$work/full.log" | tail -n +2; } >"$work/send.log"
else
  mv "$work/full.log" "$work/send.log"
fi

# JSON for the request: the log as one string. perl does the escaping, as the
# log can hold any characters; invalid UTF-8 is replaced.
CLI_VERSION="$(cli_version)" /usr/bin/perl -CS -0777 -ne '
  s/\\/\\\\/g; s/"/\\"/g; s/\n/\\n/g; s/\r/\\r/g; s/\t/\\t/g; s/([\x00-\x1f])/sprintf("\\u%04x", ord($1))/ge;
  print "{\"cli_version\":\"$ENV{CLI_VERSION}\",\"log\":\"$_\"}";
' < <(iconv -c -f UTF-8 -t UTF-8 "$work/send.log") >"$work/body.json" 2>/dev/null \
  || die "Couldn't prepare the log for sending."

# The token goes to curl on stdin, so it never appears in a process's arguments.
code="$(printf 'Authorization: Bearer %s\n' "$token" \
  | curl -sS --max-time 60 -o "$work/response.json" -w '%{http_code}' -X POST -H @- \
      -H 'Content-Type: application/json' -H 'Accept: application/json' \
      --data-binary "@$work/body.json" "$ACCOUNT_API_URL/api/computer/support-logs")" \
  || die "Couldn't reach Slurp. Check your connection and try again."

case "$code" in
  201) ;;
  401|403) die "Slurp no longer recognises this Mac. Reconnect it from the Slurp menu." ;;
  429) die "You've sent a few logs recently. Try again in an hour." ;;
  *)   die "Slurp couldn't take the log (HTTP $code)." ;;
esac

reference="$(sed -nE 's/.*"reference"[[:space:]]*:[[:space:]]*"(SLP-[A-Z0-9]+)".*/\1/p' "$work/response.json")"
[[ -n "$reference" ]] || die "Slurp took the log but didn't return a reference."
printf '%s\n' "$reference"
