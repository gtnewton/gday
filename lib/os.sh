#!/usr/bin/env bash
# os.sh — OPERATING SYSTEM section (CLAUDE.md §11). Distro + arch, kernel, the
# §10 Desktop line (omitted when headless), uptime and derived boot time.

[[ -n ${GDAY_OS_SH:-} ]] && return 0
GDAY_OS_SH=1

# os::_uptime_seconds — integer uptime seconds from /proc/uptime, or "".
os::_uptime_seconds() {
  local raw
  raw=$(gday::read_proc uptime /proc/uptime)
  [[ -n $raw ]] || return 0
  awk '{printf "%d", $1}' <<< "$raw"
}

# os::distro — "<PRETTY_NAME>[ (rolling)] · <arch>".
os::distro() {
  local line="${GDAY_PRETTY_NAME:-Linux}"
  [[ ${GDAY_ROLLING:-0} -eq 1 ]] && line="${line} (rolling)"
  render::row 'OS' "${line} · ${GDAY_ARCH:-unknown}"
}

# os::kernel — `uname -r`.
os::kernel() {
  local k
  k=$(gday::probe uname uname -r)
  [[ -n $k ]] && render::row 'Kernel' "$k"
}

# os::desktop — installed DE + local seat session; omitted when headless (§10).
os::desktop() {
  [[ ${GDAY_HEADLESS:-1} -eq 0 ]] || return 0
  local de=${GDAY_DE:-} ses=${GDAY_SESSION:-} val=''
  [[ -n $de ]] && val=$de
  [[ -n $ses ]] && val="${val:+$val · }${ses} (seat0)"
  [[ -n $val ]] && render::row 'Desktop' "$val"
}

# os::uptime_str — uptime as "Nd HH:MM", or nothing.
os::uptime_str() {
  local secs
  secs=$(os::_uptime_seconds)
  [[ $secs =~ ^[0-9]+$ ]] || return 0
  printf '%dd %02d:%02d' $(( secs / 86400 )) $(( (secs % 86400) / 3600 )) $(( (secs % 3600) / 60 ))
}

# os::uptime — uptime as "Nd HH:MM" plus the derived boot timestamp.
os::uptime() {
  local secs
  secs=$(os::_uptime_seconds)
  [[ -n $secs ]] || return 0
  render::row 'Uptime' "$(os::uptime_str)"
  local now boot epoch
  now=$(date +%s 2>/dev/null) || return 0
  epoch=$(( now - secs ))
  # GNU date uses -d @epoch; BSD/macOS uses -r epoch. Try both for portability.
  boot=$(date -d "@${epoch}" '+%Y-%m-%d %H:%M' 2>/dev/null) \
    || boot=$(date -r "${epoch}" '+%Y-%m-%d %H:%M' 2>/dev/null) || boot=''
  [[ -n $boot ]] && render::row 'Booted' "$boot"
}

# os::_login_host <user> <tty> <timestamp> <host> — the host to show for a
# login. For a local session the host field is whatever the program wrote
# ("login screen", "tty2", a terminal's junk like "f"), so ask `last -i` for
# the recorded address: loopback, or none at all (0.0.0.0), is "localhost".
# A host that is itself an address is kept: mosh logs "<ip> via mosh [pid]"
# with no address. Unknown address (no -i support) ⇒ <host> unchanged.
os::_login_host() {
  local user=$1 tty=$2 ts=$3 host=$4 addr
  addr=$(gday::probe last-ip last -n 5 -w -i --time-format iso \
    | awk -v u="$user" -v t="$tty" -v ts="$ts" '$1 == u && $2 == t && $4 == ts { print $3; exit }')
  case $addr in
    127.*|::1) host=localhost ;;
    0.0.0.0)
      if ! [[ $host =~ [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ || $host == *:*:* ]]; then host=localhost; fi ;;
  esac
  printf '%s' "$host"
}

# os::last_login — most recent login on this machine, system-wide (§3: never
# personalized to the viewer — that's sshd's PrintLastLog's job, done
# correctly per-session at the actual moment of login; this is a global fact
# like everything else in this section, and always names the account so it
# can't read as "your" login).
#
# `last -w --time-format iso`: -w avoids truncating long host/IPv6 columns
# (default width appends a bare `*` instead, e.g. `fe80::bd3e:ab12*`);
# --time-format iso turns the timestamp into one space-free token instead of
# `Thu Jul  2 11:21` (several tokens), which is what makes the host column
# (empty for local/console logins, otherwise variable-width) unambiguous to
# split on — this is why we don't just parse `last`'s default columns.
os::last_login() {
  local out parsed user tty host ts val date_part
  out=$(gday::probe last last -n 5 -w --time-format iso)
  [[ -n $out ]] || return 0
  # Fields joined with `|`, not a tab: bash `read` always treats tab as IFS
  # *whitespace* regardless of what IFS is set to, collapsing consecutive
  # tabs and silently dropping the empty host field for local/console
  # logins. `|` isn't whitespace, so an empty middle field survives.
  parsed=$(awk '
    /^reboot / || /^shutdown / || /^wtmp begins/ || NF==0 { next }
    {
      user = $1; host = ""; ts = ""
      for (i = 3; i <= NF; i++) {
        if ($i ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T/) { ts = $i; break }
        host = (host == "" ? $i : host " " $i)
      }
      if (ts != "") { printf "%s|%s|%s|%s\n", user, $2, host, ts; exit }
    }
  ' <<< "$out")
  [[ -n $parsed ]] || return 0
  IFS='|' read -r user tty host ts <<< "$parsed"
  [[ -n $user && -n $ts ]] || return 0
  date_part=$(date -d "$ts" '+%Y-%m-%d %H:%M' 2>/dev/null) || return 0
  if [[ -n $host ]]; then
    host=$(os::_login_host "$user" "$tty" "$ts" "$host")
    val="${user} from ${host} · ${date_part}"
  else
    val="${user} · ${date_part}"
  fi
  render::row 'Last login' "$val"
}

# os::logged_in_users — distinct accounts with a logind session of class
# "user" right now (as of this refresh), sorted; "none" when logind answers
# but nobody is logged in; nothing when logind can't be asked (§5: omit).
# System-wide fact, not personalised (§3): the reader's own just-started
# login is usually not in it yet — the footer's timestamp says when it was
# taken. logind, not `who`: utmp double-lists one graphical login (seat0 +
# its tty) and is absent on distros that have dropped utmp. Class filtering
# drops the display manager's greeter and per-user service managers.
os::logged_in_users() {
  local ids out
  ids=$(gday::probe loginctl-sessions loginctl list-sessions --no-legend \
    | awk '$1 ~ /^[[:alnum:]]+$/ {print $1}')
  if [[ -z $ids ]]; then
    # logind present but no sessions ⇒ genuinely nobody.
    # Under the fixture seam, "present" means the fixture exists — never
    # consult the real machine.
    if [[ -n ${GDAY_FIXTURE_DIR:-} ]]; then
      if [[ -r $GDAY_FIXTURE_DIR/loginctl-sessions ]]; then printf 'none'; fi
    elif command -v loginctl >/dev/null 2>&1; then
      printf 'none'
    fi
    return 0
  fi
  local -a idarr
  readarray -t idarr <<< "$ids"
  out=$(gday::probe loginctl-session-users loginctl show-session "${idarr[@]}" -p Name -p Class)
  [[ -n $out ]] || return 0
  # show-session prints one Key=value block per session, blank-line separated;
  # property order within a block is logind's, not ours, so collect per block.
  local names
  names=$(awk -F= '
    /^Name=/  { n = substr($0, 6) }
    /^Class=/ { c = substr($0, 7) }
    /^$/      { if (c == "user" && n != "") print n; n = ""; c = "" }
    END       { if (c == "user" && n != "") print n }
  ' <<< "$out" | sort -u)
  if [[ -z $names ]]; then printf 'none'; return 0; fi
  local -a users
  readarray -t users <<< "$names"
  local max=5 shown
  if (( ${#users[@]} > max )); then
    shown=$(IFS=,; printf '%s' "${users[*]:0:max}")
    printf '%s +%d more' "${shown//,/, }" $(( ${#users[@]} - max ))
  else
    shown=$(IFS=,; printf '%s' "${users[*]}")
    printf '%s' "${shown//,/, }"
  fi
}

# os::logged_in — the "Logged in" row (see os::logged_in_users).
os::logged_in() {
  local v
  v=$(os::logged_in_users)
  if [[ -n $v ]]; then render::row 'Logged in' "$v"; fi
}

# gday::os_section — assemble the OPERATING SYSTEM section.
gday::os_section() {
  render::header '🐧' 'OPERATING SYSTEM'
  os::distro
  os::kernel
  os::desktop
  os::uptime
  os::logged_in
  os::last_login
}
