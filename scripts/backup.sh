#!/usr/bin/env bash
# Back up $HOME to S3. Run by launchd every hour, or manually via `make backup`.
#
# `find` decides WHAT is backed up (it skips excluded folders without walking
# them); the AWS CLI does the uploading. Both modes upload the same way: the
# files are APFS-cloned into a staging folder in batches (instant, no extra
# space, frozen at that moment) and sent with `aws s3 cp`.
# In Slurp account mode rclone takes the AWS CLI's place: it encrypts each
# file's contents and name on this Mac before uploading (see lib.sh).
#   quick (most runs)  uploads files modified since the last successful run.
#                      No bucket listing, nearly no CPU.
#   full               compares every file with the bucket first (`aws s3 sync
#                      --dryrun` over a tree of symlinks) and uploads what the
#                      bucket is missing or has an older copy of. Runs on the
#                      first backup, every FULL_SYNC_HOURS, when a quick run
#                      finds too many changes, or with FULL=1. Catches files that
#                      arrive with old modification dates (moved in, unzipped).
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
last_err_rc=0; last_err_line=0; last_err_cmd=""
# The line and command (as written in this script, so no file names) are also
# kept for the report if the run then aborts.
trap 'last_err_rc=$?; last_err_line=$LINENO; last_err_cmd=$BASH_COMMAND; log "ERROR: line $last_err_line: \`$last_err_cmd\` exited $last_err_rc"' ERR

if [[ "${SLURP_DEBUG:-0}" != 0 ]]; then
  PS4='+ ${BASH_SOURCE##*/}:${LINENO}: '
  set -x
fi

load_config
load_state
build_stage_helper >/dev/null   # rebuilt only if helper/slurp-to-s3-stage.c changed

LAST_RUN_FILE="$STATE_DIR/$BACKUP_NAME.last-run"
LOCK_FILE="$LOG_DIR/backup.lock"
# What to back up. SLURP_SOURCE is for testing only; backups are of $HOME.
SOURCE="${SLURP_SOURCE:-$HOME}"
# State is per machine name, so renaming BACKUP_NAME forces a fresh full sync.
RUN_STAMP="$STATE_DIR/$BACKUP_NAME.run-start"            # touched when this run starts
CHANGE_STAMP="$STATE_DIR/$BACKUP_NAME.last-change-stamp" # mtime = start of last successful run
FULL_STAMP="$STATE_DIR/$BACKUP_NAME.last-full-sync"      # mtime = start of last successful full sync
DEST_FILE="$STATE_DIR/$BACKUP_NAME.destination"          # where the last successful full sync went
CHANGED_TXT="$STATE_DIR/$BACKUP_NAME.last-changed.txt"   # readable list from the latest quick run
FIND_ERRORS="$STATE_DIR/$BACKUP_NAME.find-errors.txt"    # paths find couldn't read, latest quick run
STAGING="$STATE_DIR/staging"
CHANGED_LIST="$STATE_DIR/changed.list"
QUICK_MAX_FILES=20000                       # more changes than this -> just do a full sync
HISTORY_FILE="$STATE_DIR/$BACKUP_NAME.history"          # one line per run, for the menu bar
UPLOAD_COUNT="$STATE_DIR/upload-count"                  # files uploaded by the latest aws call
RECENT_FILES="$STATE_DIR/$BACKUP_NAME.recent-files.json" # the last two uploads, newest first (JSON list)
UPLOAD_LIST="$STATE_DIR/upload.list"                    # full sync: files the bucket lacks (NUL-separated)
COMPARE_OUT="$STATE_DIR/compare.txt"                    # full sync: output of the bucket comparison
STAGE_EVENTS="$STATE_DIR/$BACKUP_NAME.stage-events.txt" # files that couldn't be staged, latest run
UPLOADED_TXT="$STATE_DIR/$BACKUP_NAME.uploaded.txt"     # every file uploaded by the latest run
UPLOAD_FAILURES="$STATE_DIR/upload-failures.txt"        # why uploads failed this run, one reason per failure (no paths)
BATCH_FILES=2000                            # files cloned and uploaded at a time

clear_staging() {
  # Only ever delete our own staging folder. It holds clones or symlinks, so
  # removing it never touches the original files (rm does not follow links).
  [[ "$STAGING" == "$STATE_DIR/staging" && "$STATE_DIR" == */slurp-to-s3* ]] || die "Refusing to clear unexpected path: $STAGING"
  rm -rf "$STAGING"
}

# ---- status for the Slurp app's menu bar item (it only reads this file) ----
# status.json holds the current phase, the last two files uploaded, the last
# run and the schedule. File names are JSON-escaped by track_upload, which
# keeps them in $RECENT_FILES; everything else is numbers and fixed words.
status_tail() {   # the last finished run, and the schedule (for "next backup")
  local t st last="null"
  if [[ -f "$HISTORY_FILE" ]] && IFS=$'\t' read -r t st _ < <(tail -n 1 "$HISTORY_FILE"); then
    last="{\"time\":$t,\"status\":\"$st\"}"
  fi
  printf '"last":%s,"interval":%d' "$last" $(( BACKUP_INTERVAL_MINUTES * 60 ))
}
status_head() {
  printf '"pid":%d,"started":%d,"mode":"%s","files_total":%d,"resuming":%s' \
    $$ "${start:-0}" "${mode:-}" "${listed:-0}" "${resuming:-false}"
}
recent_files() { if [[ -s "$RECENT_FILES" ]]; then cat "$RECENT_FILES"; else printf '[]'; fi; }
write_status() {   # $1 = JSON fields describing the current phase
  { printf '{%s,%s,"files":%s,' "$(status_head)" "$1" "$(recent_files)"; status_tail; printf '}\n'; } \
    >"$STATUS_FILE.tmp" && mv -f "$STATUS_FILE.tmp" "$STATUS_FILE"
}
record_run() {     # $1 status, $2 mode, $3 files uploaded, $4 duration
  printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" "${3:-0}" "$4" >>"$HISTORY_FILE"
  if (( $(wc -l <"$HISTORY_FILE") > 200 )); then
    tail -n 200 "$HISTORY_FILE" >"$HISTORY_FILE.tmp" && mv -f "$HISTORY_FILE.tmp" "$HISTORY_FILE"
  fi
}

# Read the AWS CLI's output as it uploads (or rclone's, in Slurp account mode:
# the second set of patterns). Errors and warnings pass through to
# the log; per-file "upload:" lines are counted (for the run history) and the
# last two names kept for the menu bar (a first backup would add
# hundreds of thousands of lines); "Completed ..." progress lines refresh
# status.json at most every 2 seconds. Writes the upload count to $UPLOAD_COUNT.
track_upload() {
  # The saved file names go in through the environment: awk -v would undo their JSON escaping.
  SLURP_PREV_FILES="$(recent_files)" \
  awk -v status="$STATUS_FILE" -v head="$(status_head)" -v tail="$(status_tail)" -v countfile="$UPLOAD_COUNT" \
      -v staging="$STAGING/" -v recentfile="$RECENT_FILES" -v uploadedfile="$UPLOADED_TXT" \
      -v base="${up_done:-0}" -v grand="${up_total:-0}" -v failfile="$UPLOAD_FAILURES" '
    function bytes(s,   n, u) {
      n = s + 0; u = s; sub(/^[0-9.]+ */, "", u)
      if (u ~ /^KiB/) n *= 1024; else if (u ~ /^MiB/) n *= 1048576
      else if (u ~ /^GiB/) n *= 1073741824; else if (u ~ /^TiB/) n *= 1099511627776
      return n
    }
    function now() { srand(); return srand() }   # this awk has no systime()
    function js(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/[\001-\037]/, " ", s); return "\"" s "\"" }
    function first(list,   i, c) {   # first string of a JSON list we wrote, still escaped
      if (substr(list, 2, 1) != "\"") return ""
      for (i = 3; i <= length(list); i++) {
        c = substr(list, i, 1)
        if (c == "\\") i++; else if (c == "\"") return substr(list, 2, i - 1)
      }
      return ""
    }
    function write(force,   t, tmp) {
      t = now(); if (!force && t - last < 2) return; last = t
      if (up > 0) {
        files = "[" j1 (j2 != "" ? "," j2 : "") "]"
        printf "%s\n", files > recentfile; close(recentfile)
      }
      tmp = status ".tmp"
      printf "{%s,\"phase\":\"uploading\",\"bytes_done\":%.0f,\"bytes_total\":%.0f,\"total_estimated\":%s,\"speed\":\"%s\",\"files\":%s,%s}\n", \
        head, base + done, (grand > 0 ? grand : total), (grand > 0 || !est ? "false" : "true"), speed, files, tail > tmp
      close(tmp); system("mv -f \"" tmp "\" \"" status "\"")
    }
    BEGIN { RS = "[\r\n]"; last = 0; files = ENVIRON["SLURP_PREV_FILES"]; j1 = first(files) }
    /^Completed / {   # Completed 1.2 GiB/~9.5 GiB (8.1 MiB/s) with ~1234 file(s) remaining
      l = substr($0, 11); i = index(l, "/"); done = bytes(substr(l, 1, i - 1)); l = substr(l, i + 1)
      i = index(l, " ("); t = substr(l, 1, i - 1); est = (t ~ /^~/); sub(/^~/, "", t); total = bytes(t)
      l = substr(l, i + 2); i = index(l, ")"); speed = substr(l, 1, i - 1)
      write(0); next
    }
    /^upload: / {   # upload: Documents/notes.txt to s3://bucket/<machine>/home/Documents/notes.txt
      up++; l = substr($0, 9); i = 0
      while ((j = index(substr(l, i + 1), " to s3://")) > 0) i += j
      if (i > 0) { p = substr(l, 1, i - 1); sub(/^\.\//, "", p); j2 = j1; j1 = js(p); print p >> uploadedfile }
      write(0); next
    }
    # rclone: every line starts "2026/12/27 07:31:32 LEVEL : " (28 characters).
    /^[0-9\/]+ [0-9:]+ INFO  : .*: Copied \((new|replaced existing)\)$/ {   # Documents/notes.txt: Copied (new)
      up++; p = substr($0, 29); sub(/: Copied \([a-z ]+\)$/, "", p); j2 = j1; j1 = js(p); print p >> uploadedfile
      write(0); next
    }
    /^[0-9\/]+ [0-9:]+ INFO  : +[0-9.]+ [KMGTP]?i?B \/ / {   # 29.235 MiB / 162.129 MiB, 18%, 499.012 KiB/s, ETA 4m32s
      l = substr($0, 29); sub(/^ +/, "", l); i = index(l, " / "); done = bytes(substr(l, 1, i - 1))
      split(substr(l, i + 3), part, ", "); total = bytes(part[1]); est = 0; speed = part[3]
      write(0); next
    }
    /^[0-9\/]+ [0-9:]+ ERROR : .*: Failed to copy: / {   # the reason, as for the AWS CLI below
      r = "other"
      if ((i = index($0, "api error ")) > 0) { r = substr($0, i + 10); sub(/:.*/, "", r) }
      else if ($0 ~ /dial tcp|connection reset|timeout|no such host|broken pipe|unexpected EOF/) r = "connection"
      gsub(/[^A-Za-z0-9_]/, "", r); print r >> failfile
    }
    /^[[:space:]]*$/ { next }
    /^upload failed: / {   # keep just the reason, for the report: the AWS error code, or "connection"
      r = "other"
      if ((i = index($0, "An error occurred (")) > 0) { r = substr($0, i + 19); r = substr(r, 1, index(r, ")") - 1) }
      else if ($0 ~ /Could not connect|Connection was closed|Read timeout|EndpointConnectionError/) r = "connection"
      gsub(/[^A-Za-z0-9_]/, "", r); print r >> failfile
    }
    {   # log errors with paths relative to the home folder, not the staging folder
      line = $0
      while ((i = index(line, staging)) > 0) line = substr(line, 1, i - 1) substr(line, i + length(staging))
      print line; fflush()
    }
    END { write(1); print up + 0 > countfile; close(uploadedfile); close(failfile) }
  '
}

have_lock=""; finished=""; interrupted=""
# shellcheck disable=SC2329  # invoked via `trap on_exit EXIT`
on_exit() {
  local rc=$?
  trap - ERR   # cleanup is best effort; don't log its own hiccups as errors
  if [[ -n "$have_lock" ]]; then rm -f "$LOCK_FILE"; fi
  ( clear_staging ) 2>/dev/null || true   # subshell: a refusal must not cut the cleanup short
  if [[ -z "$finished" && -n "$interrupted" ]]; then
    # Stopped on purpose or by a shutdown: not an error, no notification.
    log "Backup interrupted (stopped, or the Mac shut down). The next run picks up where this one left off."
    if [[ -n "$have_lock" && -z "${DRYRUN:-}" ]]; then record_run interrupted "${mode:-unknown}" "${files_uploaded:-0}" "-" 2>/dev/null || true; fi
    if [[ -n "$have_lock" ]]; then
      report_event info backup.interrupted "Backup interrupted (stopped, or the Mac shut down)." \
        mode="${mode:-unknown}" files_uploaded="${files_uploaded:-0}"
    fi
  elif [[ -z "$finished" && $rc -ne 0 ]]; then
    log "Backup ABORTED unexpectedly (exit $rc); see the ERROR line above. Re-run with SLURP_DEBUG=1 for a full trace."
    report_event error backup.aborted "The backup script stopped unexpectedly." \
      exit_code="$rc" mode="${mode:-unknown}" line="${last_err_line:-0}" command="${last_err_cmd:-}" command_exit="${last_err_rc:-0}"
    { printf '%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "failed" "$rc" "-" "${mode:-unknown}" \
        >"$LAST_RUN_FILE"; } 2>/dev/null || true
    notify "slurp-to-s3 backup failed" "The backup script stopped unexpectedly. See $LOG_FILE"
    if [[ -n "$have_lock" && -z "${DRYRUN:-}" ]]; then record_run failed "${mode:-unknown}" "${files_uploaded:-0}" "-" 2>/dev/null || true; fi
  fi
  if [[ -n "$have_lock" ]]; then write_status '"phase":"idle"' 2>/dev/null || true; fi
  # Send what this run (and any earlier offline runs) reported. Not when
  # interrupted, which may be a shutdown: the next run sends it instead.
  if [[ -n "$have_lock" && -z "$interrupted" ]]; then send_reports 2>/dev/null || true; fi
}
trap on_exit EXIT
trap 'interrupted=1; exit 143' TERM INT HUP

# One backup at a time. shlock clears stale locks left by dead processes.
if ! shlock -f "$LOCK_FILE" -p $$; then
  log "Another backup is still running (pid $(cat "$LOCK_FILE" 2>/dev/null)); skipping."
  exit 0
fi
have_lock=1

if [[ "$SKIP_ON_BATTERY" == "true" && -z "${DRYRUN:-}" ]] && grep -q "Battery Power" < <(pmset -g batt); then
  log "On battery power and SKIP_ON_BATTERY=true; skipping."
  exit 0
fi

# Keep the Mac from idle sleeping until this run ends. The display can still
# sleep, and closing the lid still sleeps the Mac.
caffeinate -i -w $$ &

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
  report_event warning access.full_disk_missing "Full Disk Access isn't granted, so some folders can't be read." \
    folders="${fda_missing//\~\//}"
  notify "slurp-to-s3" "Can't read$fda_missing. Grant Full Disk Access (see README)."
fi

# Never trace the Keychain secret into the log.
{ set +x; } 2>/dev/null
use_backup_credentials
if encrypted_mode; then use_encryption; fi
[[ "${SLURP_DEBUG:-0}" != 0 ]] && set -x

# ---- excludes: `find` skips these; the AWS CLI only ever sees what find lists ----
# Every *.txt in excludes/, one file per kind of exclusion.
patterns=()
for f in "$EXCLUDES_DIR"/*.txt; do
  [[ -f "$f" ]] || continue
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"                                   # strip comments
    line="$(printf '%s' "$line" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
    if [[ -n "$line" ]]; then patterns+=("$line"); fi
  done <"$f"
done

dest="$(remote_root "$BACKUP_NAME")"
upload_args=(--storage-class INTELLIGENT_TIERING)
[[ "${SLURP_DEBUG:-0}" == 2 ]] && upload_args+=(--debug)
# rclone, in Slurp account mode. --no-check-dest: these files were already
# chosen for upload, so don't look at the bucket again. --retries 1: rclone
# still retries each failed request, but doesn't start the whole batch over.
rclone_args=(--no-check-dest --retries 1 --transfers 8 --stats 2s --stats-one-line -v)
[[ "${SLURP_DEBUG:-0}" == 2 ]] && rclone_args+=(-vv)
if encrypted_mode; then uploader="$("$RCLONE" version | head -n 1 | tr ' ' '/'), encrypted"
else uploader="$(aws --version 2>&1 | cut -d' ' -f1)"; fi

# ---- one context line per run: answers "what was it running with?" ----
version="$(cli_version)"
log "Run started: slurp-to-s3 $version | $uploader | by $launched_by (pid $$) |" \
    "$SOURCE -> $dest | full sync every ${FULL_SYNC_HOURS}h | ${#patterns[@]} excludes"

touch "$RUN_STAMP"
start=$(date +%s)
# Resuming: the previous run didn't finish (failed, was stopped, or the Mac
# restarted mid-run and left its status unfinished).
resuming=false
if [[ -f "$STATUS_FILE" ]] && ! grep -q '"phase":"idle"' "$STATUS_FILE"; then resuming=true; fi
if [[ -f "$HISTORY_FILE" ]]; then
  case "$(tail -n 1 "$HISTORY_FILE" | cut -f2)" in failed|interrupted) resuming=true ;; esac
fi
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
# Cloud-only files (iCloud "Optimize Mac Storage", online-only cloud drives)
# are skipped: their data isn't on this Mac, and macOS won't download it for a
# background job.
list_files() {
  find "$SOURCE" -type d \( "${prune[@]}" \) -prune -o \
       -type f "$@" ! -flags +dataless ! \( "${file_excl[@]}" \) -print0 \
       >"$CHANGED_LIST" 2>"$FIND_ERRORS" || true
  listed=$(tr -cd '\0' <"$CHANGED_LIST" | wc -c | tr -d ' ')
  local errs; errs=$(wc -l <"$FIND_ERRORS" | tr -d ' ')
  if (( errs > 0 )); then
    log "WARNING: $errs path(s) couldn't be read while listing files; they are skipped until access is fixed. First 5 (full list: $FIND_ERRORS):"
    head -5 "$FIND_ERRORS" | sed 's/^/    /'
    report_event warning listing.unreadable "Some paths couldn't be read while listing files." count="$errs"
  fi
}

# ---- staging: helper/slurp-to-s3-stage.c does the per-file work ----
# stage <link|clone|size> <list> [start count]: run the helper on a list from
# list_files. Sets h_done h_bytes h_end. Files that couldn't be
# staged are appended to $STAGE_EVENTS.
stage() {
  local out events="$STAGE_EVENTS"
  if [[ "$1" == size ]]; then events=/dev/null; fi   # clone reports the same files again
  out="$("$STAGE_BIN" "$1" "$SOURCE" "$STAGING" "${3:-0}" "${4:-0}" <"$2" 2>>"$events")" \
    || die "The staging helper failed ($STAGE_BIN). Run 'make install' to rebuild it."
  read -r h_done _ h_bytes h_end <<<"$out"   # _ = files that failed (see $STAGE_EVENTS)
}

# Upload every file in list $1: clone a batch of $BATCH_FILES into $STAGING
# (APFS clones: instant, no extra space, frozen at that moment so a file being
# written can't upload half-changed), `aws s3 cp` it (or, encrypted, `rclone
# copy` it), clear it, repeat.
# Batches keep the space clones can hold on to small. Run from inside the
# staging folder so the CLI prints home-relative paths. No --delete anywhere:
# files removed from this Mac stay in S3.
# Sets $files_uploaded and $attempted; returns the uploader's exit code if it
# hit an error.
upload_files() {
  local list="$1" pos=0 r worst=0 batch_bytes   # not "start": that's the run's start time
  : >"$UPLOADED_TXT"
  stage size "$1"
  up_total=$h_bytes; up_done=0
  while :; do
    clear_staging; mkdir -p "$STAGING"
    stage clone "$list" "$pos" "$BATCH_FILES"
    batch_bytes=$h_bytes
    if (( h_done > 0 )); then
      attempted=$((attempted + h_done)); r=0
      if encrypted_mode; then
        "$RCLONE" copy "$STAGING" slurp: "${rclone_args[@]}" 2>&1 | track_upload || r=$?
      else
        ( cd "$STAGING" && aws s3 cp . "$dest" --recursive "${upload_args[@]}" ) 2>&1 | track_upload || r=$?
        if (( r == 2 )); then r=0; fi   # the AWS CLI skipped files it couldn't read; that's fine
      fi
      files_uploaded=$((files_uploaded + $(cat "$UPLOAD_COUNT" 2>/dev/null || echo 0)))
      if (( r != 0 )); then worst=$r; fi
    fi
    up_done=$((up_done + batch_bytes))
    if (( h_end == 1 )); then break; fi
    pos=$((pos + BATCH_FILES))
  done
  clear_staging
  return "$worst"
}

# Log the files that couldn't be staged: deleted since they were listed,
# unreadable, or off limits to Slurp. They are skipped and don't count against
# the run. Sets $skipped.
report_staging() {
  skipped=$(grep -c '^FAIL' "$STAGE_EVENTS" || true)
  if (( skipped > 0 )); then
    log "$skipped file(s) skipped: deleted, or couldn't be read. First 10 (full list: $STAGE_EVENTS):"
    # One awk, no `| head`: head exiting early would SIGPIPE grep and, under
    # pipefail, abort the whole run (exit 141).
    awk -F'\t' '$1 == "FAIL" && n++ < 10 { print "    " $2 " (" $3 ")" }' "$STAGE_EVENTS"
  fi
}


# ---- pick a mode ----
mode=quick; why=""
if [[ -n "${DRYRUN:-}" ]]; then mode=full; why="dry run"
elif [[ -n "${FULL:-}" ]]; then mode=full; why="requested"
elif [[ ! -f "$CHANGE_STAMP" || ! -f "$FULL_STAMP" ]]; then mode=full; why="first backup"
# The stamps only describe the place they were made for: after a move to
# another bucket (say, connecting to a Slurp account), sync everything there.
elif [[ "$(cat "$DEST_FILE" 2>/dev/null)" != "$dest" ]]; then mode=full; why="new destination"
elif [[ -n "$(find "$FULL_STAMP" -mmin +$(( FULL_SYNC_HOURS * 60 )))" ]]; then mode=full; why="scheduled every ${FULL_SYNC_HOURS}h"
fi

rc=0; files_uploaded=0; attempted=0; up_total=0
: >"$STAGE_EVENTS"
: >"$UPLOAD_FAILURES"
if [[ "$mode" == quick ]]; then
  list_files -newer "$CHANGE_STAMP"
  if (( listed > QUICK_MAX_FILES )); then
    mode=full; why="$listed changed files (over $QUICK_MAX_FILES)"
  elif (( listed == 0 )); then
    log "Quick backup: no changes."
  else
    tr '\0' '\n' <"$CHANGED_LIST" | sed "s#^$SOURCE/##" >"$CHANGED_TXT"
    log "Quick backup: $listed changed file(s) -> $dest. First 10 (full list: $CHANGED_TXT):"
    head -10 "$CHANGED_TXT" | sed 's/^/    /'
    upload_files "$CHANGED_LIST" || rc=$?
  fi
fi

if [[ "$mode" == full ]]; then
  log "Full sync ($why): $SOURCE -> $dest"
  list_files
  log "Found $listed file(s); comparing them with the bucket."
  write_status '"phase":"staging"'

  # Compare: symlink every file into $STAGING and let `aws s3 sync --dryrun`
  # list the ones the bucket is missing or has an older copy of. One bucket
  # listing, nothing uploaded. Those files then go through upload_files.
  # Encrypted, `rclone copy --dry-run` does the same job: a file needs
  # uploading if the bucket lacks it or its copy was uploaded before the file
  # last changed (--update with --use-server-modtime).
  clear_staging; mkdir -p "$STAGING"
  stage link "$CHANGED_LIST"
  compare_rc=0
  if encrypted_mode; then
    "$RCLONE" copy "$STAGING" slurp: --copy-links --dry-run --update --use-server-modtime --fast-list --stats 0 \
      >"$COMPARE_OUT" 2>&1 || compare_rc=$?
    # A file deleted since it was listed leaves a dangling link, which rclone
    # counts as an error. If the comparison finished and that's all that went
    # wrong, it worked.
    other_errors=$(awk '/^[0-9\/]+ [0-9:]+ (ERROR |CRITICAL): / && !/Listing error: symlink: |not attempting retries/ { n++ } END { print n + 0 }' "$COMPARE_OUT")
    if (( compare_rc != 0 && other_errors == 0 )) && grep -q '^Elapsed time:' "$COMPARE_OUT"; then compare_rc=0; fi
  else
    ( cd "$STAGING" && aws s3 sync . "$dest" "${upload_args[@]}" --dryrun --no-progress ) \
      >"$COMPARE_OUT" 2>&1 || compare_rc=$?
    if (( compare_rc == 2 )); then compare_rc=0; fi   # the CLI skipped files it couldn't read; that's fine
  fi
  clear_staging
  # "(dryrun) upload: <path> to s3://..." -> the upload list. Anything else the
  # CLI said (warnings) goes to the log, with home-relative paths.
  : >"$UPLOAD_LIST.txt"
  awk -v src="$SOURCE/" -v staging="$STAGING/" -v out="$UPLOAD_LIST.txt" '
    /^\(dryrun\) upload: / {
      l = substr($0, 18); i = 0
      while ((j = index(substr(l, i + 1), " to s3://")) > 0) i += j
      if (i > 0) { p = substr(l, 1, i - 1); sub(/^\.\//, "", p); print src p > out }
      next
    }
    # rclone: "2026/12/27 07:31:31 NOTICE: <path>: Skipped copy as --dry-run is set (size 9)"
    /^[0-9\/]+ [0-9:]+ NOTICE: .*: Skipped copy as --dry-run is set \(size [^)]*\)$/ {
      p = substr($0, 29); sub(/: Skipped copy as --dry-run is set \(size [^)]*\)$/, "", p); print src p > out
      next
    }
    /^[0-9\/]+ [0-9:]+ NOTICE: $/ || /^(Transferred|Checks|Errors|Elapsed time):/ { next }   # the closing summary from rclone
    /^[[:space:]]*$/ { next }
    {
      line = $0
      while ((i = index(line, "/private" staging)) > 0) line = substr(line, 1, i - 1) substr(line, i + 8 + length(staging))
      while ((i = index(line, staging)) > 0) line = substr(line, 1, i - 1) substr(line, i + length(staging))
      print line
    }
  ' "$COMPARE_OUT"
  tr '\n' '\0' <"$UPLOAD_LIST.txt" >"$UPLOAD_LIST"
  to_upload=$(wc -l <"$UPLOAD_LIST.txt" | tr -d ' ')
  if (( compare_rc != 0 )); then
    log "Comparing with the bucket FAILED (exit $compare_rc); nothing uploaded this run."
    rc=$compare_rc; to_upload=0
  else
    log "$to_upload of $listed file(s) need uploading."
  fi

  # ---- dry run: preview, upload nothing ----
  if [[ -n "${DRYRUN:-}" ]]; then
    plan_file="$LOG_DIR/dryrun-$(date +%Y%m%d-%H%M%S).txt"
    sed "s#^$SOURCE/##" "$UPLOAD_LIST.txt" >"$plan_file"
    log "DRY RUN: would upload $to_upload of $listed file(s); nothing was uploaded. Full list: $plan_file"
    echo "Files to upload, by folder (top 25):"
    awk -F/ '{ if (NF<=2) k=$1; else if ($1=="Library") k=$1"/"$2"/"$3; else k=$1"/"$2; c[k]++ } END { for (k in c) printf "%8d  %s\n", c[k], k }' "$plan_file" \
      | sort -rn | head -25 || true
    finished=1
    exit 0
  fi


  if (( to_upload > 0 )); then upload_files "$UPLOAD_LIST" || rc=$?; fi
fi

report_staging

secs=$(( $(date +%s) - start ))
duration="$((secs / 3600))h$(( (secs % 3600) / 60 ))m$((secs % 60))s"
label="$mode${files_uploaded:+, $files_uploaded file(s)}"

# Files change constantly, so the bar for calling a run failed or partial is
# high. Failed: it couldn't work at all (the bucket couldn't be reached, or
# uploads hit errors and nothing got through). Partial: errors left more than
# 1 file in 20 behind. Otherwise it's fine, and the next full sync picks up
# the stragglers.
missing=$(( attempted - files_uploaded ))
if (( rc == 0 )); then status="ok"
elif (( files_uploaded == 0 )); then status="failed"
elif (( missing * 20 > attempted )); then status="partial"
else status="ok"
fi
if (( rc != 0 && missing > 0 )) && [[ "$status" != failed ]]; then
  log "$missing of $attempted file(s) didn't upload (errors above); they will be retried."
fi
case $status in
  ok)      log "Backup ($label) finished in $duration." ;;
  partial) log "Backup ($label) finished in $duration, but many files didn't upload; the next run retries." ;;
  *)       log "Backup ($label) FAILED after $duration (exit $rc)."
           notify "slurp-to-s3 backup failed" "Exit $rc. See $LOG_FILE" ;;
esac

# Advance the change stamp only after success, to this run's START time, so
# anything modified while the run was in progress is picked up next time.
# A partial run leaves it, so the next run goes over the same files again.
if [[ "$status" == "ok" ]]; then
  touch -r "$RUN_STAMP" "$CHANGE_STAMP"
  if [[ "$mode" == full ]]; then
    touch -r "$RUN_STAMP" "$FULL_STAMP"
    printf '%s\n' "$dest" >"$DEST_FILE"
  fi
fi
printf '%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$status" "$rc" "$duration" "$mode" >"$LAST_RUN_FILE"
record_run "$status" "$mode" "${files_uploaded:-0}" "$duration"

# ---- report the run: counts and fixed wording only, never file names ----
failed_uploads=$(wc -l <"$UPLOAD_FAILURES" | tr -d ' ')
skipped_by_aws=$( { grep -c '^warning: Skipping file' "$COMPARE_OUT" 2>/dev/null || true; } | tail -1)
case $status in
  ok)      report_level=info ;;
  partial) report_level=warning ;;
  *)       report_level=error ;;
esac
report_event "$report_level" backup.finished "Backup ($mode) $status." \
  status="$status" mode="$mode" reason="$why" exit_code="$rc" resumed="$resuming" \
  files_found="${listed:-0}" files_uploaded="${files_uploaded:-0}" bytes_to_upload="${up_total:-0}" \
  duration_seconds="$secs" failed_uploads="$failed_uploads" unreadable_files="$skipped" \
  skipped_by_aws="${skipped_by_aws:-0}"
if (( failed_uploads > 0 )); then
  report_event warning upload.failures "Some files failed to upload." count="$failed_uploads" \
    reasons="$(sort "$UPLOAD_FAILURES" | uniq -c | awk '{ printf "%s%s:%s", (NR > 1 ? "," : ""), $2, $1 }')"
fi

# Keep 30 days of logs.
find "$LOG_DIR" \( -name 'backup-*.log' -o -name 'dryrun-*.txt' \) -mtime +30 -delete 2>/dev/null || true

finished=1
if [[ "$status" == "failed" ]]; then exit "$rc"; fi
exit 0
