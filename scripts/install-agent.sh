#!/usr/bin/env bash
# Install (or reinstall) the launchd agent that runs backup.sh on a schedule.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_macos
require_aws_cli
load_config
load_state
if account_mode; then
  have_backup_credentials || die "This Mac isn't connected to a Slurp account. Choose 'Connect to Slurp' in the Slurp menu."
else
  have_backup_credentials || die "No backup credentials in Keychain yet. Run 'make credentials' first."
fi

mkdir -p "$LOG_DIR" "$STATE_DIR" "$(dirname "$AGENT_PLIST")"

# ---- build the launcher (the one program that gets Full Disk Access) ----
# macOS ties the Full Disk Access grant to this exact binary, so rebuild only
# when its source or the script path changes; otherwise the grant would be lost.
build_id="$(shasum -a 256 <"$LAUNCHER_SRC" | cut -d" " -f1) $REPO_DIR/scripts/backup.sh"
if [[ ! -x "$LAUNCHER_BIN" || "$(cat "$LAUNCHER_BIN.build-id" 2>/dev/null)" != "$build_id" ]]; then
  xcode-select -p >/dev/null 2>&1 || die "Xcode Command Line Tools are needed to build the launcher. Install them with: xcode-select --install"
  had_launcher=""; [[ -e "$LAUNCHER_BIN" ]] && had_launcher=1
  cc -Wall -Wextra -Werror -O2 -DSCRIPT_PATH="\"$REPO_DIR/scripts/backup.sh\"" \
     -o "$LAUNCHER_BIN" "$LAUNCHER_SRC" || die "Failed to build the launcher."
  codesign --force --sign - --identifier com.slurp-to-s3.backup "$LAUNCHER_BIN" 2>/dev/null \
    || die "Failed to sign the launcher."
  printf '%s\n' "$build_id" >"$LAUNCHER_BIN.build-id"
  ok "Built launcher: $LAUNCHER_BIN"
  if [[ -n "$had_launcher" ]]; then
    warn "The launcher was rebuilt, so macOS needs Full Disk Access granted again: remove the old 'slurp-to-s3-backup' entry and add it back (steps below)."
  fi
fi

build_stage_helper

aws_dir="$(dirname "$(command -v aws)")"
path="$aws_dir:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
interval=$(( BACKUP_INTERVAL_MINUTES * 60 ))

sed -e "s|__LABEL__|$AGENT_LABEL|g" \
    -e "s|__LAUNCHER__|$LAUNCHER_BIN|g" \
    -e "s|__INTERVAL_SECONDS__|$interval|g" \
    -e "s|__PATH__|$path|g" \
    -e "s|__LOG_DIR__|$LOG_DIR|g" \
    "$REPO_DIR/launchd/slurp-to-s3.plist.tmpl" >"$AGENT_PLIST"
plutil -lint "$AGENT_PLIST" >/dev/null || die "Generated plist is invalid: $AGENT_PLIST"

launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENT_PLIST"
ok "Installed launchd agent $(bold "$AGENT_LABEL"): runs every $BACKUP_INTERVAL_MINUTES min"
ok "Logs: $LOG_DIR"
if remove_old_menubar; then
  ok "Removed the old menu bar item. The menu bar now comes with the Slurp app."
fi

cat <<EOF

$(bold "One manual step: grant Full Disk Access")
macOS blocks background jobs from reading Desktop, Documents, Downloads, Mail,
Messages and Photos unless you allow it. Apple doesn't let this be scripted.

  1. System Settings → Privacy & Security → Full Disk Access
  2. Click +, press Cmd+Shift+G, paste the path below, click Open:
       $LAUNCHER_BIN
     (or drag "slurp-to-s3-backup" from the Finder window into the list)
  3. Make sure the toggle next to "slurp-to-s3-backup" is on

Only this one small program gets the access, not bash or your terminal.

Check it worked any time with: make status

$(bold "For a complete backup of iCloud Drive and Photos")
Cloud data is only backed up if its contents are on this Mac:
  • iCloud Drive: System Settings → your name → iCloud → Drive → turn OFF "Optimize Mac Storage"
  • Photos: Photos → Settings → iCloud → "Download Originals to this Mac"
See README → "Cloud data" for details.
EOF

if [[ -t 0 ]] && confirm "Open the Full Disk Access settings now?" y; then
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
  open -R "$LAUNCHER_BIN"   # reveal the launcher in Finder, ready to drag in
fi

if [[ -t 0 ]] && confirm "Start the first backup now in the background? (the first upload can take hours)" n; then
  launchctl kickstart "gui/$(id -u)/$AGENT_LABEL"
  ok "Started. Follow along with: tail -f \"$LOG_DIR/backup-$(date +%Y-%m-%d).log\""
fi
