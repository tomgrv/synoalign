#!/usr/bin/env bash
#
# synoalign - capture, compare, and realign filesystem structure/permissions
#             between two Synology NAS units.
#
# Usage:
#   synoalign.sh scan  <path> [-o report.tsv] [--exclude PATTERN ...] [--xdev]
#   synoalign.sh diff  <baseline.tsv> <current.tsv> [-o diff.tsv] [--format text|html]
#   synoalign.sh align <baseline.tsv> <current.tsv> <target-root> [--apply] [--allow-delete] [--yes]
#
# Typical workflow:
#   1. On the NEW nas:  ./synoalign.sh scan /volume1/shared -o new.tsv
#   2. Copy new.tsv to the OLD nas (scp/rsync).
#   3. On the OLD nas:  ./synoalign.sh scan /volume1/shared -o old.tsv
#   4. Still on OLD nas: ./synoalign.sh diff new.tsv old.tsv
#   5. Still on OLD nas: ./synoalign.sh align new.tsv old.tsv /volume1/shared
#
# align only ever touches structure/permissions/ownership. It never invents file
# CONTENT: entries that are missing entirely on the target are reported with a
# suggested rsync command instead of being silently skipped.
#
# Works on root/system paths too (e.g. "/" or "/etc"), not just data shares:
# run as root/sudo for accurate ownership and to touch root-owned entries,
# /proc, /sys, /dev and /run are always pruned automatically, and --exclude /
# --xdev are available to keep a root scan scoped to what actually matters.

set -euo pipefail

SCRIPT_NAME=$(basename "$0")
FORMAT_TAG="#synoalign-scan v1"

if ((BASH_VERSINFO[0] < 4)); then
  echo "error: $SCRIPT_NAME requires bash 4+ (found ${BASH_VERSION})" >&2
  exit 1
fi

usage() {
  cat <<EOF
$SCRIPT_NAME - compare & realign filesystem structure/rights/owners between two Synology NAS

Commands:
  scan  <path> [-o file] [--exclude PATTERN ...] [--xdev]
                                                capture tree/perms/owners under <path>
                                                (works on system/root paths too, e.g. "/";
                                                run as root/sudo for a complete capture)
  diff  <baseline.tsv> <current.tsv> [-o file] [--format text|html]
                                                summarize differences between two scans
  align <baseline.tsv> <current.tsv> <target-root> [--apply] [--allow-delete] [--yes]
                                                interactively bring target-root in line
                                                with baseline (dry-run unless --apply)

Run '$SCRIPT_NAME <command> -h' for command-specific help.
EOF
}

# ---------------------------------------------------------------------------
# scan
# ---------------------------------------------------------------------------

scan_usage() {
  cat <<EOF
Usage: $SCRIPT_NAME scan <path> [-o report.tsv] [--exclude PATTERN ...] [--xdev]

Walks <path> and records, for every entry: type, permission bits, uid/user,
gid/group, size and (for symlinks) link target. Output is a sorted TSV with a
small header. Write it to a file (-o) so it can be copied to the other NAS.

To scan root/system paths (e.g. "/" or "/etc"), run this as root (or via
sudo) so ownership and restrictive (700/600, root-owned) entries are read
correctly. Virtual/pseudo mounts (/proc, /sys, /dev, /run) are always
pruned automatically since they aren't real on-disk structure. Use
--exclude to prune additional paths (repeatable, relative to <path> or
absolute, e.g. --exclude '@eaDir' --exclude '#recycle'), and --xdev to
stay on a single filesystem (recommended when scanning "/" so other
mounted volumes aren't swept in unintentionally).
EOF
}

cmd_scan() {
  local root="" out="" xdev=0
  local excludes=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -o|--output) out="$2"; shift 2 ;;
      --exclude) excludes+=("$2"); shift 2 ;;
      --xdev) xdev=1; shift ;;
      -h|--help) scan_usage; return 0 ;;
      *) root="$1"; shift ;;
    esac
  done

  if [[ -z "$root" ]]; then
    echo "error: scan requires a path" >&2
    scan_usage
    return 1
  fi
  root="${root%/}"
  [[ -z "$root" ]] && root="/"
  if [[ ! -d "$root" ]]; then
    echo "error: not a directory: $root" >&2
    return 1
  fi

  if [[ "$EUID" -ne 0 ]]; then
    echo "warning: not running as root; restricted/root-owned entries may be skipped or mis-read. Re-run with sudo for a complete, accurate scan (especially on system paths)." >&2
  fi

  # prefix length to strip from find's full paths to get a report-relative path
  local striplen
  if [[ "$root" == "/" ]]; then striplen=1; else striplen=$(( ${#root} + 1 )); fi

  local dest="${out:-/dev/stdout}"

  # join root + a relative subpath without doubling the slash when root is "/"
  local root_prefix="$root/"
  [[ "$root" == "/" ]] && root_prefix="/"

  # always prune common Linux pseudo-filesystems; never meaningful on-disk structure
  local prune_paths=("${root_prefix}proc" "${root_prefix}sys" "${root_prefix}dev" "${root_prefix}run")
  local p
  for p in "${excludes[@]}"; do
    if [[ "$p" == /* ]]; then prune_paths+=("$p"); else prune_paths+=("${root_prefix}${p}"); fi
  done

  local find_args=("$root")
  if [[ "$xdev" -eq 1 ]]; then find_args+=(-xdev); fi
  local prune_expr=()
  for p in "${prune_paths[@]}"; do prune_expr+=(-path "$p" -o); done
  unset 'prune_expr[${#prune_expr[@]}-1]'   # drop trailing -o
  find_args+=("(" "${prune_expr[@]}" ")" -prune -o -mindepth 1 -printf '%y\t%m\t%U\t%u\t%G\t%g\t%s\t%l\t%p\n')

  local errfile
  errfile=$(mktemp)

  {
    echo "$FORMAT_TAG"
    echo "#root=$root"
    echo "#host=$(hostname 2>/dev/null || echo unknown)"
    echo "#generated=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    set +o pipefail
    find "${find_args[@]}" 2> "$errfile" \
      | awk -F'\t' -v striplen="$striplen" '
          {
            path = substr($9, striplen + 1)
            link = ($8 == "") ? "-" : $8
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $1,$2,$3,$4,$5,$6,$7,link,path
          }' \
      | sort -t $'\t' -k9,9
    set -o pipefail
  } > "$dest"

  local denied
  denied=$(grep -c 'Permission denied' "$errfile" || true)
  if [[ "$denied" -gt 0 ]]; then
    echo "warning: $denied path(s) skipped due to permission denied (run as root/sudo for a complete scan)" >&2
  fi
  local other_errs
  other_errs=$(grep -vc 'Permission denied' "$errfile" || true)
  if [[ "$other_errs" -gt 0 ]]; then
    echo "warning: find reported $other_errs other error(s), see below:" >&2
    grep -v 'Permission denied' "$errfile" >&2 || true
  fi
  rm -f "$errfile"

  if [[ -n "$out" ]]; then
    local n
    n=$(grep -vc '^#' "$out" || true)
    echo "scan complete: $n entries written to $out" >&2
  fi
}

# ---------------------------------------------------------------------------
# shared: load a report into the global associative arrays, tagged B or C
# ---------------------------------------------------------------------------

declare -A R_TYPE=() R_MODE=() R_UID=() R_USER=() R_GID=() R_GROUP=() R_SIZE=() R_LINK=()
declare -A R_ROOT=() R_HOST=()

load_report() {
  local file="$1" tag="$2"
  [[ -f "$file" ]] || { echo "error: no such file: $file" >&2; exit 1; }
  local header_ok=0
  while IFS=$'\t' read -r a b c d e f g h i; do
    if [[ "$a" == "$FORMAT_TAG" ]]; then header_ok=1; continue; fi
    if [[ "$a" == \#root=* ]]; then R_ROOT[$tag]="${a#\#root=}"; continue; fi
    if [[ "$a" == \#host=* ]]; then R_HOST[$tag]="${a#\#host=}"; continue; fi
    if [[ "$a" == \#* ]]; then continue; fi
    [[ -z "$a" ]] && continue
    local key="${tag}|${i}"
    R_TYPE[$key]=$a; R_MODE[$key]=$b; R_UID[$key]=$c; R_USER[$key]=$d
    R_GID[$key]=$e; R_GROUP[$key]=$f; R_SIZE[$key]=$g; R_LINK[$key]=$h
  done < "$file"
  if [[ "$header_ok" -ne 1 ]]; then
    echo "warning: $file does not look like a synoalign scan (missing header)" >&2
  fi
}

all_paths_sorted() {
  local f1="$1" f2="$2"
  { grep -v '^#' "$f1" 2>/dev/null | cut -f9; grep -v '^#' "$f2" 2>/dev/null | cut -f9; } \
    | sort -u
}

# category for a single path, given it's loaded into R_* under tags B and C
diff_category() {
  local path="$1"
  local bkey="B|$path" ckey="C|$path"
  local inB=0 inC=0
  [[ -n "${R_TYPE[$bkey]+x}" ]] && inB=1
  [[ -n "${R_TYPE[$ckey]+x}" ]] && inC=1

  if [[ $inB -eq 1 && $inC -eq 0 ]]; then echo "MISSING"; return; fi
  if [[ $inB -eq 0 && $inC -eq 1 ]]; then echo "EXTRA"; return; fi

  if [[ "${R_TYPE[$bkey]}" != "${R_TYPE[$ckey]}" ]]; then echo "TYPE"; return; fi

  local tags=()
  [[ "${R_MODE[$bkey]}" != "${R_MODE[$ckey]}" ]] && tags+=("PERM")
  local buser="${R_USER[$bkey]}" cuser="${R_USER[$ckey]}"
  [[ "$buser" != "$cuser" ]] && tags+=("OWNER")
  local bgroup="${R_GROUP[$bkey]}" cgroup="${R_GROUP[$ckey]}"
  [[ "$bgroup" != "$cgroup" ]] && tags+=("GROUP")
  if [[ "${R_TYPE[$bkey]}" == "l" && "${R_LINK[$bkey]}" != "${R_LINK[$ckey]}" ]]; then
    tags+=("LINK")
  fi

  if [[ ${#tags[@]} -eq 0 ]]; then
    echo "OK"
  else
    local IFS=,
    echo "${tags[*]}"
  fi
}

# ---------------------------------------------------------------------------
# diff
# ---------------------------------------------------------------------------

diff_usage() {
  cat <<EOF
Usage: $SCRIPT_NAME diff <baseline.tsv> <current.tsv> [-o file] [--format text|html]

Compares two scan reports. baseline is normally the new NAS, current the old
one. Prints a category summary to stdout; pass -o to also write the full
per-path detail (text or html) to a file.
EOF
}

cmd_diff() {
  local baseline="" current="" out="" fmt="text"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -o|--output) out="$2"; shift 2 ;;
      --format) fmt="$2"; shift 2 ;;
      -h|--help) diff_usage; return 0 ;;
      *)
        if [[ -z "$baseline" ]]; then baseline="$1"
        elif [[ -z "$current" ]]; then current="$1"
        else echo "error: unexpected argument: $1" >&2; return 1; fi
        shift ;;
    esac
  done
  [[ -z "$baseline" || -z "$current" ]] && { diff_usage; return 1; }

  load_report "$baseline" B
  load_report "$current" C

  declare -A counts=()
  local rows=()
  local path cat
  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    cat=$(diff_category "$path")
    [[ "$cat" == "OK" ]] && continue
    counts[$cat]=$(( ${counts[$cat]:-0} + 1 ))
    rows+=("$cat"$'\t'"$path")
  done < <(all_paths_sorted "$baseline" "$current")

  {
    echo "baseline: ${R_ROOT[B]:-?} (host ${R_HOST[B]:-?})"
    echo "current:  ${R_ROOT[C]:-?} (host ${R_HOST[C]:-?})"
    echo
    echo "Summary:"
    if [[ ${#counts[@]} -eq 0 ]]; then
      echo "  no differences found"
    else
      for cat in "${!counts[@]}"; do
        printf '  %-14s %d\n' "$cat" "${counts[$cat]}"
      done | sort
    fi
  } >&2

  if [[ -n "$out" ]]; then
    case "$fmt" in
      text)
        {
          printf 'category\tpath\tbaseline_mode\tbaseline_owner\tbaseline_group\tcurrent_mode\tcurrent_owner\tcurrent_group\n'
          for row in "${rows[@]}"; do
            cat="${row%%$'\t'*}"; path="${row#*$'\t'}"
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
              "$cat" "$path" \
              "${R_MODE[B|$path]:-}" "${R_USER[B|$path]:-}" "${R_GROUP[B|$path]:-}" \
              "${R_MODE[C|$path]:-}" "${R_USER[C|$path]:-}" "${R_GROUP[C|$path]:-}"
          done
        } > "$out"
        ;;
      html)
        write_html_report "$out" "${rows[@]}"
        ;;
      *)
        echo "error: unknown format: $fmt" >&2; return 1 ;;
    esac
    echo "full report written to $out" >&2
  fi
}

write_html_report() {
  local out="$1"; shift
  local rows=("$@")
  {
    echo "<!doctype html><meta charset='utf-8'><title>synoalign diff report</title>"
    echo "<style>body{font-family:sans-serif;margin:2rem} table{border-collapse:collapse;width:100%} td,th{border:1px solid #ccc;padding:4px 8px;font-size:13px} th{background:#eee;text-align:left} tr:nth-child(even){background:#fafafa} .MISSING{color:#a15c00} .EXTRA{color:#a10000} .TYPE{color:#7a00a1}</style>"
    echo "<h1>synoalign diff report</h1>"
    echo "<p>baseline: ${R_ROOT[B]:-?} (${R_HOST[B]:-?}) &mdash; current: ${R_ROOT[C]:-?} (${R_HOST[C]:-?})</p>"
    echo "<table><tr><th>category</th><th>path</th><th>baseline</th><th>current</th></tr>"
    local row cat path
    for row in "${rows[@]}"; do
      cat="${row%%$'\t'*}"; path="${row#*$'\t'}"
      printf '<tr><td class="%s">%s</td><td>%s</td><td>%s:%s %s</td><td>%s:%s %s</td></tr>\n' \
        "$cat" "$cat" "$(html_escape "$path")" \
        "${R_USER[B|$path]:-}" "${R_GROUP[B|$path]:-}" "${R_MODE[B|$path]:-}" \
        "${R_USER[C|$path]:-}" "${R_GROUP[C|$path]:-}" "${R_MODE[C|$path]:-}"
    done
    echo "</table>"
  } > "$out"
}

html_escape() {
  local s="$1"
  s="${s//&/&amp;}"; s="${s//</&lt;}"; s="${s//>/&gt;}"
  echo "$s"
}

# ---------------------------------------------------------------------------
# align
# ---------------------------------------------------------------------------

align_usage() {
  cat <<EOF
Usage: $SCRIPT_NAME align <baseline.tsv> <current.tsv> <target-root> [options]

Interactively brings <target-root> (already scanned into current.tsv) in line
with baseline.tsv. Dry-run by default: nothing is changed unless --apply is
given. Actions are grouped at a high level (whole missing/extra subtrees,
identical permission/owner/group fixes) so you are not prompted file by file.

Options:
  --apply          actually perform changes (default: dry-run, show only)
  --allow-delete   allow offering deletion of entries extra to baseline
  --yes            auto-confirm every prompt (use with care)
  --log FILE       append a timestamped audit log of applied actions (default: ./synoalign-align.log)

Note: align never fabricates file content. Entries missing entirely on the
target are reported with a suggested rsync command instead of being created.
EOF
}

ALIGN_APPLY=0
ALIGN_ALLOW_DELETE=0
ALIGN_YES=0
ALIGN_LOG="./synoalign-align.log"
TARGET_ROOT=""

log_action() {
  [[ "$ALIGN_APPLY" -eq 1 ]] || return 0
  printf '%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >> "$ALIGN_LOG"
}

confirm() {
  local prompt="$1"
  [[ "$ALIGN_YES" -eq 1 ]] && return 0
  local reply
  read -r -p "$prompt [y/N/q] " reply
  case "$reply" in
    [Yy]*) return 0 ;;
    [Qq]*) echo "aborted by user" >&2; exit 130 ;;
    *) return 1 ;;
  esac
}

# apply mode/owner/group of baseline entry at $path onto $TARGET_ROOT/$path
apply_attrs() {
  local path="$1"
  local bkey="B|$path"
  local full="$TARGET_ROOT/$path"
  local mode="${R_MODE[$bkey]}" user="${R_USER[$bkey]}" group="${R_GROUP[$bkey]}"
  if [[ "$ALIGN_APPLY" -eq 1 ]]; then
    chmod "$mode" -- "$full"
    chown "$user:$group" -- "$full"
  fi
  log_action "chmod $mode; chown $user:$group -- $full"
}

# recursively (re)create a baseline subtree rooted at $path under TARGET_ROOT
create_subtree() {
  local path="$1"
  local bkey="B|$path"
  local full="$TARGET_ROOT/$path"
  local type="${R_TYPE[$bkey]}"
  case "$type" in
    d)
      if [[ "$ALIGN_APPLY" -eq 1 ]]; then mkdir -p -- "$full"; fi
      log_action "mkdir -p -- $full"
      apply_attrs "$path"
      ;;
    l)
      if [[ "$ALIGN_APPLY" -eq 1 ]]; then ln -sf -- "${R_LINK[$bkey]}" "$full"; fi
      log_action "ln -s ${R_LINK[$bkey]} -- $full"
      ;;
    f)
      echo "  MANUAL: $path is missing content, suggest:" >&2
      echo "    rsync -aHAX --relative \"${R_ROOT[B]:-<new-nas-root>}/./$path\" \"$TARGET_ROOT/\"" >&2
      log_action "MANUAL-COPY-NEEDED -- $full"
      return
      ;;
    *)
      echo "  MANUAL: $path is a special file (type=$type: block/char device, socket, or fifo)." >&2
      echo "    Not auto-created; recreate manually (mknod/systemd) as root if actually needed." >&2
      log_action "MANUAL-SPECIAL-FILE type=$type -- $full"
      return
      ;;
  esac
  # descend: any baseline path that is a direct child subtree of $path
  local child
  while IFS= read -r child; do
    [[ "$child" == "$path" ]] && continue
    create_subtree "$child"
  done < <(printf '%s\n' "${!R_TYPE[@]}" | sed -n "s/^B|//p" | awk -v p="$path/" 'index($0,p)==1')
}

remove_subtree() {
  local path="$1"
  local full="$TARGET_ROOT/$path"
  if [[ "$ALIGN_APPLY" -eq 1 ]]; then rm -rf -- "$full"; fi
  log_action "rm -rf -- $full"
}

cmd_align() {
  local baseline="" current="" target=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --apply) ALIGN_APPLY=1; shift ;;
      --allow-delete) ALIGN_ALLOW_DELETE=1; shift ;;
      --yes) ALIGN_YES=1; shift ;;
      --log) ALIGN_LOG="$2"; shift 2 ;;
      -h|--help) align_usage; return 0 ;;
      *)
        if [[ -z "$baseline" ]]; then baseline="$1"
        elif [[ -z "$current" ]]; then current="$1"
        elif [[ -z "$target" ]]; then target="$1"
        else echo "error: unexpected argument: $1" >&2; return 1; fi
        shift ;;
    esac
  done
  [[ -z "$baseline" || -z "$current" || -z "$target" ]] && { align_usage; return 1; }
  [[ -d "$target" ]] || { echo "error: not a directory: $target" >&2; return 1; }
  TARGET_ROOT="${target%/}"
  [[ -z "$TARGET_ROOT" ]] && TARGET_ROOT="/"

  if [[ "$ALIGN_APPLY" -eq 0 ]]; then
    echo "*** DRY RUN *** (no changes will be made; pass --apply to actually align)" >&2
  else
    echo "*** APPLY MODE *** actions will be logged to $ALIGN_LOG" >&2
    if [[ "$EUID" -ne 0 ]]; then
      echo "warning: not running as root; chown/chmod on root-owned or other-user-owned entries will fail. Re-run with sudo when aligning system paths." >&2
    fi
  fi

  load_report "$baseline" B
  load_report "$current" C

  # Build category map for every path once (needed for parent-is-missing checks)
  declare -A CATOF=()
  local path
  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    CATOF[$path]=$(diff_category "$path")
  done < <(all_paths_sorted "$baseline" "$current")

  is_missing() { [[ "${CATOF[$1]:-}" == "MISSING" ]]; }
  is_extra()   { [[ "${CATOF[$1]:-}" == "EXTRA" ]]; }
  parent_of()  { local p="$1"; [[ "$p" == */* ]] && echo "${p%/*}" || echo ""; }

  echo >&2
  echo "== Missing entries (present on baseline, absent on target) ==" >&2
  for path in "${!CATOF[@]}"; do
    is_missing "$path" || continue
    p=$(parent_of "$path")
    [[ -n "$p" ]] && is_missing "$p" && continue   # handled via ancestor batch
    n=$(printf '%s\n' "${!CATOF[@]}" | awk -v pre="$path/" 'index($0,pre)==1' | wc -l)
    if confirm "create '$path' (${R_TYPE[B|$path]}, and $n descendant(s) if any)?"; then
      create_subtree "$path"
    fi
  done

  echo >&2
  echo "== Extra entries (present on target only) ==" >&2
  if [[ "$ALIGN_ALLOW_DELETE" -ne 1 ]]; then
    echo "  (skipped: pass --allow-delete to review these for removal)" >&2
  else
    for path in "${!CATOF[@]}"; do
      is_extra "$path" || continue
      p=$(parent_of "$path")
      [[ -n "$p" ]] && is_extra "$p" && continue
      n=$(printf '%s\n' "${!CATOF[@]}" | awk -v pre="$path/" 'index($0,pre)==1' | wc -l)
      if confirm "DELETE '$path' and $n descendant(s) from target (not in baseline)?"; then
        remove_subtree "$path"
      fi
    done
  fi

  echo >&2
  echo "== Type mismatches (needs manual attention) ==" >&2
  for path in "${!CATOF[@]}"; do
    [[ "${CATOF[$path]}" == "TYPE" ]] || continue
    echo "  $path: baseline=${R_TYPE[B|$path]} current=${R_TYPE[C|$path]}" >&2
  done

  echo >&2
  echo "== Permission / ownership differences (existing entries) ==" >&2
  declare -A GROUP_MEMBERS=()   # signature -> space separated paths
  for path in "${!CATOF[@]}"; do
    cat="${CATOF[$path]}"
    case "$cat" in
      *PERM*|*OWNER*|*GROUP*)
        sig="$cat|${R_MODE[B|$path]}|${R_USER[B|$path]}|${R_GROUP[B|$path]}|<-|${R_MODE[C|$path]}|${R_USER[C|$path]}|${R_GROUP[C|$path]}"
        GROUP_MEMBERS[$sig]+="$path"$'\n'
        ;;
    esac
  done
  for sig in "${!GROUP_MEMBERS[@]}"; do
    IFS='|' read -r cat bmode buser bgroup _ cmode cuser cgroup <<< "$sig"
    members="${GROUP_MEMBERS[$sig]}"
    count=$(printf '%s' "$members" | grep -c . || true)
    echo "  [$cat] $count item(s): $cmode $cuser:$cgroup  ->  $bmode $buser:$bgroup" >&2
    if confirm "  apply this change to all $count item(s)?"; then
      while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        apply_attrs "$path"
      done <<< "$members"
    fi
  done

  echo >&2
  echo "done." >&2
  [[ "$ALIGN_APPLY" -eq 1 ]] && echo "audit log: $ALIGN_LOG" >&2
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
  local cmd="${1:-}"
  [[ -z "$cmd" ]] && { usage; exit 1; }
  shift || true
  case "$cmd" in
    scan) cmd_scan "$@" ;;
    diff) cmd_diff "$@" ;;
    align) cmd_align "$@" ;;
    -h|--help) usage ;;
    *) echo "error: unknown command: $cmd" >&2; usage; exit 1 ;;
  esac
}

main "$@"
