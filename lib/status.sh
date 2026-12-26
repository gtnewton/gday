#!/usr/bin/env bash
# status.sh — STATUS section (CLAUDE.md §11, §12). Assemble tier. Glyph-flagged
# lines for updates, reboot, failed services and SMART, then user plugins from
# status.d. Every line is isolated; a failure drops only its own line (§5).

[[ -n ${GDAY_STATUS_SH:-} ]] && return 0
GDAY_STATUS_SH=1

# Days of failed update checks before STATUS says so. Shorter gaps (a laptop
# offline for the weekend) are normal and stay silent.
readonly GDAY_UPDATES_FAIL_DAYS=3

# status::updates — from the cached updates count (updates.txt). A failed
# check has no count: no line at first, ⚠️ once it has gone on for
# GDAY_UPDATES_FAIL_DAYS, or brief would say "All clear" indefinitely.
status::updates() {
  [[ -r $GDAY_VAR/updates.txt ]] || return 0
  local line count='' failing='' now
  while IFS= read -r line; do
    case $line in
      updates=*) count=${line#updates=} ;;
      failing=*) failing=${line#failing=} ;;
    esac
  done < "$GDAY_VAR/updates.txt"
  if [[ $count =~ ^[0-9]+$ ]]; then
    if (( count > 0 )); then
      render::status "$GDAY_WARN" "${count} update$([[ $count -ne 1 ]] && printf s) available"
    else
      render::status "$GDAY_OK" 'System up to date'
    fi
    return 0
  fi
  [[ $failing =~ ^[0-9]+$ ]] || return 0
  now=${GDAY_NOW:-$(printf '%(%s)T' -1)}
  if (( now - failing >= GDAY_UPDATES_FAIL_DAYS * 86400 )) && updates::_settled; then
    render::status "$GDAY_WARN" "Update check has been failing since $(date -d "@$failing" '+%Y-%m-%d %H:%M')"
    render::cont '→ journalctl -u gday-updates.service'
  fi
}

# status::auto_update — the last unattended-upgrades run: a plain row when it
# went fine (brief lifts it into its identity rows), a ⚠️ line when it
# failed, stopped part-way, or hasn't happened. Absolute date, never "today":
# the MOTD on disk can be from yesterday until the first refresh after boot.
status::auto_update() {
  local out state when count held text='' n
  out=$(updates::auto)
  [[ -n $out ]] || return 0
  IFS='|' read -r state when count held <<< "$out"
  case $state in
    ok|running)
      if [[ $count == 0 ]]; then text=' · nothing to upgrade'
      elif [[ $count == 1 ]]; then text=' · 1 package upgraded'
      elif [[ -n $count ]]; then text=" · ${count} packages upgraded"; fi
      if [[ $state == running ]]; then text=' · in progress'; fi
      render::row 'Auto-update' "${when}${text}" ;;
    failed)     render::status "$GDAY_WARN" "Auto-update failed · ${when}" ;;
    unfinished) render::status "$GDAY_WARN" "Auto-update did not finish · ${when}" ;;
    stale)      render::status "$GDAY_WARN" "Auto-update has not run since ${when}" ;;
    never)      render::status "$GDAY_WARN" 'Auto-update is enabled but has never run' ;;
  esac
  case $state in
    failed|unfinished) render::cont '→ /var/log/unattended-upgrades/unattended-upgrades.log' ;;
    stale|never)       render::cont '→ systemctl status apt-daily-upgrade.timer' ;;
  esac
  if [[ -n $held ]]; then
    n=$(wc -w <<< "$held")
    render::status "$GDAY_WARN" \
      "Auto-update skipped ${n} package$( (( n == 1 )) || printf s) · config file conflict"
    render::cont '→ sudo apt upgrade'
    render::cont "$held"
  fi
}

# status::reboot — from the cached reboot flag (updates.txt). A flag cached in
# an earlier boot has been dealt with by the reboot since, so it is ignored
# until the hourly tier looks again. Boot ids, not mtimes: a wrong clock at
# boot cannot confuse them. No recorded id (older cache) ⇒ the flag stands.
status::reboot() {
  [[ -r $GDAY_VAR/updates.txt ]] || return 0
  local line reboot=0 boot='' now_boot
  while IFS= read -r line; do
    case $line in
      reboot=*) reboot=${line#reboot=} ;;
      boot=*)   boot=${line#boot=} ;;
    esac
  done < "$GDAY_VAR/updates.txt"
  [[ $reboot == 1 ]] || return 0
  now_boot=$(gday::read_proc boot-id /proc/sys/kernel/random/boot_id)
  if [[ -n $boot && -n $now_boot && $boot != "$now_boot" ]]; then return 0; fi
  render::status "$GDAY_WARN" 'Reboot required'
}

# status::_hint <command> <gloss> — a pointer line with its gloss aligned in a
# column. Padded by character count (render::_len), not printf's %-Ns, which
# pads by bytes and so under-pads anything containing the 3-byte "→".
status::_hint() {
  local cmd=$1 gloss=$2 pad
  pad=$(( 28 - $(render::_len "$cmd") ))
  (( pad < 1 )) && pad=1
  render::cont "${cmd}$(printf '%*s' "$pad" '')${gloss}"
}

# status::_fit <text> — clip a glyph line's text to the 80-column budget
# (indent + 2-cell glyph + 2 spaces before it), with a trailing ellipsis.
status::_fit() {
  local LC_ALL=C.UTF-8 s=$1 max=$(( GDAY_WIDTH - GDAY_INDENT - GDAY_EMOJI_CELLS - 2 ))
  if (( ${#s} > max )); then printf '%s…' "${s:0:max-1}"; else printf '%s' "$s"; fi
}

# status::_unit_msg <reason> <unit> <events> <boots> <oneshot> <result> <desc>
# — the text of a critical/investigate line: what is wrong, then why.
status::_unit_msg() {
  local reason=$1 u=$2 events=$3 boots=$4 oneshot=$5 rtext=$6 desc=$7 where
  case $reason in
    repeated)
      if (( boots > 1 )); then where="on ${boots} boots"; else where='this boot'; fi
      printf '%s keeps failing · %s× %s%s' "$u" "$events" "$where" "${rtext:+ ($rtext)}" ;;
    looping)  printf '%s restarting too often%s' "$u" "${desc:+ · $desc}" ;;
    unknown)  printf '%s failed' "$u" ;;
    *)
      if (( oneshot )); then
        printf '%s failed%s' "$u" "${rtext:+ · $rtext}"
      else
        local why=${desc:-$rtext}
        printf '%s down%s' "$u" "${why:+ · $why}"
      fi ;;
  esac
}

# status::_minor_why <reason> <events> — short note for an informational unit.
status::_minor_why() {
  case $1 in
    gone)       printf 'unit file gone' ;;
    masked)     printf 'masked' ;;
    dependency) printf 'dependency failed' ;;
    disabled)   printf 'not enabled' ;;
    *)          if (( $2 > 1 )); then printf 'failed %s×' "$2"; else printf 'failed once'; fi ;;
  esac
}

# status::_unit_pointers <unit…> — how to find out more. The first pointer is
# the one brief keeps, so with several units it must stand alone
# (`systemctl --failed`, not a `<unit>` placeholder).
status::_unit_pointers() {
  if (( $# == 1 )); then
    render::cont "→ systemctl status $1"
    render::cont "→ journalctl -b -u $1"
  elif (( $# > 1 )); then
    render::cont "→ systemctl --failed"
    status::_hint '→ systemctl status <unit>' 'why it failed + recent log'
    status::_hint '→ journalctl -b -u <unit>' 'full log since boot'
  fi
}

# status::services — failed systemd units, triaged by lib/units.sh. Critical
# (❌) and investigate (⚠️) units get a glyph line each — these reach the
# brief banner. Informational ones share one plain row (full report only),
# so a harmless failure never makes the machine look unhealthy; ignored ones
# are only counted. `reset-failed` is deliberately not suggested: it only
# hides an understood failure until reboot — GDAY_UNITS_IGNORE is the fix.
status::services() {
  command -v systemctl >/dev/null 2>&1 || [[ -n ${GDAY_FIXTURE_DIR:-} ]] || return 0
  local tri sev reason u events boots oneshot rtext desc
  local -a crit=() inv=() glyph_units=() minor=() minor_units=()
  local ignored=0 shown=0 cap=5 total line
  tri=$(units::triage) || tri=''
  while IFS=$'\t' read -r sev reason u events boots oneshot rtext desc; do
    [[ -n $u ]] || continue
    case $sev in
      ignore) ignored=$(( ignored + 1 )) ;;
      critical|investigate)
        line=$(status::_fit "$(status::_unit_msg "$reason" "$u" "$events" "$boots" "$oneshot" "$rtext" "$desc")")
        if [[ $sev == critical ]]; then crit+=("$line"); else inv+=("$line"); fi
        glyph_units+=("$u") ;;
      *)
        minor+=("$u ($(status::_minor_why "$reason" "$events"))")
        minor_units+=("$u") ;;
    esac
  done <<< "$tri"

  total=$(( ${#crit[@]} + ${#inv[@]} ))
  if (( total == 0 && ${#minor[@]} == 0 )); then
    if (( ignored )); then
      render::status "$GDAY_OK" "No failed units needing attention (${ignored} ignored)"
    else
      render::status "$GDAY_OK" 'No failed units'
    fi
    return 0
  fi

  for line in "${crit[@]}"; do
    if (( shown < cap )); then render::status "$GDAY_FAULT" "$line"; fi
    shown=$(( shown + 1 ))
  done
  for line in "${inv[@]}"; do
    if (( shown < cap )); then render::status "$GDAY_WARN" "$line"; fi
    shown=$(( shown + 1 ))
  done
  if (( total > cap )); then
    render::cont "… and $(( total - cap )) more → systemctl --failed"
  fi

  local tail=''
  if (( ignored )); then tail=" · ${ignored} ignored"; fi
  local joined
  joined=$(printf '%s, ' "${minor[@]}"); joined=${joined%, }

  if (( total )); then
    status::_unit_pointers "${glyph_units[@]}"
    if (( ${#inv[@]} )); then
      status::_hint '→ GDAY_UNITS_IGNORE' 'gday.conf: hide a harmless unit'
    fi
    if (( ${#minor[@]} )); then
      render::row 'Also failed' "${joined}${tail}"
    elif (( ignored )); then
      render::row 'Also failed' "${ignored} ignored"
    fi
  else
    render::row 'Failed units' "${joined}${tail}"
    status::_unit_pointers "${minor_units[@]}"
  fi
}

# status::disks — summarise SMART results cached by the static tier (smart.txt:
# one "device: PASSED|WARNING|FAILED" line per disk).
status::disks() {
  [[ -r $GDAY_VAR/smart.txt ]] || return 0
  local line res total=0 bad=0 warn=0
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    res=${line##*:}
    (( total++ ))
    case $res in
      *FAILED*)  (( bad++ )) ;;
      *WARNING*) (( warn++ )) ;;
    esac
  done < "$GDAY_VAR/smart.txt"
  (( total > 0 )) || return 0
  if (( bad > 0 )); then
    render::status "$GDAY_FAULT" "SMART: ${bad} of ${total} disk$([[ $total -ne 1 ]] && printf s) failing"
  elif (( warn > 0 )); then
    render::status "$GDAY_WARN" "SMART: warning on ${warn} of ${total} disk$([[ $total -ne 1 ]] && printf s)"
  else
    render::status "$GDAY_OK" "SMART healthy (${total} disk$([[ $total -ne 1 ]] && printf s))"
  fi
}

# status::_plugin_safe <path> — defense-in-depth (§17): status.d executables
# run with this process's privileges (root, under the shipped systemd
# service). Require the same discipline as sudoers.d — owned by root or the
# invoking user, never group/other-writable — so a local user who somehow got
# write access to the directory or a file in it can't plant or swap a script
# that then runs as root every 5 minutes.
status::_plugin_safe() {
  local path=$1 owner perm
  owner=$(stat -c '%u' "$path" 2>/dev/null) || return 1
  perm=$(stat -c '%a' "$path" 2>/dev/null) || return 1
  [[ $owner == 0 || $owner == "${EUID:-$(id -u)}" ]] || return 1
  (( 8#$perm & 0022 )) && return 1
  return 0
}

# status::plugins — run executables in status.d in filename order; append their
# stdout verbatim (control bytes stripped per line — §17: a plugin reading an
# attacker-influenced log could otherwise carry terminal escape sequences into
# /etc/motd). A plugin that exits non-zero or prints nothing is skipped (§12);
# so is one still running after GDAY_PLUGIN_TIMEOUT seconds, with a warning.
status::plugins() {
  local dir=${GDAY_PLUGIN_DIR:-/etc/gday/status.d}
  [[ -d $dir ]] || return 0
  status::_plugin_safe "$dir" || return 0
  local f out line rc
  for f in "$dir"/*; do
    [[ -f $f && -x $f ]] || continue
    status::_plugin_safe "$f" || continue
    rc=0
    out=$(gday::_timeout "${GDAY_PLUGIN_TIMEOUT:-30}" "$f" 2>/dev/null) || rc=$?
    if (( rc == 124 || rc == 137 )); then
      printf 'gday: warning: plugin timed out: %s\n' "$f" >&2
    fi
    (( rc == 0 )) || continue
    [[ -n $out ]] || continue
    while IFS= read -r line || [[ -n $line ]]; do
      printf '%s\n' "$(render::sanitize "$line")"
    done <<< "$out"
  done
}

# gday::status_section — assemble STATUS.
gday::status_section() {
  render::header '📊' 'STATUS'
  status::updates
  status::auto_update
  status::reboot
  status::services
  status::disks
  status::alerts
  status::plugins
}
