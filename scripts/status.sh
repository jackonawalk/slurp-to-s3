#!/usr/bin/env bash
# Show whether backups are scheduled, how the last one went, and recent log lines.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

load_config
echo "$(bold "Machine:")  $BACKUP_NAME"
if account_mode; then
  load_state
  echo "$(bold "Bucket:")   $(remote_root "$BACKUP_NAME") (encrypted)"
  if keychain_get encryption-password >/dev/null; then ok "Encryption key present in Keychain"
  else warn "No encryption key in the Keychain (open Slurp to finish setting it up)"; fi
  if have_backup_credentials; then ok "Connected to a Slurp account ($ACCOUNT_API_URL)"
  else warn "Slurp account set up, but this Mac's token isn't in the Keychain (reconnect from the Slurp menu)"; fi
else
  if [[ -f "$STATE_FILE" ]]; then
    load_state
    echo "$(bold "Bucket:")   s3://$BUCKET/$BACKUP_NAME/home"
  else
    warn "Not deployed yet (run make deploy)"
  fi

  if have_backup_credentials; then ok "Backup key present in Keychain ($(keychain_get access-key-id))"
  else warn "No backup key in Keychain (run make credentials)"; fi
fi

if launchctl print "gui/$(id -u)/$AGENT_LABEL" >/dev/null 2>&1; then
  state="$(launchctl print "gui/$(id -u)/$AGENT_LABEL" | awk -F' = ' '/^\tstate/ {print $2; exit}')"
  ok "Scheduled every ${BACKUP_INTERVAL_MINUTES} min (agent state: ${state:-unknown})"
else
  warn "Not scheduled (run make install)"
fi

last_run="$STATE_DIR/$BACKUP_NAME.last-run"
if [[ -f "$last_run" ]]; then
  IFS=$'\t' read -r when status rc duration mode <"$last_run"
  case "$status" in
    ok)      ok   "Last backup: $when ($mode), took $duration" ;;
    partial) warn "Last backup: $when ($mode), took $duration, some files skipped" ;;
    *)       warn "Last backup FAILED: $when ($mode, exit $rc)" ;;
  esac
else
  warn "No completed backup yet"
fi
full_stamp="$STATE_DIR/$BACKUP_NAME.last-full-sync"
if [[ -f "$full_stamp" ]]; then
  ok "Last full sync: $(date -r "$(stat -f %m "$full_stamp")" '+%Y-%m-%d %H:%M') (every ${FULL_SYNC_HOURS}h; quick runs in between)"
else
  warn "No full sync yet; the next backup will be a full sync"
fi

# Logs are named backup-YYYY-MM-DD.log, so the last one in sort order is newest.
latest_log="$(find "$LOG_DIR" -name 'backup-*.log' 2>/dev/null | sort | tail -1)"
if [[ -n "$latest_log" ]]; then
  if grep -q "WARNING: no permission" "$latest_log"; then
    warn "Full Disk Access is missing; see README → Full Disk Access"
  fi
  echo; echo "$(bold "Recent log") ($latest_log):"
  tail -n 15 "$latest_log"
fi
