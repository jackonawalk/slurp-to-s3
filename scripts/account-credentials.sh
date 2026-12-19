#!/usr/bin/env bash
# Prints short-lived AWS credentials for this Mac, in the AWS CLI's
# `credential_process` format. Used in Slurp account mode (see lib.sh): the AWS
# CLI runs this whenever it needs credentials.
#
# The credentials come from the Slurp service, which checks this Mac's token.
# They last an hour and only reach this Mac's folder. They are kept in the
# Keychain until shortly before they expire, so a backup that runs `aws` many
# times asks the service about once an hour.
#
# Only the credentials go to stdout; anything else goes to stderr.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

account_mode || die "This Mac isn't connected to a Slurp account."
load_account
KEYCHAIN_SERVICE="$ACCOUNT_KEYCHAIN_SERVICE"
REFRESH_BEFORE=600   # seconds before expiry at which fresh credentials are fetched

# Seconds until the credentials in $1 expire (negative or 0 if unreadable).
seconds_left() {
  local expires epoch
  expires="$(printf '%s' "$1" | sed -nE 's/.*"Expiration"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p')"
  epoch="$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$expires" +%s 2>/dev/null)" || { echo 0; return; }
  echo $(( epoch - $(date +%s) ))
}

cached="$(keychain_get aws-credentials | base64 -d 2>/dev/null || true)"
if [[ -n "$cached" ]] && (( $(seconds_left "$cached") > REFRESH_BEFORE )); then
  printf '%s\n' "$cached"
  exit 0
fi

token="$(keychain_get computer-token)" || die "This Mac's Slurp token isn't in the Keychain. Reconnect it from the Slurp menu."

# The token goes to curl on stdin, so it never appears in a process's arguments.
# A bucket that is still being set up answers 409; wait for it. curl itself
# retries a dropped network or a server error (say, during a deploy).
body_file="$(mktemp)"
trap 'rm -f "$body_file"' EXIT
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  code="$(printf 'Authorization: Bearer %s\n' "$token" \
    | curl -sS --max-time 30 --retry 3 --retry-all-errors --retry-delay 5 -o "$body_file" -w '%{http_code}' -X POST \
        -H @- -H 'Accept: application/json' "$ACCOUNT_API_URL/api/computer/credentials")" \
    || { report_event error credentials.failed "Couldn't reach the Slurp service for credentials." http_status=0
         die "Couldn't reach $ACCOUNT_API_URL."; }
  case "$code" in
    200) break ;;
    409) if (( attempt == 10 )); then
           report_event error credentials.failed "Storage still not ready after waiting." http_status=409
           die "Your Slurp storage is still being set up. Try again in a few minutes."
         fi
         sleep 30 ;;
    # A computer that was removed can't report (its token is gone), so 401/403 aren't queued.
    401|403) die "Slurp no longer recognises this Mac. Reconnect it from the Slurp menu." ;;
    429) report_event warning credentials.failed "Credential requests were rate limited." http_status=429
         die "Too many credential requests. Try again in a minute." ;;
    *)   report_event error credentials.failed "The Slurp service refused to give credentials." http_status="$code"
         die "Slurp returned HTTP $code when asked for credentials." ;;
  esac
done

credentials="$(tr -d '\n' <"$body_file")"
(( $(seconds_left "$credentials") > 0 )) || die "Slurp returned credentials this script couldn't read."
# Base64 keeps the JSON's quotes and spaces away from `security -i`.
# The Keychain copy only saves requests, so a failed save (a locked Keychain, say)
# doesn't stop the backup. The subshell keeps keychain_put's `die` from exiting here.
( keychain_put aws-credentials "$(printf '%s' "$credentials" | base64 | tr -d '\n')" ) \
  || report_event warning credentials.not_cached "Couldn't save credentials in the Keychain."
printf '%s\n' "$credentials"
