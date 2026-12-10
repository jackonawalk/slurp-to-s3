#!/usr/bin/env bash
# Mirror $HOME to S3 with `aws s3 sync`. Run by launchd every hour, or manually
# via `make backup` (DRYRUN=1 to preview without uploading).
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

load_config
load_state

mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/backup-$(date +%Y-%m-%d).log"
LAST_RUN_FILE="$LOG_DIR/last-run"
LOCK_FILE="$LOG_DIR/backup.lock"

# Interactive runs: show output and log it. launchd runs: just log.
if [[ -t 1 ]]; then exec > >(tee -a "$LOG_FILE") 2>&1; else exec >>"$LOG_FILE" 2>&1; fi
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# One backup at a time. shlock clears stale locks left by dead processes.
if ! shlock -f "$LOCK_FILE" -p $$; then
  log "Another backup is still running (pid $(cat "$LOCK_FILE" 2>/dev/null)); skipping."
  exit 0
fi
trap 'rm -f "$LOCK_FILE"' EXIT

if [[ "$SKIP_ON_BATTERY" == "true" && -z "${DRYRUN:-}" ]] && pmset -g batt | grep -q "Battery Power"; then
  log "On battery power and SKIP_ON_BATTERY=true; skipping."
  exit 0
fi

# Full Disk Access check: without it macOS silently hides Desktop/Documents/etc.
# from background jobs and they would never be backed up.
fda_missing=""
for d in Desktop Documents Downloads; do
  if [[ -d "$HOME/$d" ]] && ! ls "$HOME/$d" >/dev/null 2>&1; then fda_missing="$fda_missing ~/$d"; fi
done
if [[ -n "$fda_missing" ]]; then
  log "WARNING: no permission to read:$fda_missing. Grant Full Disk Access (see README)."
  notify "slurp-to-s3" "Can't read$fda_missing. Grant Full Disk Access (see README)."
fi

use_backup_credentials

excludes=()
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%%#*}"                                   # strip comments
  line="$(printf '%s' "$line" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
  [[ -n "$line" ]] && excludes+=(--exclude "$line")
done <"$EXCLUDES_FILE"

dest="$(remote_root "$BACKUP_NAME")"
args=(s3 sync "$HOME" "$dest" --delete --no-follow-symlinks
      --storage-class INTELLIGENT_TIERING --no-progress)
args+=(${excludes[@]+"${excludes[@]}"})

start=$(date +%s)
if [[ -n "${DRYRUN:-}" ]]; then
  plan_file="$LOG_DIR/dryrun-$(date +%Y%m%d-%H%M%S).txt"
  log "DRY RUN: $HOME -> $dest (nothing will be uploaded or deleted)"
  log "Scanning files; this can take a few minutes for a large home folder..."
  set +e; aws "${args[@]}" --dryrun >"$plan_file" 2>&1; rc=$?; set -e
  uploads=$(grep -c '^(dryrun) upload:' "$plan_file" || true)
  deletes=$(grep -c '^(dryrun) delete:' "$plan_file" || true)
  log "Would upload $uploads file(s) and delete $deletes remote file(s). Full list: $plan_file"
  echo "Files to upload, by folder (top 25):"
  grep '^(dryrun) upload:' "$plan_file" \
    | sed -E "s#.* to ${dest//./\\.}/##" \
    | awk -F/ '{ if (NF<=2) k=$1; else if ($1=="Library") k=$1"/"$2"/"$3; else k=$1"/"$2; c[k]++ } END { for (k in c) printf "%8d  %s\n", c[k], k }' \
    | sort -rn | head -25
  grep -v '^(dryrun) ' "$plan_file" | head -20 || true
  exit 0
fi

log "Backup started: $HOME -> $dest"
set +e
aws "${args[@]}" --only-show-errors
rc=$?
set -e
secs=$(( $(date +%s) - start ))
duration="$((secs / 3600))h$(( (secs % 3600) / 60 ))m$((secs % 60))s"

case $rc in
  0) status="ok";      log "Backup finished in $duration." ;;
  2) status="partial"; log "Backup finished in $duration; some files were skipped (see warnings above)." ;;
  *) status="failed";  log "Backup FAILED after $duration (exit $rc)."
     notify "slurp-to-s3 backup failed" "Exit $rc. See $LOG_FILE" ;;
esac
printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$status" "$rc" "$duration" >"$LAST_RUN_FILE"

# Keep 30 days of logs.
find "$LOG_DIR" \( -name 'backup-*.log' -o -name 'dryrun-*.txt' \) -mtime +30 -delete 2>/dev/null || true

[[ "$status" == "failed" ]] && exit "$rc"
exit 0
