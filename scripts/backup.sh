#!/usr/bin/env bash
# Back up $HOME to S3. Run by launchd every hour, or manually via `make backup`.
#
# Two modes:
#   quick (most runs)  `find` lists files modified since the last successful run,
#                      skipping excluded folders without walking them. Those files
#                      are cloned (APFS copy-on-write: instant, no extra space)
#                      into a staging folder and uploaded with `aws s3 cp`.
#                      No bucket listing, nearly no CPU.
#   full               `aws s3 sync --delete` of the whole home folder. Runs on
#                      the first backup, every FULL_SYNC_HOURS, when a quick run
#                      finds too many changes, or with FULL=1. Catches deletions
#                      and files that arrive with old modification dates (moved
#                      in, unzipped) that quick runs can't see.
#
# DRYRUN=1 previews a full sync without uploading or deleting anything.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

load_config
load_state

mkdir -p "$LOG_DIR" "$STATE_DIR"
LOG_FILE="$LOG_DIR/backup-$(date +%Y-%m-%d).log"
LAST_RUN_FILE="$STATE_DIR/$BACKUP_NAME.last-run"
LOCK_FILE="$LOG_DIR/backup.lock"
# What to back up. SLURP_SOURCE is for testing only; backups are of $HOME.
SOURCE="${SLURP_SOURCE:-$HOME}"
# State is per machine name, so renaming BACKUP_NAME forces a fresh full sync.
RUN_STAMP="$STATE_DIR/$BACKUP_NAME.run-start"            # touched when this run starts
CHANGE_STAMP="$STATE_DIR/$BACKUP_NAME.last-change-stamp" # mtime = start of last successful run
FULL_STAMP="$STATE_DIR/$BACKUP_NAME.last-full-sync"      # mtime = start of last successful full sync
STAGING="$STATE_DIR/staging"
CHANGED_LIST="$STATE_DIR/changed.list"
QUICK_MAX_FILES=20000                       # more changes than this -> just do a full sync

# Interactive runs: show output and log it. launchd runs: just log.
if [[ -t 1 ]]; then exec > >(tee -a "$LOG_FILE") 2>&1; else exec >>"$LOG_FILE" 2>&1; fi
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

clear_staging() {
  # Only ever delete our own staging folder. It holds clones, so removing it
  # never touches the original files.
  [[ "$STAGING" == "$HOME/Library/Application Support/slurp-to-s3/staging" ]] || die "Refusing to clear unexpected path: $STAGING"
  rm -rf "$STAGING"
}

# One backup at a time. shlock clears stale locks left by dead processes.
if ! shlock -f "$LOCK_FILE" -p $$; then
  log "Another backup is still running (pid $(cat "$LOCK_FILE" 2>/dev/null)); skipping."
  exit 0
fi
trap 'rm -f "$LOCK_FILE"; clear_staging' EXIT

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

# ---- excludes: one list, used both by `find` (quick) and `aws` (full) ----
patterns=()
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%%#*}"                                   # strip comments
  line="$(printf '%s' "$line" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
  [[ -n "$line" ]] && patterns+=("$line")
done <"$EXCLUDES_FILE"
patterns+=("Library/Application Support/slurp-to-s3/*")   # our own state/staging

aws_excludes=()
for p in "${patterns[@]}"; do aws_excludes+=(--exclude "$p"); done

dest="$(remote_root "$BACKUP_NAME")"
common_args=(--no-follow-symlinks --storage-class INTELLIGENT_TIERING --no-progress "${aws_excludes[@]}")

touch "$RUN_STAMP"
start=$(date +%s)

# ---- dry run: preview a full sync ----
if [[ -n "${DRYRUN:-}" ]]; then
  plan_file="$LOG_DIR/dryrun-$(date +%Y%m%d-%H%M%S).txt"
  log "DRY RUN (full sync): $SOURCE -> $dest (nothing will be uploaded or deleted)"
  log "Scanning files; this can take a few minutes for a large home folder..."
  set +e; aws s3 sync "$SOURCE" "$dest" --delete "${common_args[@]}" --dryrun >"$plan_file" 2>&1; set -e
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

# ---- pick a mode ----
mode=quick; why=""
if [[ -n "${FULL:-}" ]]; then mode=full; why="requested"
elif [[ ! -f "$CHANGE_STAMP" || ! -f "$FULL_STAMP" ]]; then mode=full; why="first backup"
elif [[ -n "$(find "$FULL_STAMP" -mmin +$(( FULL_SYNC_HOURS * 60 )))" ]]; then mode=full; why="scheduled every ${FULL_SYNC_HOURS}h"
fi

files_uploaded=""
if [[ "$mode" == quick ]]; then
  # Excludes ending in "/*" are folders: prune them so find never descends.
  # Others are file patterns. find's -path `*` matches across "/", exactly like
  # the AWS CLI's --exclude, so the same patterns mean the same thing.
  prune=(-path "$STATE_DIR"); file_excl=(-false)
  for p in "${patterns[@]}"; do
    if [[ "$p" == *"/*" ]]; then prune+=(-o -path "$SOURCE/${p%/\*}")
    else file_excl+=(-o -path "$SOURCE/$p"); fi
  done

  find "$SOURCE" \( "${prune[@]}" \) -prune -o \
       -type f -newer "$CHANGE_STAMP" ! \( "${file_excl[@]}" \) -print0 \
       >"$CHANGED_LIST" 2>"$STATE_DIR/find-errors.txt" || true
  changed=$(tr -cd '\0' <"$CHANGED_LIST" | wc -c | tr -d ' ')

  if (( changed > QUICK_MAX_FILES )); then
    mode=full; why="$changed changed files (over $QUICK_MAX_FILES)"
  elif (( changed == 0 )); then
    rc=0; files_uploaded=0
    log "Quick backup: no changes."
  else
    log "Quick backup: $changed changed file(s) -> $dest"
    clear_staging; mkdir -p "$STAGING"
    copied=0; failed=0
    while IFS= read -r -d '' f; do
      rel="${f#"$SOURCE"/}"
      [[ "$rel" == */* ]] && { [[ -d "$STAGING/${rel%/*}" ]] || mkdir -p "$STAGING/${rel%/*}"; }
      # -c = APFS clone (instant, shares blocks); fall back to a normal copy.
      if cp -c -p "$f" "$STAGING/$rel" 2>/dev/null || cp -p "$f" "$STAGING/$rel" 2>/dev/null; then
        copied=$((copied + 1))
      else
        failed=$((failed + 1))   # vanished or unreadable; the next full sync retries
      fi
    done <"$CHANGED_LIST"

    set +e
    aws s3 cp "$STAGING" "$dest" --recursive "${common_args[@]}" --only-show-errors
    rc=$?
    set -e
    clear_staging
    files_uploaded=$copied
    if (( failed > 0 )); then
      log "$failed file(s) changed but couldn't be read; the next full sync will retry them."
      (( rc == 0 )) && rc=2
    fi
  fi
fi

if [[ "$mode" == full ]]; then
  log "Full sync ($why): $SOURCE -> $dest"
  set +e
  aws s3 sync "$SOURCE" "$dest" --delete "${common_args[@]}" --only-show-errors
  rc=$?
  set -e
fi

secs=$(( $(date +%s) - start ))
duration="$((secs / 3600))h$(( (secs % 3600) / 60 ))m$((secs % 60))s"
label="$mode${files_uploaded:+, $files_uploaded file(s)}"

case $rc in
  0) status="ok";      log "Backup ($label) finished in $duration." ;;
  2) status="partial"; log "Backup ($label) finished in $duration; some files were skipped (see above)." ;;
  *) status="failed";  log "Backup ($label) FAILED after $duration (exit $rc)."
     notify "slurp-to-s3 backup failed" "Exit $rc. See $LOG_FILE" ;;
esac

# Advance the change stamp only after success, to this run's START time, so
# anything modified while the run was in progress is picked up next time.
if [[ "$status" != "failed" ]]; then
  touch -r "$RUN_STAMP" "$CHANGE_STAMP"
  [[ "$mode" == full ]] && touch -r "$RUN_STAMP" "$FULL_STAMP"
fi
printf '%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$status" "$rc" "$duration" "$mode" >"$LAST_RUN_FILE"

# Keep 30 days of logs.
find "$LOG_DIR" \( -name 'backup-*.log' -o -name 'dryrun-*.txt' \) -mtime +30 -delete 2>/dev/null || true

[[ "$status" == "failed" ]] && exit "$rc"
exit 0
