# slurp-to-s3

Back up your Mac's home folder to **your own S3 bucket** every hour. Old versions of changed files are kept for a year, and files you delete from the Mac stay in the backup.

- **Simple**: a plain mirror made with the AWS CLI. Your files sit in S3 as normal files you can browse.
- **Light**: hourly runs use the built-in `find` to spot changed files in seconds, skipping `node_modules` and caches without walking them, and upload only those. A full `aws s3 sync` runs once a day to catch everything else.
- **Can't be wiped by mistake**: the backup job's key can't delete old versions. A bad sync, ransomware or a leaked key can only *add* to the history.
- **Cheap**: S3 Intelligent-Tiering moves files you don't touch to cheaper storage on its own. A budget alert emails you if costs go over what you set.
- **Defined as code**: one CloudFormation stack, a few bash scripts and a launchd job. Nothing to click in the AWS console.
- **Almost nothing to install**: the AWS CLI and Apple's Command Line Tools. No Terraform, Node or Python.

## Quick start

You need macOS, an AWS account and **AWS CLI v2.32 or newer** ([install guide](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)), plus Apple's Command Line Tools (`xcode-select --install`; you already have them if `git` works).

```bash
git clone https://github.com/<you>/slurp-to-s3.git
cd slurp-to-s3
./setup.sh
```

The setup script walks you through it:

1. Sign in to AWS. If needed it runs `aws login`, which opens your browser.
2. Choose settings. The defaults are fine.
3. Ask who should receive AWS cost alerts (usually the account owner), then create the bucket, a backup-only IAM user and the budget alert.
4. Create the backup key and store it in your macOS Keychain.
5. Show a preview of what will be backed up.
6. Schedule hourly backups.

Then do the **one manual step** below. That's it.

### Full Disk Access (required, one time)

macOS doesn't let background jobs read Desktop, Documents, Downloads, Mail, Messages or Photos unless you allow it. Apple doesn't allow this to be scripted.

1. **System Settings → Privacy & Security → Full Disk Access**
2. Click **+**, press **⌘⇧G**, paste `~/Library/Application Support/slurp-to-s3/slurp-to-s3-backup`, then click **Open**.
3. Make sure the **slurp-to-s3-backup** toggle is on.

Run `make status` afterwards. If access is still missing, it shows a warning.

> **Why not just give bash access?** macOS gives the permission to the program launchd starts. If that were `/bin/bash`, every bash-based background job on your Mac would get Full Disk Access too. So `make install` compiles a tiny launcher ([`launcher/slurp-to-s3-backup.c`](launcher/slurp-to-s3-backup.c), about 20 lines) whose only job is to run this repo's `scripts/backup.sh`, and only that binary gets the access. If the launcher is ever rebuilt (its source changes or you move the repo), macOS needs the access granted again; `make install` tells you when.

## Everyday use

| Command | What it does |
|---|---|
| `make status` | Shows whether backups are scheduled, how the last one went and recent log lines |
| `make backup` | Backs up right now (a quick run, or a full sync if one is due) |
| `make full-backup` | Runs a full sync right now, which also picks up moved-in files |
| `make dry-run` | Shows what would be uploaded, without changing anything |
| `make logs` | Follows today's log |
| `make ls path=Documents` | Browses the backup |
| `make restore path=Documents/taxes` | Restores the latest copy of a file or folder |
| `make restore path=Documents/taxes at="2026-11-30 14:00"` | Restores a file or folder as it was at that time, including files deleted since |
| `make versions path=Documents/notes.txt` | Lists every saved version of a file |
| `make help` | Lists all commands |

### Menu bar

The menu bar item now lives in the Slurp Mac app, not in this repo. This repo is only the command-line tool. Each backup still writes its progress to `~/Library/Application Support/slurp-to-s3/status.json`, which is what the app reads. If an older version of this repo installed a menu bar item, `make install` removes it.

Restores **never overwrite your files**. They go to `~/Restore/<timestamp>/` unless you pass `to=/some/folder`. Paths are relative to your home folder.

## How it works

```
launchd (every hour)
  └─ scripts/backup.sh  (reads the backup key from the macOS Keychain)
       ├─ quick run (most hours)
       │    find ~ -newer <last run>, skipping excluded folders
       ├─ full sync (first run, then every 24h)
       │    find ~, skipping excluded folders
       │    → symlink every file into a staging folder
       │    → aws s3 sync --dryrun: which files is the bucket missing?
       └─ either way, for the files to upload, 2,000 at a time:
            → clone them into the staging folder (APFS, instant, no extra space)
            → aws s3 cp --recursive staging s3://<bucket>/<this-mac>/home
                                   │
               ┌───────────────────┴─────────────────────┐
               │ S3 bucket (versioned, encrypted, private)│
               │  current files  → Intelligent-Tiering    │
               │  old versions   → kept 365 days, max 30  │
               └──────────────────────────────────────────┘
```

- **`find` picks the files, the AWS CLI uploads them.** `find` skips excluded folders without walking them, so `node_modules`, caches and hidden folders cost nothing in either mode.
- **Quick runs** cost almost nothing. Nothing lists the bucket, so there are no request charges. In testing it found changed files across 350k files in 0.2 s using under 2 MB of memory, compared with 111 s and ~100 MB for a full `aws s3 sync` scan.
- **Full syncs** (`FULL_SYNC_HOURS`, 24 by default) compare every file `find` lists with the bucket (one bucket listing, nothing uploaded) and then upload only what is missing or newer. They catch files a quick run can't see, because their modification date is older than the last run (moved in, unzipped or copied with dates preserved). A full sync also runs if a quick run finds more than 20,000 changed files.
- **Staging** is done by a small C helper ([`helper/slurp-to-s3-stage.c`](helper/slurp-to-s3-stage.c)) that `make install` compiles. It links or clones hundreds of thousands of files in seconds, where a bash loop took over 10 minutes. Uploads always come from clones, which are frozen at the moment they're made, so a file that's being written can't upload half-changed. Clones are made in batches of 2,000 and deleted after each batch, so they never hold on to much disk space.
- **Changed file:** the new copy is uploaded and the previous copy becomes an old version.
- **Deleted file:** nothing happens in S3. The backup never deletes, so the last copy of a file you removed from the Mac stays in the bucket until you remove it yourself.
- **Retention:** old versions are kept for `RETENTION_DAYS` (365 by default). Each file also keeps at most `MAX_VERSIONS_PER_FILE` old versions (30 by default), so files that change every hour, like app databases, don't pile up 8,760 copies a year. A file that changes rarely gets the full year.
- **Several Macs** can share one bucket. Each Mac writes to its own folder (`BACKUP_NAME`).

### What's in AWS

Everything is in [`infra/template.yaml`](infra/template.yaml):

| Resource | Details |
|---|---|
| S3 bucket `slurp-to-s3-<account>-<region>` | Versioned, SSE-S3 encryption, all public access blocked, HTTPS only. **Kept even if you delete the stack.** |
| IAM user `slurp-to-s3-backup` | Can read and write objects in this one bucket. It **cannot** delete old versions or change the bucket's settings. |
| AWS Budget (optional) | Emails you at 80% of your monthly limit (forecast) and 100% (actual) |

The backup user's access key is created by `scripts/setup-credentials.sh` and goes straight into your login Keychain. It is never written to disk, to CloudFormation or to this repo. Run `make credentials` any time to rotate it.

> **Why an access key instead of `aws login`?** `aws login` sessions expire after 12 hours, and a job that runs every hour for months can't open a browser. The key is limited to this one bucket and can't destroy history.

## What's backed up

**The rule:** back up everything you created. Skip only what can be re-downloaded or regenerated, plus useless system churn. Your whole home folder is backed up **except** the patterns in [`excludes/`](excludes/), one file per kind of exclusion:

- Package-manager folders (`node_modules`, virtualenvs, `vendor`, language caches)
- Installed software: `~/Applications`, `pip --user` packages, conda, the Android SDK, JetBrains plugins, and the runtimes and tools apps download for themselves (Laravel Herd's PHP and Node, Zed's language servers, Google's updater), and installers (`.dmg`, `.xip`, `.pkg`). Homebrew installs to `/opt/homebrew`, outside your home folder, so it's never included.
- What AI apps download for themselves: coding agents, speech models and virtual machines (Claude, Delta, Zed, Xcode, Granola, Zoom). Chats, sessions and settings these apps keep in `~/Library` are backed up; those in hidden folders such as `~/.claude` are not (see below).
- Caches, logs and Trash, including Messages previews, browser and Electron app caches, Music artwork and macOS background-service data
- What Photos rebuilds from your originals: its search index, thumbnails and previews, and "Shared with You" copies of photos from Messages. Your originals, edits and library database are kept.
- Apps whose data is a copy of what's on their servers (Slack)
- Build output (Xcode DerivedData, Rust `target/`, `.next`, …), and Laravel's compiled views and debug output
- A few macOS settings and speech files that no app is allowed to read
- Docker, VM and container images
- Hidden folders at any depth (`~/.cache`, `~/.npm`, `~/.cursor`, a project's `.venv`, …). This includes **`.git` inside each project**, so commits you haven't pushed are not backed up, and `~/.ssh`, `~/.aws` and `~/.config`. Delete `excludes/hidden-folders.txt` to back those up. Hidden files (`.zshrc`, `.gitconfig`, `.env`) are still backed up.

That means Downloads, Desktop, Documents, Mail, Messages, Notes and app data **are** backed up. So is data whose only other copy is a single cloud provider, such as **iCloud Drive and your Photos library**. If that provider loses your account or locks you out, you still have the data.

Edit a file in `excludes/`, or add a new `.txt` file there, and the next run uses it. Check the result first with `make dry-run`. The format is described in [`excludes/README.md`](excludes/README.md).

### Cloud data (iCloud Drive, Photos, Dropbox, Google Drive)

A backup can only copy what's actually on your Mac. To save space, cloud services often keep a file's contents only in the cloud, with a placeholder on the Mac. For a complete backup:

| Service | Setting |
|---|---|
| **iCloud Drive** | System Settings → your name → iCloud → Drive. Turn **off** "Optimize Mac Storage". |
| **Photos** | Photos → Settings → iCloud → choose **"Download Originals to this Mac"**. Otherwise the library on your Mac holds only previews, and the full-size originals exist only in iCloud. |
| **Dropbox / Google Drive / OneDrive** | Set the folders you care about to "Available offline" or mirror mode, not online-only or streaming. |

Make sure you have the disk space first, since everything downloads to your Mac.

If placeholders remain, they're skipped: the file search leaves out any file whose data isn't on the Mac, because macOS won't download it for a background job. A run that skips them still counts as complete. The Photos previews-only case can't be detected at all, so check that setting yourself.

## Settings

`./setup.sh` writes `config.env` (gitignored). You can also edit it directly. See [`config.env.example`](config.env.example):

| Setting | Default | |
|---|---|---|
| `ADMIN_PROFILE` | – | AWS CLI profile used for deploying and managing keys |
| `REGION` | – | Region for the bucket |
| `BACKUP_NAME` | Mac's LocalHostName | This Mac's folder in the bucket |
| `RETENTION_DAYS` | 365 | Days to keep old versions |
| `MAX_VERSIONS_PER_FILE` | 30 | Maximum old versions kept per file |
| `BACKUP_INTERVAL_MINUTES` | 60 | How often to back up |
| `FULL_SYNC_HOURS` | 24 | How often a full sync runs. Moved-in files reach S3 within this time. |
| `SKIP_ON_BATTERY` | false | Skip scheduled runs while on battery |
| `BUDGET_EMAIL` / `BUDGET_USD` | blank / 10 | Monthly cost alert (blank = off) |

After changing settings, apply them:

- Retention or budget settings: `make deploy`
- Interval: `make install`

## Slurp account mode

The [Slurp app](https://slurpbackup.com) can connect a Mac to a Slurp account
instead of your own AWS account. When it does, it writes
`~/Library/Application Support/slurp-to-s3/account.env` and these scripts use
it: the bucket, region and folder come from that file, and `config.env`, the
CloudFormation stack and the long-lived backup key are not needed.

No AWS key is stored in this mode. The AWS CLI runs
`scripts/account-credentials.sh`, which swaps this Mac's Slurp token (in the
Keychain) for credentials that last an hour and only reach this Mac's folder.
Set `SLURP_ACCOUNT=0` to ignore `account.env` and use your own stack.

### Encryption

In this mode every file is encrypted on the Mac before it is uploaded, its
contents and its name, so nobody but the account's owner can read the backup:
not Slurp, and not Amazon. [rclone](https://rclone.org) does the encrypting
and uploading in place of the AWS CLI, in its open
[crypt](https://rclone.org/crypt/) format. The key is made by the Slurp app
and kept in the Keychain (`encryption-password` and `encryption-salt`); the
Slurp service never has it. **If the key is lost, the backup can't be read.**

Files go to `<folder>/encrypted` in the bucket, still one object per file, so
versions and retention work as before. What can still be seen in the bucket:
how the folders are laid out, roughly how big each file is, when it was
uploaded, and that two files share a name.

A full sync decides what to upload a little differently here: a file is
uploaded if the bucket lacks it or its copy was uploaded before the file last
changed. A file swapped for an older one of a different size is not noticed.

`scripts/restore.sh` can't read encrypted backups yet.

The app runs these scripts from inside itself, so its users need neither the
AWS CLI nor a compiler. It sets three variables, which also work without it:

| Variable | What it does |
|---|---|
| `SLURP_AWS_CLI` | Path to the `aws` program to use instead of the one on `PATH`. `scripts/install-aws-cli.sh [folder]` downloads Amazon's AWS CLI for the current user, with no admin password. It checks a pinned version, its checksum and Amazon's notarized signature, then prints the path. |
| `SLURP_RCLONE` | Path to the `rclone` program to use instead of the one on `PATH`. `scripts/install-rclone.sh [folder]` downloads a pinned version for the current user and checks its checksum, then prints the path. The AWS CLI isn't needed for backups in this mode. |
| `SLURP_STAGE_BIN` | A prebuilt staging helper, so `helper/slurp-to-s3-stage.c` isn't compiled. |
| `SLURP_VARIANT` | A second, separate setup beside the normal one (the app's development build). |

A backup that finds its destination changed, for example after connecting to
an account, runs a full sync there instead of a quick one.

### What Slurp reports

In Slurp account mode only, each backup run reports what happened to the Slurp
service, so problems can be spotted and fixed. Reports are queued in
`report-queue.jsonl` in the state folder and sent when a run ends (or by a
later run, if this Mac was offline). They contain:

- a summary of each run: whether it worked, the mode, counts of files found,
  uploaded, skipped and failed, the bytes to upload and how long it took
- warnings: Full Disk Access missing (which of Desktop, Documents and Downloads),
  paths that couldn't be listed (a count), failed uploads (a count and the AWS
  error codes)
- errors: a run that stopped unexpectedly (the line and command in
  `backup.sh`), or credentials the service wouldn't give

**Reports never include file names or paths.** Set `SLURP_REPORTING=0` to stop
them.

Your full log is only sent if you choose "Send Log to Slurp Support…" in the
Slurp menu (`scripts/send-support-log.sh`). That sends the last 3 days of log,
which do include file names, after removing anything shaped like a credential.

`SLURP_VARIANT=dev` runs a second, separate setup beside the normal one, with
its own state folder (`slurp-to-s3-dev`), logs, Keychain entries and agent
label. The Slurp app's development build uses it.

## Costs

Everything is stored in **S3 Intelligent-Tiering**: no minimum storage duration and no retrieval fees, and files you don't touch get cheaper on their own (after 30 days, and again after 90). Rough figures for about 250 GB in 600,000 files, in us-east-1 or us-east-2:

| | Approx. |
|---|---|
| Storage, first month (Standard-equivalent) | ~$5.75/mo |
| Storage after ~3 months, once most files have gone cold | ~$2/mo: ~$1 for the data plus ~$0.75 monitoring fee ($0.0025 per 1,000 files over 128 KB) |
| Daily full sync (file listing requests) | ~$0.15/mo. Quick runs list nothing. |
| First upload (one PUT request per file) | ~$3 one-time |
| Old versions | Depends on how much changes; also tiered |

Glacier Deep Archive would store the data for less (~$0.40/mo) but costs ten times as much per upload (~$30 for the first one), bills every version for at least 180 days, and takes 12–48 hours to restore. For a backup that uploads every hour, Intelligent-Tiering comes out ahead.

Restoring is cheap, but downloading data out of AWS costs about $0.09/GB after the first 100 GB each month. Set `BUDGET_EMAIL` to be told before anything surprises you.

## Restoring on a new Mac

1. Install the AWS CLI, clone this repo and run `aws login --profile <your-profile>`.
2. Copy over your old `config.env`, or run `./setup.sh` and give the same profile, region and stack name. Re-deploying is safe because it finds the existing stack.
3. Find your old Mac's folder: `./scripts/restore.sh --machines`
4. Restore it: `make restore path=Documents machine=<old-mac-name>`. Restores use your admin login when there's no key in the Keychain.

## Limitations

- **This is a file mirror, not a disk image.** Permissions, extended attributes, Finder tags, empty folders and symlinks aren't kept. Apps and macOS itself aren't backed up. Reinstall them, then restore your files.
- **Open files can be caught mid-write.** Live databases (for example app SQLite files or a local MySQL) may be copied in an inconsistent state. Back them up with their own dump tool if they matter.
- **Excluding a path later doesn't remove what's already in S3.**
- **The first upload is slow.** About 150 GB takes around 7 hours at 50 Mbit/s. Later runs only upload what changed.
- **Deletions are not mirrored.** A file you delete, move or rename on the Mac keeps its old copy in S3, so the bucket grows over time and a restore of a folder can include files you had removed.
- **Moved-in files can take up to `FULL_SYNC_HOURS` to reach S3.** Quick runs only see files whose contents changed. Run `make full-backup` to force a full sync right away.
- **Keep the repo where you installed it.** The scheduled job runs `scripts/backup.sh` from this folder. If you move or rename the folder, run `make install` again. That rebuilds the launcher, so you'll also need to grant Full Disk Access again.
- **Closing the lid pauses backups.** Full syncs keep the Mac from *idle* sleeping, but a closed lid still sleeps it. An interrupted sync picks up where it left off on the next run.

## Troubleshooting

Start with `make status`, then look at the log:

| File | What's in it |
|---|---|
| `~/Library/Logs/slurp-to-s3/backup-YYYY-MM-DD.log` | One log per day, kept 30 days. Each run starts with a context line: version, AWS CLI version, quick or full mode and the reason, settings. Then changed files (first 10), AWS errors and skipped files, unreadable folders, and how the run ended. |
| `~/Library/Logs/slurp-to-s3/launchd.log` | Output from launchd itself. Usually empty; check it if the daily log shows no runs at all. |
| `~/Library/Application Support/slurp-to-s3/<machine>.last-changed.txt` | Every file the latest quick run uploaded |
| `~/Library/Application Support/slurp-to-s3/<machine>.find-errors.txt` | Paths the latest quick run couldn't read |

- **Unexpected script failures** are logged as `ERROR: line N: <command> exited X`, followed by `Backup ABORTED`, and you get a notification.
- **Trace a run:** `SLURP_DEBUG=1 make backup` logs every command the script runs. `SLURP_DEBUG=2` also adds the AWS CLI's own debug output (very verbose). The backup key is never written to the log.
- **"Can't read ~/Documents" notifications** mean Full Disk Access is missing. See [Full Disk Access](#full-disk-access-required-one-time).
- **Nothing runs at all:** check that the job is loaded with `launchctl print gui/$(id -u)/com.slurp-to-s3.backup`, and run `make install` to reload it.

## Uninstall

```bash
make uninstall            # stop scheduled backups
make forget-credentials   # remove the key from Keychain
aws cloudformation delete-stack --stack-name slurp-to-s3 --profile <profile> --region <region>
```

Deleting the stack removes the IAM user and budget but **keeps the bucket and your backups**. Delete the bucket yourself in the S3 console if you really want to.

## Development

```bash
make lint    # cfn-lint + shellcheck (uses uvx if they aren't installed)
```

CI runs the same checks on every pull request. The scripts target the bash 3.2 that ships with macOS.

## License

[PolyForm Noncommercial 1.0.0](LICENSE). You can read, run and change this code for personal use and other non-commercial purposes. Commercial use needs permission from Jack Sellwood.

Versions released before this change were MIT-licensed, and those copies stay MIT.
