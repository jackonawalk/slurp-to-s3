#!/usr/bin/env bash
# Download Amazon's AWS CLI for this user only: no installer, no admin password.
#
#   scripts/install-aws-cli.sh [folder]
#
# Installs one pinned version into <folder>/<version> and points <folder>/current
# at it (default folder: ~/Library/Application Support/Slurp/aws-cli). The
# package must match the pinned checksum and carry Amazon's Developer ID
# Installer signature, notarized by Apple. Then run backups with
# SLURP_AWS_CLI=<folder>/current/aws. The Slurp app does all of this itself.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

AWS_CLI_VERSION="2.34.32"
AWS_CLI_SHA256="36b3662fbac78ad9e036c47caa3cc47dd77f0358801a1f5f12bbd06b82d65163"
AWS_CLI_SIGNER="Developer ID Installer: AMZN Mobile LLC (94KV3E626L)"
AWS_CLI_URL="https://awscli.amazonaws.com/AWSCLIV2-$AWS_CLI_VERSION.pkg"

require_macos
dest="${1:-$HOME/Library/Application Support/Slurp/aws-cli}"
target="$dest/$AWS_CLI_VERSION"
reports_version() {
  local v
  [[ -x "$1/aws" ]] && v="$("$1/aws" --version 2>/dev/null)" && [[ "$v" == "aws-cli/$AWS_CLI_VERSION "* ]]
}

mkdir -p "$dest"
if ! reports_version "$target"; then
  work="$(mktemp -d "$dest/.download.XXXXXX")"
  cleanup() { local rc=$?; rm -rf "$work"; exit "$rc"; }
  trap cleanup EXIT
  info "Downloading AWS CLI ${AWS_CLI_VERSION}…"
  curl -fsSL --retry 3 --max-time 900 -o "$work/AWSCLIV2.pkg" "$AWS_CLI_URL" \
    || die "Couldn't download the AWS CLI from $AWS_CLI_URL."
  [[ "$(shasum -a 256 "$work/AWSCLIV2.pkg" | cut -d' ' -f1)" == "$AWS_CLI_SHA256" ]] \
    || die "The AWS CLI download doesn't match its expected checksum, so it wasn't installed."
  signature="$(pkgutil --check-signature "$work/AWSCLIV2.pkg" 2>&1 || true)"
  if ! grep -qF "1. $AWS_CLI_SIGNER" <<<"$signature" \
     || ! grep -q 'Notarization: trusted by the Apple notary service' <<<"$signature"; then
    die "The AWS CLI package isn't signed by Amazon and notarized by Apple, so it wasn't installed."
  fi
  pkgutil --expand-full "$work/AWSCLIV2.pkg" "$work/pkg" >/dev/null || die "Couldn't unpack the AWS CLI package."
  reports_version "$work/pkg/aws-cli.pkg/Payload/aws-cli" || die "The unpacked AWS CLI doesn't run."
  rm -rf "$target"
  mv "$work/pkg/aws-cli.pkg/Payload/aws-cli" "$target"
fi

# Repoint "current" in one step, so a running backup never sees it missing.
ln -sfn "$AWS_CLI_VERSION" "$dest/.current.new"
mv -fh "$dest/.current.new" "$dest/current"
# Older versions are no longer used.
for old in "$dest"/*; do
  name="$(basename "$old")"
  if [[ "$name" != "$AWS_CLI_VERSION" && "$name" != current ]]; then rm -rf "$old"; fi
done
ok "AWS CLI $AWS_CLI_VERSION is ready: $dest/current/aws"
