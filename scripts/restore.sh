#!/usr/bin/env bash
# Restore files from the backup. Always restores into a new folder
# (~/Restore/<timestamp>/ by default), never over your existing files.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage() {
  cat <<EOF
Usage:
  restore.sh [options] <path>        Restore a file or folder (latest version)
  restore.sh [options] --at <time> <path>
                                     Restore as it was at <time> (also brings back deleted files)
  restore.sh [options] --versions <file>
                                     List every saved version of a file
  restore.sh [options] --ls [<folder>]
                                     Browse the backup
  restore.sh --machines              List machines in the bucket

<path> is relative to your home folder (e.g. Documents/taxes) or an absolute
path inside it. <time> is local time: "2026-11-30" or "2026-11-30 14:00".

Options:
  --to <dir>          Restore into <dir> instead of ~/Restore/<timestamp>
  --machine <name>    Restore another machine's backup (default: $BACKUP_NAME)
EOF
}

load_config
load_state
if encrypted_mode; then die "This backup is encrypted, and restoring encrypted backups isn't available here yet."; fi

mode=latest; at=""; to=""; machine="$BACKUP_NAME"; target=""
while (( $# )); do
  case "$1" in
    --at) at="${2:?--at needs a time}"; mode='at'; shift 2 ;;
    --to) to="${2:?--to needs a folder}"; shift 2 ;;
    --machine) machine="${2:?--machine needs a name}"; shift 2 ;;
    --versions) mode=versions; shift ;;
    --ls) mode='ls'; shift ;;
    --machines) mode=machines; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) usage; die "Unknown option: $1" ;;
    *) target="$1"; shift ;;
  esac
done

# Normalise the path to a key relative to the home root.
target="${target#"$HOME"/}"; target="${target#./}"; target="${target%/}"
root_uri="$(remote_root "$machine")"
root_key="${root_uri#s3://"$BUCKET"/}"
key="$root_key${target:+/$target}"

use_restore_credentials

case "$mode" in
  machines)
    aws s3 ls "s3://$BUCKET/" ; exit 0 ;;
  ls)
    aws s3 ls "$root_uri/${target:+$target/}" ; exit 0 ;;
esac

[[ -n "$target" ]] || { usage; die "Tell me what to restore, e.g. Documents/notes.txt"; }

# Rows: <type>\t<key>\t<version-id>\t<last-modified>\t<size> for every version
# and delete marker under the prefix. Keys containing tabs are not supported.
list_versions() {
  aws s3api list-object-versions --bucket "$BUCKET" --prefix "$key" \
    --query "Versions[].['V',Key,VersionId,LastModified,Size]" --output text
  aws s3api list-object-versions --bucket "$BUCKET" --prefix "$key" \
    --query "DeleteMarkers[].['D',Key,VersionId,LastModified,'-']" --output text
}
# Only the exact file, or things inside the folder (not "foo" matching "foobar").
filter_target() { awk -F'\t' -v k="$key" 'NF>=4 && ($2==k || index($2, k"/")==1)'; }

if [[ "$mode" == versions ]]; then
  rows="$(list_versions | awk -F'\t' -v k="$key" '$2==k')"
  [[ -n "$rows" ]] || die "No versions found for '$target' (machine: $machine)."
  printf '%-25s  %-8s  %12s  %s\n' "SAVED (UTC)" "TYPE" "BYTES" "VERSION ID"
  printf '%s\n' "$rows" | sort -t $'\t' -k4,4r | awk -F'\t' '{
    printf "%-25s  %-8s  %12s  %s\n", substr($4,1,19), ($1=="V"?"version":"deleted"), $5, $3 }'
  echo
  echo "Restore one of these with:  make restore path=\"$target\" at=\"<YYYY-MM-DD HH:MM>\""
  exit 0
fi

dest_root="${to:-$HOME/Restore/$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$dest_root"

if [[ "$mode" == latest ]]; then
  if aws s3api head-object --bucket "$BUCKET" --key "$key" >/dev/null 2>&1; then
    aws s3 cp --no-progress "s3://$BUCKET/$key" "$dest_root/$target"
  else
    aws s3 cp --no-progress --recursive "s3://$BUCKET/$key/" "$dest_root/$target/"
  fi
  if [[ -z "$(find "$dest_root" -type f -print -quit)" ]]; then
    rmdir "$dest_root" 2>/dev/null || true
    die "Nothing found at '$target'. If it was deleted, use --at with a time before the deletion, or --versions to see its history."
  fi
else
  # Point-in-time: convert local time to UTC and pick, per file, the newest
  # entry at or before that moment. If that entry is a delete marker, the file
  # didn't exist then and is skipped.
  # A minute means the whole minute (":59"); a bare date means the end of that day.
  [[ "$at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && at="$at 23:59"
  epoch="$(date -j -f '%Y-%m-%d %H:%M:%S' "$at:59" +%s 2>/dev/null)" || die "Can't parse time '$at'. Use \"YYYY-MM-DD\" or \"YYYY-MM-DD HH:MM\"."
  at_utc="$(date -u -r "$epoch" +%Y-%m-%dT%H:%M:%S)"
  info "Restoring '$target' as of $at (local) / $at_utc (UTC)"

  picks="$(list_versions | filter_target | awk -F'\t' -v t="$at_utc" '
    substr($4,1,19) <= t {
      if (!($2 in best) || substr($4,1,19) > best[$2]) { best[$2]=substr($4,1,19); typ[$2]=$1; ver[$2]=$3 }
    }
    END { for (k in best) if (typ[k]=="V") printf "%s\t%s\n", k, ver[k] }')"
  [[ -n "$picks" ]] || die "No saved versions of '$target' at or before $at."

  n=0
  while IFS=$'\t' read -r k v; do
    rel="${k#"$root_key"/}"
    out="$dest_root/$rel"
    mkdir -p "$(dirname "$out")"
    aws s3api get-object --bucket "$BUCKET" --key "$k" --version-id "$v" "$out" >/dev/null
    printf '  restored %s\n' "$rel"
    n=$((n + 1))
  done <<<"$picks"
  ok "Restored $n file(s)"
fi

ok "Files are in: $(bold "$dest_root")"
