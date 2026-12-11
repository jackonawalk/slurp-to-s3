#!/usr/bin/env bash
# Back up $HOME to S3. Run by launchd every hour, or manually via `make backup`.
#
# `find` decides WHAT is backed up (it skips excluded folders without walking
# them); the AWS CLI does the uploading.
#   quick (most runs)  files modified since the last successful run are cloned
#                      (APFS copy-on-write: instant, no extra space) into a
#                      staging folder and uploaded with `aws s3 cp`.
#                      No bucket listing, nearly no CPU.
#   full               every file find lists is symlinked into the staging
#                      folder and `aws s3 sync` uploads whatever the bucket is
#                      missing or has an older copy of. Runs on the first
#                      backup, every FULL_SYNC_HOURS, when a quick run finds too
#                      many changes, or with FULL=1. Catches files that arrive
#                      with old modification dates (moved in, unzipped).
# Nothing is ever deleted from S3: a file removed from this Mac stays there.
#
# Environment switches:
#   DRYRUN=1        preview a full sync without uploading anything
#   FULL=1          force a full sync
#   SLURP_DEBUG=1   trace every command into the log (SLURP_DEBUG=2 adds the
#                   AWS CLI's own --debug output; very verbose)
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

# ---- logging first, so even config errors end up in the log ----
mkdir -p "$LOG_DIR" "$STATE_DIR"
LOG_FILE="$LOG_DIR/backup-$(date +%Y-%m-%d).log"
if [[ -t 1 ]]; then launched_by=terminal; else launched_by=launchd; fi
# Interactive runs: show output and log it. launchd runs: just log.
if [[ -t 1 ]]; then exec > >(tee -a "$LOG_FILE") 2>&1; else exec >>"$LOG_FILE" 2>&1; fi
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# Any command that fails unexpectedly is logged with its line number before
# `set -e` stops the script; the EXIT trap below then records the abort.
set -E
trap 'log "ERROR: line $LINENO: \`$BASH_COMMAND\` exited $?"' ERR

if [[ "${SLURP_DEBUG:-0}" != 0 ]]; then
  PS4='+ ${BASH_SOURCE##*/}:${LINENO}: '
  set -x
fi

load_config
load_state

LAST_RUN_FILE="$STATE_DIR/$BACKUP_NAME.last-run"
LOCK_FILE="$LOG_DIR/backup.lock"
# What to back up. SLURP_SOURCE is for testing only; backups are of $HOME.
SOURCE="${SLURP_SOURCE:-$HOME}"
# State is per machine name, so renaming BACKUP_NAME forces a fresh full sync.
RUN_STAMP="$STATE_DIR/$BACKUP_NAME.run-start"            # touched when this run starts
CHANGE_STAMP="$STATE_DIR/$BACKUP_NAME.last-change-stamp" # mtime = start of last successful run
FULL_STAMP="$STATE_DIR/$BACKUP_NAME.last-full-sync"      # mtime = start of last successful full sync
CHANGED_TXT="$STATE_DIR/$BACKUP_NAME.last-changed.txt"   # readable list from the latest quick run
FIND_ERRORS="$STATE_DIR/$BACKUP_NAME.find-errors.txt"    # paths find couldn't read, latest quick run
STAGING="$STATE_DIR/staging"
CHANGED_LIST="$STATE_DIR/changed.list"
QUICK_MAX_FILES=20000                       # more changes than this -> just do a full sync
HISTORY_FILE="$STATE_DIR/$BACKUP_NAME.history"          # one line per run, for the menu bar
FULL_INFO="$STATE_DIR/$BACKUP_NAME.last-full-info"      # "<epoch> <files listed> <cloud-only>"
UPLOAD_COUNT="$STATE_DIR/upload-count"                  # files uploaded by the latest aws call

clear_staging() {
  # Only ever delete our own staging folder. It holds clones or symlinks, so
  # removing it never touches the original files (rm does not follow links).
  [[ "$STAGING" == "$STATE_DIR/staging" && "$STATE_DIR" == */slurp-to-s3* ]] || die "Refusing to clear unexpected path: $STAGING"
  rm -rf "$STAGING"
}

# ---- status for the menu bar app (menubar/SlurpMenu.swift) ----
# status.json holds the current phase plus recent runs. Only numbers and fixed
# words go in it (no file names), so no JSON escaping is needed.
status_tail() {
  local recent="" t st m f d c full="null"
  if [[ -f "$HISTORY_FILE" ]]; then
    while IFS=$'\t' read -r t st m f d; do
      recent+="${recent:+,}{\"time\":$t,\"status\":\"$st\",\"mode\":\"$m\",\"files\":${f:-0},\"duration\":\"$d\"}"
    done < <(tail -n 8 "$HISTORY_FILE" | tail -r)
  fi
  if [[ -f "$FULL_INFO" ]] && read -r t f c <"$FULL_INFO"; then
    full="{\"time\":$t,\"files\":$f,\"cloud_only\":$c}"
  fi
  printf '"recent":[%s],"last_full":%s' "$recent" "$full"
}
status_head() {
  printf '"pid":%d,"started":%d,"mode":"%s","files_total":%d' $$ "${start:-0}" "${mode:-}" "${listed:-0}"
}
write_status() {   # $1 = JSON fields describing the current phase
  { printf '{%s,%s,' "$(status_head)" "$1"; status_tail; printf '}\n'; } >"$STATUS_FILE.tmp" \
    && mv -f "$STATUS_FILE.tmp" "$STATUS_FILE"
}
record_run() {     # $1 status, $2 mode, $3 files uploaded, $4 duration
  printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" "${3:-0}" "$4" >>"$HISTORY_FILE"
  if (( $(wc -l <"$HISTORY_FILE") > 200 )); then
    tail -n 200 "$HISTORY_FILE" >"$HISTORY_FILE.tmp" && mv -f "$HISTORY_FILE.tmp" "$HISTORY_FILE"
  fi
}

# Read the AWS CLI's output as it uploads. Errors and warnings pass through to
# the log; per-file "upload:" lines are only counted (a first backup would add
# hundreds of thousands of lines); "Completed ..." progress lines refresh
# status.json at most every 2 seconds. Writes the upload count to $UPLOAD_COUNT.
track_upload() {
  awk -v status="$STATUS_FILE" -v head="$(status_head)" -v tail="$(status_tail)" -v countfile="$UPLOAD_COUNT" '
    function bytes(s,   n, u) {
      n = s + 0; u = s; sub(/^[0-9.]+ */, "", u)
      if (u ~ /^KiB/) n *= 1024; else if (u ~ /^MiB/) n *= 1048576
      else if (u ~ /^GiB/) n *= 1073741824; else if (u ~ /^TiB/) n *= 1099511627776
      return n
    }
    function now() { srand(); return srand() }   # this awk has no systime()
    function write(force,   t, tmp) {
      t = now(); if (!force && t - last < 2) return; last = t
      tmp = status ".tmp"
      printf "{%s,\"phase\":\"uploading\",\"files_uploaded\":%d,\"bytes_done\":%.0f,\"bytes_total\":%.0f,\"total_estimated\":%s,\"speed\":\"%s\",\"files_left\":%d,\"files_left_estimated\":%s,%s}\n", \
        head, up, done, total, (est ? "true" : "false"), speed, left, (lest ? "true" : "false"), tail > tmp
      close(tmp); system("mv -f \"" tmp "\" \"" status "\"")
    }
    BEGIN { RS = "[\r\n]"; last = 0 }
    /^Completed / {   # Completed 1.2 GiB/~9.5 GiB (8.1 MiB/s) with ~1234 file(s) remaining
      l = substr($0, 11); i = index(l, "/"); done = bytes(substr(l, 1, i - 1)); l = substr(l, i + 1)
      i = index(l, " ("); t = substr(l, 1, i - 1); est = (t ~ /^~/); sub(/^~/, "", t); total = bytes(t)
      l = substr(l, i + 2); i = index(l, ")"); speed = substr(l, 1, i - 1)
      l = substr(l, i + 7); lest = (l ~ /^~/); sub(/^~/, "", l); left = l + 0
      write(0); next
    }
    /^upload: / { up++; write(0); next }
    /^[[:space:]]*$/ { next }
    { print; fflush() }
    END { write(1); print up + 0 > countfile }
  '
}

have_lock=""; finished=""
# shellcheck disable=SC2329  # invoked via `trap on_exit EXIT`
on_exit() {
  local rc=$?
  trap - ERR   # cleanup is best effort; don't log its own hiccups as errors
  if [[ -n "$have_lock" ]]; then rm -f "$LOCK_FILE"; fi
  clear_staging
  if [[ -z "$finished" && $rc -ne 0 ]]; then
    log "Backup ABORTED unexpectedly (exit $rc); see the ERROR line above. Re-run with SLURP_DEBUG=1 for a full trace."
    { printf '%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "failed" "$rc" "-" "${mode:-unknown}" \
        >"$LAST_RUN_FILE"; } 2>/dev/null || true
    notify "slurp-to-s3 backup failed" "The backup script stopped unexpectedly. See $LOG_FILE"
    if [[ -n "$have_lock" && -z "${DRYRUN:-}" ]]; then record_run failed "${mode:-unknown}" "${files_uploaded:-0}" "-" 2>/dev/null || true; fi
  fi
  if [[ -n "$have_lock" ]]; then write_status '"phase":"idle"' 2>/dev/null || true; fi
}
trap on_exit EXIT

# One backup at a time. shlock clears stale locks left by dead processes.
if ! shlock -f "$LOCK_FILE" -p $$; then
  log "Another backup is still running (pid $(cat "$LOCK_FILE" 2>/dev/null)); skipping."
  exit 0
fi
have_lock=1

if [[ "$SKIP_ON_BATTERY" == "true" && -z "${DRYRUN:-}" ]] && pmset -g batt | grep -q "Battery Power"; then
  log "On battery power and SKIP_ON_BATTERY=true; skipping."
  exit 0
fi

# Full Disk Access check: without it macOS silently hides Desktop/Documents/etc.
# from background jobs and they would never be backed up.
# Skipped for test runs (SLURP_SOURCE set): they aren't backing up $HOME, and
# they're started from a terminal that rightly lacks Full Disk Access.
fda_missing=""
for d in Desktop Documents Downloads; do
  if [[ -n "${SLURP_SOURCE:-}" ]]; then break; fi
  if [[ -d "$HOME/$d" ]] && ! ls "$HOME/$d" >/dev/null 2>&1; then fda_missing="$fda_missing ~/$d"; fi
done
if [[ -n "$fda_missing" ]]; then
  log "WARNING: no permission to read:$fda_missing. Grant Full Disk Access (see README)."
  notify "slurp-to-s3" "Can't read$fda_missing. Grant Full Disk Access (see README)."
fi

# Never trace the Keychain secret into the log.
{ set +x; } 2>/dev/null
use_backup_credentials
[[ "${SLURP_DEBUG:-0}" != 0 ]] && set -x

# ---- excludes: `find` skips these; the AWS CLI only ever sees what find lists ----
patterns=()
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%%#*}"                                   # strip comments
  line="$(printf '%s' "$line" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
  if [[ -n "$line" ]]; then patterns+=("$line"); fi
done <"$EXCLUDES_FILE"

dest="$(remote_root "$BACKUP_NAME")"
upload_args=(--storage-class INTELLIGENT_TIERING)
[[ "${SLURP_DEBUG:-0}" == 2 ]] && upload_args+=(--debug)

# ---- one context line per run: answers "what was it running with?" ----
version=unknown
# Only call git if the developer tools are installed; otherwise the `git` stub
# would pop up an install dialog every hour.
if [[ -d "$REPO_DIR/.git" ]] && xcode-select -p >/dev/null 2>&1; then
  version="$(git -C "$REPO_DIR" describe --always --dirty 2>/dev/null || echo unknown)"
fi
log "Run started: slurp-to-s3 $version | $(aws --version 2>&1 | cut -d' ' -f1) | by $launched_by (pid $$) |" \
    "$SOURCE -> $dest | full sync every ${FULL_SYNC_HOURS}h | ${#patterns[@]} excludes"

touch "$RUN_STAMP"
start=$(date +%s)
write_status '"phase":"listing"'

# ---- excludes as `find` expressions ----
# Excludes ending in "/*" are folders: prune them so find never descends
# (folders only, so ".*/*" skips ~/.cursor but still backs up ~/.zshrc and .env).
# Others are file patterns. find's -path `*` matches across "/".
prune=(-path "$STATE_DIR"); file_excl=(-false)
for p in "${patterns[@]}"; do
  if [[ "$p" == *"/*" ]]; then prune+=(-o -path "$SOURCE/${p%/\*}")
  else file_excl+=(-o -path "$SOURCE/$p"); fi
done

# Every file to back up, NUL-separated, into $CHANGED_LIST. Extra arguments are
# more find tests (the quick run passes -newer). Sets $listed to the count.
list_files() {
  find "$SOURCE" -type d \( "${prune[@]}" \) -prune -o \
       -type f "$@" ! \( "${file_excl[@]}" \) -print0 \
       >"$CHANGED_LIST" 2>"$FIND_ERRORS" || true
  listed=$(tr -cd '\0' <"$CHANGED_LIST" | wc -c | tr -d ' ')
  local errs; errs=$(wc -l <"$FIND_ERRORS" | tr -d ' ')
  if (( errs > 0 )); then
    log "WARNING: $errs path(s) couldn't be read while listing files; they are skipped until access is fixed. First 5 (full list: $FIND_ERRORS):"
    head -5 "$FIND_ERRORS" | sed 's/^/    /'
  fi
}

# Build $STAGING as a tree of symlinks, one per file in $CHANGED_LIST, laid out
# like the home folder. Links take no space and never touch the originals;
# `aws s3 sync` follows them and reads the real files.
link_dir=""; link_batch=()
flush_links() {
  if (( ${#link_batch[@]} > 0 )); then
    mkdir -p "$STAGING/$link_dir"
    ln -s "${link_batch[@]}" "$STAGING/$link_dir/" 2>/dev/null || log "    couldn't stage some files in: ${link_dir:-.}"
    link_batch=()
  fi
}
stage_links() {
  local f rel dir
  clear_staging; mkdir -p "$STAGING"
  link_dir=""; link_batch=()
  while IFS= read -r -d '' f; do
    rel="${f#"$SOURCE"/}"
    if [[ "$rel" == */* ]]; then dir="${rel%/*}"; else dir=""; fi
    if [[ "$dir" != "$link_dir" || ${#link_batch[@]} -ge 200 ]]; then flush_links; link_dir="$dir"; fi
    link_batch+=("$f")
  done <"$CHANGED_LIST"
  flush_links
}

# Files that iCloud ("Optimize Mac Storage") or a cloud drive's online-only mode
# have evicted are placeholders with no data on this Mac (the "dataless" flag).
# The backup only gets their contents if macOS downloads them when read.
# Writes the list to $1 and prints the count.
list_cloud_only() {
  find "$SOURCE" -type d \( "${prune[@]}" \) -prune -o \
       -type f -flags +dataless ! \( "${file_excl[@]}" \) -print 2>/dev/null \
    | sed "s#^$SOURCE/##" >"$1" || true
  wc -l <"$1" | tr -d ' '
}
CLOUD_ONLY_TXT="$STATE_DIR/$BACKUP_NAME.cloud-only.txt"

# ---- pick a mode ----
mode=quick; why=""
if [[ -n "${DRYRUN:-}" ]]; then mode=full; why="dry run"
elif [[ -n "${FULL:-}" ]]; then mode=full; why="requested"
elif [[ ! -f "$CHANGE_STAMP" || ! -f "$FULL_STAMP" ]]; then mode=full; why="first backup"
elif [[ -n "$(find "$FULL_STAMP" -mmin +$(( FULL_SYNC_HOURS * 60 )))" ]]; then mode=full; why="scheduled every ${FULL_SYNC_HOURS}h"
fi

rc=0; files_uploaded=""
if [[ "$mode" == quick ]]; then
  list_files -newer "$CHANGE_STAMP"
  changed=$listed

  if (( changed > QUICK_MAX_FILES )); then
    mode=full; why="$changed changed files (over $QUICK_MAX_FILES)"
  elif (( changed == 0 )); then
    files_uploaded=0
    log "Quick backup: no changes."
  else
    tr '\0' '\n' <"$CHANGED_LIST" | sed "s#^$SOURCE/##" >"$CHANGED_TXT"
    log "Quick backup: $changed changed file(s) -> $dest. First 10 (full list: $CHANGED_TXT):"
    head -10 "$CHANGED_TXT" | sed 's/^/    /'
    clear_staging; mkdir -p "$STAGING"
    copied=0; failed=0
    while IFS= read -r -d '' f; do
      rel="${f#"$SOURCE"/}"
      if [[ "$rel" == */* && ! -d "$STAGING/${rel%/*}" ]]; then mkdir -p "$STAGING/${rel%/*}"; fi
      # -c = APFS clone (instant, shares blocks); fall back to a normal copy.
      if cp -c -p "$f" "$STAGING/$rel" 2>/dev/null || cp -p "$f" "$STAGING/$rel" 2>/dev/null; then
        copied=$((copied + 1))
      else
        failed=$((failed + 1))   # vanished or unreadable; the next full sync retries
        log "    couldn't read: ${f#"$SOURCE"/}"
      fi
    done <"$CHANGED_LIST"

    listed=$copied
    caffeinate -i aws s3 cp "$STAGING" "$dest" --recursive "${upload_args[@]}" 2>&1 | track_upload || rc=$?
    clear_staging
    files_uploaded=$(cat "$UPLOAD_COUNT" 2>/dev/null || echo "$copied")
    if (( failed > 0 )); then
      log "$failed file(s) changed but couldn't be read; the next full sync will retry them."
      if (( rc == 0 )); then rc=2; fi
    fi
  fi
fi

if [[ "$mode" == full ]]; then
  log "Full sync ($why): $SOURCE -> $dest"
  list_files
  write_status "\"phase\":\"staging\""
  stage_links
  log "Found $listed file(s) to compare with the bucket."

  # ---- dry run: preview, upload nothing ----
  if [[ -n "${DRYRUN:-}" ]]; then
    plan_file="$LOG_DIR/dryrun-$(date +%Y%m%d-%H%M%S).txt"
    ( cd "$STAGING" && caffeinate -i aws s3 sync . "$dest" "${upload_args[@]}" --no-progress --dryrun ) >"$plan_file" 2>&1 || true
    uploads=$(grep -c '^(dryrun) upload:' "$plan_file" || true)
    log "DRY RUN: would upload $uploads of $listed file(s); nothing was uploaded. Full list: $plan_file"
    echo "Files to upload, by folder (top 25):"
    grep '^(dryrun) upload:' "$plan_file" \
      | sed -E "s#.* to ${dest//./\\.}/##" \
      | awk -F/ '{ if (NF<=2) k=$1; else if ($1=="Library") k=$1"/"$2"/"$3; else k=$1"/"$2; c[k]++ } END { for (k in c) printf "%8d  %s\n", c[k], k }' \
      | sort -rn | head -25 || true
    grep -v '^(dryrun) ' "$plan_file" | head -20 || true
    finished=1
    exit 0
  fi

  cloud_before=$(list_cloud_only "$CLOUD_ONLY_TXT")
  if (( cloud_before > 0 )); then
    log "$cloud_before file(s) are cloud-only (not downloaded to this Mac). macOS should download each one as the sync reads it, which uses disk space; any it can't are reported after the sync."
  fi

  # The AWS CLI compares the staged files with the bucket and uploads what is
  # missing or changed. No --delete: files removed from this Mac stay in S3.
  # caffeinate -i: don't let idle sleep pause a long sync (closing the lid still sleeps).
  write_status '"phase":"uploading"'
  ( cd "$STAGING" && caffeinate -i aws s3 sync . "$dest" "${upload_args[@]}" ) 2>&1 | track_upload || rc=$?
  clear_staging
  files_uploaded=$(cat "$UPLOAD_COUNT" 2>/dev/null || echo 0)

  # Anything still cloud-only now was never downloaded, so S3 has no copy of
  # its contents. Logged as a warning and marks the run partial (no notification).
  cloud_after=$(list_cloud_only "$CLOUD_ONLY_TXT")
  if (( cloud_after > 0 )); then
    log "WARNING: $cloud_after cloud-only file(s) could not be downloaded and are NOT backed up. Turn off \"Optimize Mac Storage\" (see README → Cloud data). First 5 (full list: $CLOUD_ONLY_TXT):"
    head -5 "$CLOUD_ONLY_TXT" | sed 's/^/    /'
    if (( rc == 0 )); then rc=2; fi
  fi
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
  if [[ "$mode" == full ]]; then touch -r "$RUN_STAMP" "$FULL_STAMP"; fi
fi
printf '%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$status" "$rc" "$duration" "$mode" >"$LAST_RUN_FILE"
record_run "$status" "$mode" "${files_uploaded:-0}" "$duration"
if [[ "$mode" == full && "$status" != "failed" ]]; then
  printf '%s %s %s\n' "$start" "${listed:-0}" "${cloud_after:-0}" >"$FULL_INFO"
fi

# Keep 30 days of logs.
find "$LOG_DIR" \( -name 'backup-*.log' -o -name 'dryrun-*.txt' \) -mtime +30 -delete 2>/dev/null || true

finished=1
if [[ "$status" == "failed" ]]; then exit "$rc"; fi
exit 0
