# synoalign

Compare and realign filesystem **structure, permissions and ownership**
between two Synology NAS units — typically a new replacement unit and the
old one it's taking over from.

`synoalign.sh` is a single, dependency-free bash script meant to be run
directly over SSH on the NAS itself (DSM ships real GNU `bash`, `find`,
`awk`, `sort` — no Python/Perl package required).

It does **not** copy file content. It captures tree shape + rights/owners,
diffs two captures, and — interactively — brings the old NAS's structure,
permissions and ownership in line with the new one. Anything that's
missing *data* (a file that exists on the new NAS but not the old one) is
reported with a suggested `rsync` command instead of being silently
skipped, so your actual file sync stays a deliberate, separate step.

## Workflow

```
# 1. On the NEW nas, capture the baseline
ssh admin@new-nas 'cd /volume1/shared && /path/to/synoalign.sh scan . -o /tmp/new.tsv'
scp admin@new-nas:/tmp/new.tsv .

# 2. Copy the script + baseline report to the OLD nas
scp synoalign.sh new.tsv admin@old-nas:/tmp/
ssh admin@old-nas

# 3. On the OLD nas: capture its own current state
cd /volume1/shared
/tmp/synoalign.sh scan . -o /tmp/old.tsv

# 4. Assess differences (safe, read-only)
/tmp/synoalign.sh diff /tmp/new.tsv /tmp/old.tsv -o /tmp/diff.html --format html

# 5. Realign, interactively, dry-run first
/tmp/synoalign.sh align /tmp/new.tsv /tmp/old.tsv .
# ... review what it *would* do, then actually apply:
/tmp/synoalign.sh align /tmp/new.tsv /tmp/old.tsv . --apply
```

## Commands

### `scan <path> [-o report.tsv] [--exclude PATTERN ...] [--xdev]`

Walks `<path>` and records, per entry: type (file/dir/symlink/device/socket/
fifo), octal mode (including setuid/setgid/sticky bits), uid/user, gid/group,
size, and symlink target. Output is a small TSV with a header (`root`,
`host`, `generated`) followed by one sorted line per entry (paths are
relative to `<path>`, so reports are portable between NAS units with
different mount points).

`<path>` isn't limited to data shares — you can scan system/root paths too,
e.g. `scan /` or `scan /etc`:

- Run as **root** (`sudo`) for a complete, accurate capture — as a regular
  user, restricted/root-owned entries (typical under `/etc`, `/usr`, service
  home directories) are skipped and a warning is printed with the count.
- `/proc`, `/sys`, `/dev` and `/run` are always pruned automatically — they
  aren't real on-disk structure and walking them is slow/meaningless.
- `--exclude PATTERN` (repeatable) prunes additional paths, relative to
  `<path>` or absolute — e.g. `--exclude '@eaDir' --exclude '#recycle'` for
  Synology's own housekeeping folders.
- `--xdev` keeps the walk on a single filesystem, which is usually what you
  want when scanning `/` so other mounted data volumes aren't swept in
  unintentionally (scan those separately, deliberately).

### `diff <baseline.tsv> <current.tsv> [-o file] [--format text|html]`

Read-only comparison. Prints a category summary to stderr:

- `MISSING` — present in baseline, absent from current
- `EXTRA` — present in current only (not in baseline)
- `TYPE` — same path, different kind (file vs dir vs symlink)
- `PERM` / `OWNER` / `GROUP` / `LINK` — same entry, differing attribute

Pass `-o` to also write the full per-path detail, as plain TSV or a
self-contained HTML table you can open in a browser.

### `align <baseline.tsv> <current.tsv> <target-root> [options]`

Interactively reconciles `<target-root>` (the root that produced
`current.tsv`) towards `baseline.tsv`. Changes are grouped at a high level
so you aren't prompted file-by-file:

- A missing directory subtree is offered as **one** prompt; approving it
  creates the whole subtree (directories + symlinks) with correct
  mode/owner/group. Missing regular files can't be fabricated — they're
  reported with a ready-to-run `rsync -aHAX` command.
- Extra entries (only on the target) are grouped the same way, but are
  **never** touched unless you pass `--allow-delete` — and each subtree is
  still confirmed individually.
- Permission/owner/group drift on entries that exist on both sides is
  grouped by identical `old -> new` change, e.g. "128 items: 644 root:root
  -> 640 root:users — apply to all?".
- Type mismatches (file vs directory at the same path) are only reported;
  they need manual judgement. So are special files (block/char devices,
  sockets, fifos) that are missing on the target — these aren't recreated
  automatically, since "content" doesn't apply to them the way it does to
  a regular file.

When aligning system/root paths, run `align ... --apply` as **root**
(`sudo`) too — `chmod`/`chown` on root-owned or other-user-owned entries
will otherwise fail. A non-root apply run prints a warning up front.

Options:

| flag | effect |
|---|---|
| `--apply` | actually perform changes (default is dry-run / preview only) |
| `--allow-delete` | offer removal of entries that are extra vs. baseline |
| `--yes` | auto-confirm every prompt (non-interactive; use with care) |
| `--log FILE` | audit log path (default `./synoalign-align.log`), appended to only when `--apply` is set |

Every applied action (mkdir, ln, chmod, chown, rm) is appended to the audit
log with a UTC timestamp, so a run can be reviewed or reasoned about
after the fact.

## Notes & limitations

- Requires bash 4+ (associative arrays). DSM's bundled bash qualifies on
  any reasonably current DSM 6/7 release.
- Comparisons are keyed on relative path, and owner/group are compared by
  **name**, not uid/gid — if the two NAS have different local user
  databases, reconcile users/groups first (Control Panel > User & Group)
  or the diff will be dominated by `OWNER`/`GROUP` noise. Entries whose
  user/group name can't be resolved show up with an empty name.
- Filenames containing literal tab or newline characters will break the
  TSV parsing; this is a known limitation of the simple report format.
- `align` never deletes or overwrites file content, and defaults to
  dry-run — nothing is modified on disk until you pass `--apply`.
