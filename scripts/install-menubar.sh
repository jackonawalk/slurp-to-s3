#!/usr/bin/env bash
# Build the menu bar item and start it now and at every login.
# Safe to run while a backup is in progress: it doesn't touch the backup agent.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_macos
xcode-select -p >/dev/null 2>&1 || die "Xcode Command Line Tools are needed to build the menu bar item. Install them with: xcode-select --install"
mkdir -p "$LOG_DIR" "$STATE_DIR" "$(dirname "$MENU_PLIST")"

swiftc -O -o "$MENU_BIN.new" "$MENU_SRC" || die "Failed to build the menu bar item."
codesign --force --sign - --identifier "$MENU_LABEL" "$MENU_BIN.new" 2>/dev/null || die "Failed to sign the menu bar item."
mv -f "$MENU_BIN.new" "$MENU_BIN"

sed -e "s|__LABEL__|$MENU_LABEL|g" \
    -e "s|__MENU__|$MENU_BIN|g" \
    -e "s|__LOG_DIR__|$LOG_DIR|g" \
    "$REPO_DIR/launchd/slurp-to-s3-menu.plist.tmpl" >"$MENU_PLIST"
plutil -lint "$MENU_PLIST" >/dev/null || die "Generated plist is invalid: $MENU_PLIST"

launchctl bootout "gui/$(id -u)/$MENU_LABEL" 2>/dev/null || true
# bootout returns before the old copy is fully unloaded; wait up to 5 s for it.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  launchctl print "gui/$(id -u)/$MENU_LABEL" >/dev/null 2>&1 || break
  sleep 0.5
done
launchctl bootstrap "gui/$(id -u)" "$MENU_PLIST"
ok "Menu bar item running (look for the circle icon, top right). It starts at every login."
