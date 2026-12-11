#!/usr/bin/env bash
# push.sh — copy this working tree to a remote machine over sftp, ready for
# `sudo ./install.sh` there. Copies what git would ship: tracked files plus
# untracked ones not gitignored (so uncommitted work goes too; planning/,
# STATE.md and other ignored files never do).
#
# Usage:
#   ./push.sh [--dry-run] [user@]host:path
#   ./push.sh [--dry-run] sftp://[user@]host[:port]/path
#
# <path> is the directory the tree lands in (created if missing, parents
# too); relative paths are relative to the remote login directory. Files are
# overwritten in place; files deleted locally are NOT removed remotely —
# sftp has no sync mode. Push to a fresh path if that matters.
#
# Needs key-based (or agent) auth: sftp -b runs in batch mode, which never
# prompts for a password.
set -euo pipefail

usage() { sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
die()   { printf 'push.sh: %s\n' "$*" >&2; exit 1; }

dry_run=0 target=''
for arg in "$@"; do
  case $arg in
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    -*)        die "unknown option: $arg" ;;
    *)         [[ -z $target ]] || die 'one destination only'; target=$arg ;;
  esac
done
[[ -n $target ]] || { usage >&2; exit 2; }

# ── Parse the destination ────────────────────────────────────────────────────
host='' port='' path=''
if [[ $target == sftp://* ]]; then
  rest=${target#sftp://}
  hostport=${rest%%/*}
  [[ $rest == */* ]] && path=/${rest#*/}
  if [[ $hostport =~ ^(.+):([0-9]+)$ ]]; then
    host=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]}
  else
    host=$hostport
  fi
elif [[ $target == *:* ]]; then
  host=${target%%:*} path=${target#*:}
else
  die "destination must be [user@]host:path or sftp://[user@]host[:port]/path"
fi
path=${path%/}
[[ -n $host ]]                       || die 'no host in destination'
[[ -n $path && $path != / ]]         || die 'no remote path in destination (refusing /)'
[[ $host != -* ]]                    || die "bad host: $host"
# sftp batch commands take double-quoted paths; refuse what that can't carry.
[[ $path != *'"'* && $path != *$'\n'* && $path != *\\* ]] \
  || die 'remote path may not contain ", \ or a newline'

# ── Stage the tree ───────────────────────────────────────────────────────────
here=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)
command -v git  >/dev/null 2>&1 || die 'git not found'
command -v sftp >/dev/null 2>&1 || die 'sftp not found'
git -C "$here" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$here is not a git work tree"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

mapfile -d '' files < <(git -C "$here" ls-files -z --cached --others --exclude-standard)
(( ${#files[@]} )) || die 'nothing to push'
n=0
for f in "${files[@]}"; do
  [[ -e $here/$f ]] || continue        # tracked but deleted in the work tree
  [[ $f == .* || $f == */.* ]] && continue   # dotfiles (.gitignore) aren't needed remotely
  mkdir -p "$stage/$(dirname "$f")"
  cp -p -- "$here/$f" "$stage/$f"
  n=$(( n + 1 ))
done

# ── sftp batch ───────────────────────────────────────────────────────────────
# Create each path component ('-' = ignore "already exists"), cd in, then
# upload the staged entries into it. `put -r dir` into an existing remote dir
# merges; -p keeps modes, so gday/install.sh stay executable.
batch="$stage.batch"
trap 'rm -rf "$stage" "$batch"' EXIT
{
  acc=''
  if [[ $path == /* ]]; then lead=/; else lead=''; fi
  IFS=/ read -ra parts <<< "${path#/}"
  for p in "${parts[@]}"; do
    [[ -n $p ]] || continue
    if [[ -z $acc ]]; then acc=$lead$p; else acc=$acc/$p; fi
    printf -- '-mkdir "%s"\n' "$acc"
  done
  printf 'cd "%s"\n' "$path"
  printf 'lcd "%s"\n' "$stage"
  printf 'put -rp *\n'
} > "$batch"

sftp_args=(-b "$batch")
[[ -n $port ]] && sftp_args+=(-P "$port")

printf 'push.sh: %d files → %s:%s\n' "$n" "$host" "$path"
if (( dry_run )); then
  printf 'push.sh: dry run — would run: sftp %s %s\n' "${sftp_args[*]}" "$host"
  sed 's/^/    /' "$batch"
  exit 0
fi

# The '-mkdir' of an existing directory reports "Failure" though it is
# expected; drop exactly those lines, keep every other error.
errf="$stage.err"
trap 'rm -rf "$stage" "$batch" "$errf"' EXIT
rc=0
sftp "${sftp_args[@]}" "$host" >/dev/null 2>"$errf" || rc=$?
# (sftp ends these lines with CR LF.)
grep -v -E $'^remote mkdir ".*": Failure\r?$' "$errf" >&2 || true
(( rc == 0 )) || die "sftp failed (exit $rc)"

printf 'push.sh: done. On the remote machine:\n'
printf '    cd %q && sudo ./install.sh\n' "$path"
