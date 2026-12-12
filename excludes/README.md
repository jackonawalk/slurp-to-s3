# Excludes

Paths that are **not** backed up. Every `*.txt` file in this folder is read, one
file per kind of exclusion, so each list stays short and easy to reason about.
Add a new file for a new kind; changes take effect on the next backup.

- One pattern per line, relative to your home folder. `#` starts a comment.
- `*` matches anything, including `/`, so `*/node_modules/*` matches at any depth.
- A pattern ending in `/*` is a folder: `find` skips it without looking inside.
  Any other pattern matches files (`*.vmdk`).

**Rule of thumb:** exclude only what can be re-downloaded or regenerated, or is
useless system churn. Everything you created is backed up, including data whose
only other copy is a single cloud provider (iCloud Drive, Photos, Dropbox...).

Excluding something later does **not** delete copies already in S3; they just
stop being updated. Check the effect first with `make dry-run`.
