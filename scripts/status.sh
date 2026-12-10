#!/usr/bin/env bash
# Show whether backups are scheduled, how the last one went, and recent log lines.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

load_config
echo "$(bold "Machine:")  $BACKUP_NAME"
if [[ -f "$STATE_FILE" ]]; then
  load_state
  echo "$(bold "Bucket:")   s3://$BUCKET/$BACKUP_NAME/home"
else
  warn "Not deployed yet (run make deploy)"
fi

if have_backup_credentials; then ok "Backup key present in Keychain ($(keychain_get access-key-id))"
else warn "No backup key in Keychain (run make credentials)"; fi

if launchctl print "gui/$(id -u)/$AGENT_LABEL" >/dev/null 2>&1; then
  state="$(launchctl print "gui/$(id -u)/$AGENT_LABEL" | awk -F' = ' '/^\tstate/ {print $2; exit}')"
  ok "Scheduled every ${BACKUP_INTERVAL_MINUTES} min (agent state: ${state:-unknown})"
else
  warn "Not scheduled (run make install)"
fi

if [[ -f "$LOG_DIR/last-run" ]]; then
  IFS=$'\t' read -r when status rc duration <"$LOG_DIR/last-run"
  case "$status" in
    ok)      ok   "Last backup: $when, took $duration" ;;
    partial) warn "Last backup: $when, took $duration, some files skipped" ;;
    *)       warn "Last backup FAILED: $when (exit $rc)" ;;
  esac
else
  warn "No completed backup yet"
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
