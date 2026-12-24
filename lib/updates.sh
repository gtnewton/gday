#!/usr/bin/env bash
# updates.sh — UPDATES tier (CLAUDE.md §6, §11). Reads already-synced package
# state only; MUST NOT synchronise databases (no apt-get update / pacman -Sy /
# dnf makecache). Produces updates.txt: `updates=<n>`, `reboot=<0|1>`
# and `boot=<boot id>`, the boot the reboot flag was read in.

[[ -n ${GDAY_UPDATES_SH:-} ]] && return 0
GDAY_UPDATES_SH=1

# updates::_count_lines — count non-empty lines on stdin.
updates::_count_lines() { grep -c '[^[:space:]]' || true; }

# updates::count — pending update count for the detected PM, or "" if unknown.
updates::count() {
  case ${GDAY_PM:-} in
    apt)
      # Prefer update-notifier's apt-check ("updates;security" on stderr).
      if [[ -z ${GDAY_FIXTURE_DIR:-} ]] && [[ -x /usr/lib/update-notifier/apt-check ]]; then
        local pair
        pair=$(/usr/lib/update-notifier/apt-check 2>&1) || return 0
        printf '%s' "${pair%%;*}"
        return 0
      fi
      # Fallback: simulate the upgrade and count ^Inst lines. Does NOT sync.
      gday::probe apt-check apt-get -s -o Debug::NoLocking=true upgrade \
        | grep -c '^Inst' || true
      ;;
    dnf)
      # `dnf check-update` exits 100 when updates exist; count package rows.
      gday::probe dnf-check-update dnf -q check-update \
        | awk 'NF>=3 && $1 !~ /^(Obsoleting|Last|Security:)/ {n++} END{print n+0}'
      ;;
    pacman)
      # checkupdates (pacman-contrib) uses a temp DB copy — safe, never -Sy.
      command -v checkupdates >/dev/null 2>&1 || [[ -n ${GDAY_FIXTURE_DIR:-} ]] || return 0
      gday::probe checkupdates checkupdates | updates::_count_lines
      ;;
    zypper)
      gday::probe zypper-updates zypper -q list-updates \
        | awk -F'|' '/^v |^i /{n++} END{print n+0}'
      ;;
    *) return 0 ;;
  esac
}

# updates::_flavour <release> — the kernel flavour: everything after the last
# "-" component that starts with a digit. 6.8.0-40-generic ⇒ generic,
# 6.12.122+deb13-cloud-amd64 ⇒ cloud-amd64, 6.6.10-1-lts ⇒ lts; empty for
# Fedora (…-301.fc41.x86_64) and Arch's default kernel (6.12.1-arch1-1).
updates::_flavour() {
  local rest=$1 part flavour=''
  while [[ -n $rest ]]; do
    part=${rest%%-*}
    if [[ $part == [0-9]* ]]; then flavour=''; else flavour+="${flavour:+-}$part"; fi
    if [[ $rest == *-* ]]; then rest=${rest#*-}; else rest=''; fi
  done
  printf '%s' "$flavour"
}

# updates::_newer_kernel — true if an installed kernel is newer than the
# running one. Only the running kernel's own flavour counts, so linux-lts
# beside linux (or cloud beside amd64) is not a pending reboot. Kernel images
# only: a bare /lib/modules/<release> directory often outlives its package.
# Cannot see a rebuild that keeps the same release string.
updates::_newer_kernel() {
  local root=${GDAY_FIXTURE_DIR:-} running flavour f v newest
  running=$(gday::probe uname uname -r)
  [[ -n $running ]] || return 1
  flavour=$(updates::_flavour "$running")
  local -a releases=("$running")
  for f in "$root"/boot/vmlinuz-[0-9]* "$root"/lib/modules/*/vmlinuz; do
    [[ -e $f ]] || continue            # unmatched glob, dangling symlink
    if [[ $f == */vmlinuz ]]; then v=${f%/vmlinuz}; v=${v##*/}; else v=${f##*/vmlinuz-}; fi
    if [[ $(updates::_flavour "$v") == "$flavour" ]]; then releases+=("$v"); fi
  done
  newest=$(printf '%s\n' "${releases[@]}" | sort -V | tail -n 1)
  [[ $newest != "$running" ]]
}

# updates::reboot_required — 1 if a reboot is pending, else 0.
updates::reboot_required() {
  # Ubuntu, and Debian where unattended-upgrades' kernel hook writes it: a flag.
  if [[ -e ${GDAY_FIXTURE_DIR:-/run}/reboot-required ]]; then printf '1'; return 0; fi
  # Fedora: needs-restarting -r exits 1 when a reboot is advised.
  if [[ -z ${GDAY_FIXTURE_DIR:-} ]] && command -v needs-restarting >/dev/null 2>&1; then
    needs-restarting -r >/dev/null 2>&1 || { printf '1'; return 0; }
  fi
  # Everywhere else, including a Debian machine where nothing writes the flag.
  if updates::_newer_kernel; then printf '1'; else printf '0'; fi
}

# --- unattended-upgrades (Debian/Ubuntu) -------------------------------------
# Read live by the assemble tier: one small log scan and a stamp's mtime.

# updates::_auto_limit — seconds after which a missing run is overdue: the
# configured interval plus a day. Nothing when unattended upgrades are not
# installed or not enabled.
updates::_auto_limit() {
  [[ -n ${GDAY_FIXTURE_DIR:-} ]] || command -v unattended-upgrade >/dev/null 2>&1 || return 0
  local v
  v=$(gday::probe apt-periodic apt-config dump APT::Periodic::Unattended-Upgrade)
  v=${v#*\"}; v=${v%%\"*}
  case $v in
    ''|0) return 0 ;;
    *[!0-9]*) printf '%d' $(( 2 * 86400 )) ;;        # "always", "12h", …
    *) printf '%d' $(( (10#$v + 1) * 86400 )) ;;
  esac
}

# updates::_auto_parse — the last real run in an unattended-upgrades log on
# stdin, as "<state>|<YYYY-MM-DD HH:MM:SS>|<count>|<held package names>".
# state: ok, failed, unfinished. Three things that look wrong but aren't:
# a block with no outcome at all is a --download-only pass (skipped); a run
# that only removes old kernels plans an empty list and never says "All
# upgrades installed"; "can not send mail" is an ERROR about the report.
updates::_auto_parse() {
  awk '
    function finish() {
      if (ts == "") return
      if (err)                    st = "failed"
      else if (done)              st = "ok"
      else if (planned && n == 0) st = "ok"
      else if (planned)           st = "unfinished"
      else return
      last = st "|" ts "|" n "|" held
    }
    !/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] / || $3 == "DEBUG" { next }
    /Starting unattended upgrades script/ {
      finish(); ts = $1 " " substr($2, 1, 8); err = done = planned = n = 0; held = ""; next
    }
    /Packages that will be upgraded:/ {
      planned = 1; s = $0; sub(/.*Packages that will be upgraded:/, "", s); n = split(s, a, " "); next
    }
    /All upgrades installed/ || /No packages found that can be upgraded/ { done = 1; next }
    / has conffile prompt and needs to be upgraded manually/ {
      s = $0; sub(/.*Package /, "", s); sub(/ has conffile.*/, "", s)
      if (index(" " held " ", " " s " ") == 0) held = held (held == "" ? "" : " ") s
      next
    }
    $3 == "ERROR" && !/send mail/ { err = 1 }
    END { finish(); if (last != "") print last }
  '
}

# updates::_auto_last — updates::_auto_parse over the real log (root-only
# directory; nothing when unreadable), falling back to the rotated one so the
# monthly rotation doesn't blank the row until the next run.
updates::_auto_last() {
  if [[ -n ${GDAY_FIXTURE_DIR:-} ]]; then
    gday::probe uu-log cat | updates::_auto_parse
    return 0
  fi
  local log=/var/log/unattended-upgrades/unattended-upgrades.log out=''
  if [[ -r $log ]]; then out=$(updates::_auto_parse < "$log"); fi
  if [[ -z $out && -r $log.1.gz ]]; then
    out=$(gzip -dc "$log.1.gz" 2>/dev/null | updates::_auto_parse) || out=''
  fi
  printf '%s' "$out"
}

# updates::auto — "<state>|<YYYY-MM-DD HH:MM>|<count>|<held names>", or
# nothing when unattended upgrades aren't enabled. Adds to _auto_parse:
# running (unfinished, but started under 2 h ago), stale and never. count is
# empty when only the stamp file is readable (not root).
updates::auto() {
  local limit now up last state='' when='' count='' held='' epoch='' stamp=''
  limit=$(updates::_auto_limit)
  [[ -n $limit ]] || return 0
  now=${GDAY_NOW:-$(printf '%(%s)T' -1)}
  last=$(updates::_auto_last)
  if [[ -n $last ]]; then
    IFS='|' read -r state when count held <<< "$last"
    epoch=$(date -d "$when" +%s 2>/dev/null) || epoch=''
  fi
  if [[ -n ${GDAY_FIXTURE_DIR:-} ]]; then
    stamp=$(gday::probe uu-stamp cat)
  else
    stamp=$(stat -c %Y /var/lib/apt/periodic/unattended-upgrades-stamp 2>/dev/null) || stamp=''
  fi
  [[ $stamp =~ ^[0-9]+$ ]] || stamp=''
  if [[ -z $epoch ]]; then
    state=ok; epoch=$stamp; count=''; held=''
  fi

  # Overdue only counts once the machine has been up long enough for its
  # Persistent= timer to catch up; otherwise every boot after a long weekend
  # would start with a false alarm.
  up=$(os::_uptime_seconds)
  local settled=0 newest=${epoch:-0}
  if [[ $up =~ ^[0-9]+$ ]] && (( up >= 7200 )); then settled=1; fi
  if [[ -n $stamp ]] && (( stamp > newest )); then newest=$stamp; fi
  if (( newest == 0 )); then
    if (( settled )); then printf 'never|||'; fi
    return 0
  fi
  if (( now - newest > limit )); then
    if (( settled )); then state=stale; epoch=$newest; fi
  elif [[ $state == unfinished ]] && (( now - epoch < 7200 )); then
    state=running
  fi
  printf '%s|%s|%s|%s' "$state" "$(date -d "@$epoch" '+%Y-%m-%d %H:%M')" "$count" "$held"
}

# gday::build_updates — write updates.txt for the updates tier.
gday::build_updates() {
  # gday::detect/mkdir isolated via gday::_emit (§5) — same reasoning as
  # gday::build_static: a bare failure here would abort this whole function
  # under `set -e` before ever attempting the updates probe below.
  gday::_emit gday::detect
  gday::_emit mkdir -p "$GDAY_VAR"
  local count reboot boot tmp
  count=$(updates::count 2>/dev/null) || count=''
  count=${count//[![:digit:]]/}
  reboot=$(updates::reboot_required 2>/dev/null) || reboot=0
  boot=$(gday::read_proc boot-id /proc/sys/kernel/random/boot_id) || boot=''
  tmp=$(mktemp "${GDAY_VAR}/.updates.XXXXXX") || return 1
  printf 'updates=%s\nreboot=%s\nboot=%s\n' "$count" "$reboot" "$boot" > "$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$GDAY_VAR/updates.txt"
}
