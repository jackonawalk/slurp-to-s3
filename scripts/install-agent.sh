#!/usr/bin/env bash
# Install (or reinstall) the launchd agent that runs backup.sh on a schedule.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_macos
require_aws_cli
load_config
load_state
have_backup_credentials || die "No backup credentials in Keychain yet. Run 'make credentials' first."

mkdir -p "$LOG_DIR" "$(dirname "$AGENT_PLIST")"

aws_dir="$(dirname "$(command -v aws)")"
path="$aws_dir:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
interval=$(( BACKUP_INTERVAL_MINUTES * 60 ))

sed -e "s|__LABEL__|$AGENT_LABEL|g" \
    -e "s|__BACKUP_SCRIPT__|$REPO_DIR/scripts/backup.sh|g" \
    -e "s|__INTERVAL_SECONDS__|$interval|g" \
    -e "s|__PATH__|$path|g" \
    -e "s|__LOG_DIR__|$LOG_DIR|g" \
    "$REPO_DIR/launchd/slurp-to-s3.plist.tmpl" >"$AGENT_PLIST"
plutil -lint "$AGENT_PLIST" >/dev/null || die "Generated plist is invalid: $AGENT_PLIST"

launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENT_PLIST"
ok "Installed launchd agent $(bold "$AGENT_LABEL"): runs every $BACKUP_INTERVAL_MINUTES min"
ok "Logs: $LOG_DIR"

cat <<EOF

$(bold "One manual step: grant Full Disk Access")
macOS blocks background jobs from reading Desktop, Documents, Downloads, Mail,
Messages and Photos unless you allow it. Apple doesn't let this be scripted.

  1. System Settings → Privacy & Security → Full Disk Access
  2. Click +, press Cmd+Shift+G, enter $(bold /bin/bash), click Open
  3. Make sure the toggle next to "bash" is on

Check it worked any time with: make status

$(bold "For a complete backup of iCloud Drive and Photos")
Cloud data is only backed up if its contents are on this Mac:
  • iCloud Drive: System Settings → your name → iCloud → Drive → turn OFF "Optimize Mac Storage"
  • Photos: Photos → Settings → iCloud → "Download Originals to this Mac"
See README → "Cloud data" for details.
EOF

if [[ -t 0 ]] && confirm "Open the Full Disk Access settings now?" y; then
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
fi

if [[ -t 0 ]] && confirm "Start the first backup now in the background? (the first upload can take hours)" n; then
  launchctl kickstart "gui/$(id -u)/$AGENT_LABEL"
  ok "Started. Follow along with: tail -f \"$LOG_DIR/backup-$(date +%Y-%m-%d).log\""
fi
