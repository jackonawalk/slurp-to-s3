#!/usr/bin/env bash
# Stop scheduled backups. Leaves the bucket, your backups, and the Keychain key alone.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

if launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null; then
  ok "Stopped $AGENT_LABEL"
else
  warn "Agent was not loaded"
fi
rm -f "$AGENT_PLIST"
ok "Removed $AGENT_PLIST"
launchctl bootout "gui/$(id -u)/$MENU_LABEL" 2>/dev/null || true
rm -f "$MENU_PLIST"
ok "Removed the menu bar item"
echo "Backups in S3 and the Keychain key are untouched. To remove the key: make forget-credentials"
echo "You can also remove 'slurp-to-s3-backup' from System Settings → Privacy & Security → Full Disk Access."
