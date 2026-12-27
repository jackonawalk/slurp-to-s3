#!/usr/bin/env bash
# Download rclone for this user only: no installer, no admin password.
#
#   scripts/install-rclone.sh [folder]
#
# rclone encrypts and uploads backups in Slurp account mode. This installs one
# pinned version into <folder>/<version> and points <folder>/current at it
# (default folder: ~/Library/Application Support/Slurp/rclone). The download
# must match the pinned checksum. Then run backups with
# SLURP_RCLONE=<folder>/current/rclone. The Slurp app does all of this itself.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

RCLONE_VERSION="1.76.1"
case "$(uname -m)" in
  arm64)  RCLONE_ARCH="arm64"; RCLONE_SHA256="f8a11796fca19cf93e8f2ea9975c63ce976b48975af3f3ccf734441479eac292" ;;
  x86_64) RCLONE_ARCH="amd64"; RCLONE_SHA256="e87e6578a46f1f4fc6c47f06cc998b738c6ef4499ead8409f1a85fef63386213" ;;
  *) die "rclone isn't available for this kind of Mac ($(uname -m))." ;;
esac
RCLONE_NAME="rclone-v$RCLONE_VERSION-osx-$RCLONE_ARCH"
RCLONE_URL="https://downloads.rclone.org/v$RCLONE_VERSION/$RCLONE_NAME.zip"

require_macos
dest="${1:-$HOME/Library/Application Support/Slurp/rclone}"
target="$dest/$RCLONE_VERSION"
reports_version() {
  local v
  [[ -x "$1/rclone" ]] && v="$("$1/rclone" version 2>/dev/null | head -n 1)" && [[ "$v" == "rclone v$RCLONE_VERSION" ]]
}

mkdir -p "$dest"
if ! reports_version "$target"; then
  work="$(mktemp -d "$dest/.download.XXXXXX")"
  cleanup() { local rc=$?; rm -rf "$work"; exit "$rc"; }
  trap cleanup EXIT
  info "Downloading rclone ${RCLONE_VERSION}…"
  curl -fsSL --retry 3 --max-time 900 -o "$work/rclone.zip" "$RCLONE_URL" \
    || die "Couldn't download rclone from $RCLONE_URL."
  [[ "$(shasum -a 256 "$work/rclone.zip" | cut -d' ' -f1)" == "$RCLONE_SHA256" ]] \
    || die "The rclone download doesn't match its expected checksum, so it wasn't installed."
  unzip -q "$work/rclone.zip" -d "$work" || die "Couldn't unpack rclone."
  reports_version "$work/$RCLONE_NAME" || die "The unpacked rclone doesn't run."
  rm -rf "$target"
  mkdir -p "$target"
  mv "$work/$RCLONE_NAME/rclone" "$target/rclone"
fi

# Repoint "current" in one step, so a running backup never sees it missing.
ln -sfn "$RCLONE_VERSION" "$dest/.current.new"
mv -fh "$dest/.current.new" "$dest/current"
# Older versions are no longer used.
for old in "$dest"/*; do
  name="$(basename "$old")"
  if [[ "$name" != "$RCLONE_VERSION" && "$name" != current ]]; then rm -rf "$old"; fi
done
ok "rclone $RCLONE_VERSION is ready: $dest/current/rclone"
