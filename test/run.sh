#!/usr/bin/env bash
# test/run.sh — smoke-test runner for g’day.
#
# Drives every section against each fixture set under test/fixtures*/,
# plus any test/capture-*/ dirs present. Prints a PASS/FAIL summary;
# exits non-zero if any check fails.
#
# Usage:
#   ./test/run.sh           # all fixture sets
#   ./test/run.sh test/fixtures   # one specific fixture dir
set -euo pipefail

here=$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
gday="$here/gday"

PASS=0; FAIL=0

# ── helpers ──────────────────────────────────────────────────────────────────

ok()   { printf '  ✅  %s\n' "$*"; PASS=$(( PASS + 1 )); }
fail() { printf '  ❌  %s\n' "$*"; FAIL=$(( FAIL + 1 )); }
hdr()  { printf '\n── %s ──\n' "$*"; }

# check <label> <fixture_dir> <env_extras...> -- <expected_patterns...>
# Runs gday (with optional extra env) and greps for each expected pattern.
# A non-empty result that contains all patterns → PASS; else → FAIL.
run_section() {
  local label=$1 fdir=$2; shift 2
  local extra_env=() patterns=() sep=0
  for arg in "$@"; do
    if [[ $arg == '--' ]]; then sep=1; continue; fi
    (( sep )) && patterns+=("$arg") || extra_env+=("$arg")
  done

  local out
  out=$(env GDAY_FIXTURE_DIR="$fdir" "${extra_env[@]+"${extra_env[@]}"}" \
        GDAY_VAR="$tmpdir" "$gday" ${section:+--section "$section"} 2>/dev/null) || true

  if [[ -z $out ]]; then
    fail "$label: empty output"
    return
  fi

  local p ok_=1
  for p in "${patterns[@]}"; do
    if ! grep -qF "$p" <<< "$out" 2>/dev/null; then
      fail "$label: missing «$p»"
      ok_=0
    fi
  done
  if (( ok_ )); then ok "$label"; fi
}

run_assemble() {
  local label=$1 fdir=$2; shift 2
  local patterns=("$@")
  local out
  out=$(env GDAY_FIXTURE_DIR="$fdir" GDAY_VAR="$tmpdir" "$gday" 2>/dev/null) || true
  if [[ -z $out ]]; then fail "$label: empty output"; return; fi
  local p ok_=1
  for p in "${patterns[@]}"; do
    if ! grep -qF "$p" <<< "$out"; then fail "$label: missing «$p»"; ok_=0; fi
  done
  if (( ok_ )); then ok "$label"; fi
}

# ── fixture sets to test ──────────────────────────────────────────────────────

if [[ $# -gt 0 ]]; then
  fixture_dirs=("$@")
else
  fixture_dirs=()
  for d in "$here/test/fixtures" "$here/test/fixtures-degraded" "$here/test"/capture-*/; do
    [[ -d $d ]] && fixture_dirs+=("$d")
  done
fi

# ── run ───────────────────────────────────────────────────────────────────────

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

# Hermetic: never read this machine's installed config, plugins or alerts —
# a local GDAY_SECTIONS or a real status.d plugin would otherwise change
# what every test sees. Individual tests override these explicitly.
export GDAY_CONF=/dev/null
export GDAY_PLUGIN_DIR="$tmpdir/no-plugins"
export GDAY_ALERTS_DIR="$tmpdir/no-alerts"
# The pre-brief-mode suite asserts on the full layout via bare `gday`, which
# previews GDAY_MOTD_STYLE (default brief). Brief-mode tests unset this.
export GDAY_MOTD_STYLE=full

section=''

for fdir in "${fixture_dirs[@]}"; do
  fname=$(basename "$fdir")
  hdr "$fname"

  # Detect PM for this fixture set.
  pm=unknown
  if [[ -r $fdir/os-release ]]; then
    id=$(grep '^ID=' "$fdir/os-release" | cut -d= -f2 | tr -d '"')
    id_like=$(grep '^ID_LIKE=' "$fdir/os-release" | cut -d= -f2 | tr -d '"' || true)
    case "$id $id_like" in
      *ubuntu*|*debian*) pm=apt ;;
      *fedora*|*rhel*|*centos*) pm=dnf ;;
      *arch*)  pm=pacman ;;
      *suse*)  pm=zypper ;;
    esac
  fi

  # ── Full assemble ────────────────────────────────────────────────────────
  section=''
  run_assemble "assemble/full" "$fdir" \
    "HARDWARE" "DISK USAGE" "OPERATING SYSTEM" "STATUS" "g’day" "generated"

  # ── Banner ───────────────────────────────────────────────────────────────
  section=banner
  hostname_val=$(cat "$fdir/hostname" 2>/dev/null || true)
  if [[ -n $hostname_val ]]; then
    run_section "banner/hostname" "$fdir" -- "$hostname_val"
  fi
  if [[ -r $fdir/figlet ]]; then
    run_section "banner/figlet-art" "$fdir" GDAY_FIGLET_FONT=standard -- "$(head -1 "$fdir/figlet" | sed 's/ *$//')"
  fi

  # ── Hardware ─────────────────────────────────────────────────────────────
  section=hardware
  run_section "hardware/header" "$fdir" -- "HARDWARE"
  if [[ -r $fdir/lscpu ]]; then
    # CPU model name (first word of the model line is enough)
    cpu_word=$(grep -i 'model name' "$fdir/lscpu" | head -1 | cut -d: -f2 | awk '{print $1}')
    [[ -n $cpu_word ]] && run_section "hardware/cpu" "$fdir" -- "$cpu_word"
  fi
  if [[ -r $fdir/dmidecode-system ]]; then
    run_section "hardware/system-row" "$fdir" -- "System"
  fi
  if [[ -r $fdir/dmidecode-bios ]]; then
    run_section "hardware/bios-row" "$fdir" -- "BIOS"
  fi
  if [[ -r $fdir/lsblk ]]; then
    run_section "hardware/storage-row" "$fdir" -- "Storage"
  fi

  # ── Network ──────────────────────────────────────────────────────────────
  section=network
  if [[ -r $fdir/ip-route ]]; then
    run_section "network/header" "$fdir" -- "NETWORK"
    run_section "network/interface-row" "$fdir" -- "Interface"
    if [[ -r $fdir/ip-addr-eth0 ]]; then
      run_section "network/ipv4-row" "$fdir" -- "IPv4"
    fi
  else
    # No default-route fixture ⇒ the whole section must be omitted, not just
    # degraded (CLAUDE.md §11/§15: "do not guess").
    out_net=$(env GDAY_FIXTURE_DIR="$fdir" GDAY_VAR="$tmpdir" "$gday" --section network 2>/dev/null) || true
    if [[ -z $out_net ]]; then
      ok "network/omitted-without-default-route"
    else
      fail "network/omitted-without-default-route: expected empty output, got: $out_net"
    fi
  fi

  # ── Disk usage ───────────────────────────────────────────────────────────
  section=disk
  run_section "disk/header" "$fdir" -- "DISK USAGE"
  if [[ -s $fdir/df ]]; then
    # At least one bar should appear (skip if df fixture is empty/absent)
    run_section "disk/bar" "$fdir" -- "▕"
  fi

  # ── OS ───────────────────────────────────────────────────────────────────
  section=os
  run_section "os/header" "$fdir" -- "OPERATING SYSTEM"
  if [[ -r $fdir/os-release ]]; then
    pretty=$(grep '^PRETTY_NAME=' "$fdir/os-release" | cut -d= -f2 | tr -d '"')
    [[ -n $pretty ]] && run_section "os/pretty-name" "$fdir" -- "$pretty"
  fi
  if [[ -r $fdir/uname ]]; then
    kern=$(cat "$fdir/uname")
    [[ -n $kern ]] && run_section "os/kernel" "$fdir" -- "$kern"
  fi
  run_section "os/uptime-row" "$fdir" -- "Uptime"
  if [[ -r $fdir/last ]]; then
    run_section "os/last-login-row" "$fdir" -- "Last login"
  else
    # Degraded fixture set has no `last` data — OS section must still render
    # fine without the row (§5: omit, don't error).
    out_os=$(env GDAY_FIXTURE_DIR="$fdir" GDAY_VAR="$tmpdir" "$gday" --section os 2>/dev/null) || true
    if grep -qF 'OPERATING SYSTEM' <<< "$out_os" && ! grep -qF 'Last login' <<< "$out_os"; then
      ok "os/last-login-omitted-without-fixture"
    else
      fail "os/last-login-omitted-without-fixture"
    fi
  fi

  # ── Status ───────────────────────────────────────────────────────────────
  section=status
  run_section "status/header" "$fdir" -- "STATUS"
  if grep -q 'failed' "$fdir/systemctl-failed" 2>/dev/null && \
     [[ $(wc -l < "$fdir/systemctl-failed") -gt 0 ]]; then
    run_section "status/failed-units" "$fdir" -- ".service"
  fi

  # ── Packages + SMART (both need the static cache) ────────────────────────
  section=packages
  rm -f "$tmpdir/pkgs.txt" "$tmpdir/smart.txt"
  env GDAY_FIXTURE_DIR="$fdir" GDAY_VAR="$tmpdir" "$gday" --static >/dev/null 2>&1 || true
  if [[ -r $tmpdir/pkgs.txt && $(wc -l < "$tmpdir/pkgs.txt") -gt 0 ]]; then
    run_section "packages/count" "$fdir" -- "EXPLICITLY INSTALLED" "Count"
  else
    run_section "packages/header-only" "$fdir" -- "EXPLICITLY INSTALLED"
  fi

  # SMART: if smartctl fixtures exist for this set, the cache should show healthy
  section=status
  if [[ -s $tmpdir/smart.txt ]]; then
    run_section "status/smart-healthy" "$fdir" -- "SMART healthy"
  fi

  # ── Config: GDAY_EMOJI=0 ─────────────────────────────────────────────────
  section=hardware
  run_section "emoji-off/header-plain" "$fdir" 'GDAY_EMOJI=0' -- "HARDWARE"
  # With emoji off, the emoji char should NOT appear in the header line
  out_emoji=$(env GDAY_FIXTURE_DIR="$fdir" GDAY_VAR="$tmpdir" GDAY_EMOJI=0 \
    "$gday" --section hardware 2>/dev/null | head -1) || true
  if ! grep -qF '💻' <<< "$out_emoji" 2>/dev/null; then
    ok "emoji-off/no-emoji-in-header"
  else
    fail "emoji-off/no-emoji-in-header: emoji still present with GDAY_EMOJI=0"
  fi

  # ── Config: GDAY_SECTIONS ────────────────────────────────────────────────
  section=''
  out_sec=$(env GDAY_FIXTURE_DIR="$fdir" GDAY_VAR="$tmpdir" \
    GDAY_SECTIONS='hardware disk' "$gday" 2>/dev/null) || true
  if grep -qF 'HARDWARE' <<< "$out_sec" && grep -qF 'DISK USAGE' <<< "$out_sec"; then
    if ! grep -qF 'OPERATING SYSTEM' <<< "$out_sec" && ! grep -qF 'STATUS' <<< "$out_sec"; then
      ok "sections-filter/only-hardware-disk"
    else
      fail "sections-filter/only-hardware-disk: unexpected sections present"
    fi
  else
    fail "sections-filter/only-hardware-disk: expected sections missing"
  fi

done

# ── Network degradation: speed unreadable (-1, wireless/virtual convention) ──
hdr "network (speed unreadable)"
net_sparse=$(mktemp -d)
cp "$here/test/fixtures/ip-route"              "$net_sparse/"
cp "$here/test/fixtures/ip-addr-eth0"          "$net_sparse/"
cp "$here/test/fixtures/sys-net-eth0-operstate" "$net_sparse/"
cp "$here/test/fixtures/sys-net-eth0-address"   "$net_sparse/"
printf -- '-1\n' > "$net_sparse/sys-net-eth0-speed"   # no sys-net-eth0-duplex either
net_var=$(mktemp -d)
out_net_deg=$(env GDAY_FIXTURE_DIR="$net_sparse" GDAY_VAR="$net_var" "$gday" --section network 2>/dev/null) || true
rm -rf "$net_sparse" "$net_var"
if grep -qF 'Interface' <<< "$out_net_deg" && ! grep -qF 'Speed/Duplex' <<< "$out_net_deg"; then
  ok "network/speed-omitted-on-negative-one"
else
  fail "network/speed-omitted-on-negative-one"
  printf '    output: %s\n' "$out_net_deg"
fi

# ── Banner override: GDAY_BANNER_FILE (CLAUDE.md §11 Banner) ──────────────────
hdr "banner override (GDAY_BANNER_FILE)"
banner_var=$(mktemp -d)

# Plain override: content replaces figlet art verbatim.
banner_plain=$(mktemp)
printf 'ACME LAB\nDEPT OF COMPUTING\n' > "$banner_plain"
out_banner=$(env GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$banner_var" \
  GDAY_BANNER_FILE="$banner_plain" "$gday" --section banner 2>/dev/null) || true
if grep -qF 'ACME LAB' <<< "$out_banner" && grep -qF 'DEPT OF COMPUTING' <<< "$out_banner"; then
  ok "banner-override/content-used-verbatim"
else
  fail "banner-override/content-used-verbatim"
fi

# GDAY_BANNER_SUBTITLE=0 suppresses the computed subtitle.
out_banner_nosub=$(env GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$banner_var" \
  GDAY_BANNER_FILE="$banner_plain" GDAY_BANNER_SUBTITLE=0 "$gday" --section banner 2>/dev/null) || true
if ! grep -qF 'skylab' <<< "$out_banner_nosub"; then
  ok "banner-override/subtitle-suppressed"
else
  fail "banner-override/subtitle-suppressed"
fi
rm -f "$banner_plain"

# A line wider than 80 columns is truncated, with a warning, not left to
# break the §9 width invariant.
banner_wide=$(mktemp)
printf 'X%.0s' $(seq 1 120) > "$banner_wide"
printf '\n' >> "$banner_wide"
out_banner_wide=$(env GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$banner_var" \
  GDAY_BANNER_FILE="$banner_wide" "$gday" --section banner 2>/dev/null) || true
err_banner_wide=$(env GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$banner_var" \
  GDAY_BANNER_FILE="$banner_wide" "$gday" --section banner 2>&1 >/dev/null) || true
max_len=$(awk '{ print length }' <<< "$out_banner_wide" | sort -n | tail -1)
if [[ ${max_len:-0} -le 80 ]] && grep -qF 'truncated' <<< "$err_banner_wide"; then
  ok "banner-override/wide-line-truncated"
else
  fail "banner-override/wide-line-truncated: max_len=${max_len:-?} stderr=${err_banner_wide}"
fi
rm -f "$banner_wide"

# Tabs are expanded before sanitizing, not deleted (render::sanitize strips
# 0x09 — an un-expanded tab would silently drop everything after it).
banner_tabs=$(mktemp)
printf 'A\tMARKER\n' > "$banner_tabs"
out_banner_tabs=$(env GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$banner_var" \
  GDAY_BANNER_FILE="$banner_tabs" "$gday" --section banner 2>/dev/null) || true
if grep -qF 'MARKER' <<< "$out_banner_tabs"; then
  ok "banner-override/tabs-expanded-not-dropped"
else
  fail "banner-override/tabs-expanded-not-dropped"
fi
rm -f "$banner_tabs"

# More than 20 lines is capped, with a warning.
banner_long=$(mktemp)
for i in $(seq 1 30); do printf 'line%d\n' "$i"; done > "$banner_long"
out_banner_long=$(env GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$banner_var" \
  GDAY_BANNER_FILE="$banner_long" "$gday" --section banner 2>/dev/null) || true
err_banner_long=$(env GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$banner_var" \
  GDAY_BANNER_FILE="$banner_long" "$gday" --section banner 2>&1 >/dev/null) || true
line_count=$(grep -c '^line' <<< "$out_banner_long")
if [[ $line_count -eq 20 ]] && grep -qF 'capped' <<< "$err_banner_long"; then
  ok "banner-override/line-count-capped"
else
  fail "banner-override/line-count-capped: got $line_count lines, stderr=${err_banner_long}"
fi
rm -f "$banner_long"
rm -rf "$banner_var"

# ── Alerts (CLAUDE.md §11 Alerts) ─────────────────────────────────────────────
hdr "alerts"

alerts_empty_fixtures=$(mktemp -d)   # empty GDAY_FIXTURE_DIR: sandboxes the
                                      # rest of STATUS (updates/reboot/
                                      # services/disks) so only alerts output
                                      # is under test.

# alerts_run <alerts_dir> [extra_env...] — run `gday --section status`
# against <alerts_dir>, capturing stdout and stderr separately.
alerts_run_out=''
alerts_run_err=''
alerts_run() {
  local adir=$1; shift
  local avar errfile
  avar=$(mktemp -d)
  errfile=$(mktemp)
  alerts_run_out=$(env GDAY_FIXTURE_DIR="$alerts_empty_fixtures" GDAY_VAR="$avar" \
    GDAY_ALERTS_DIR="$adir" "$@" "$gday" --section status 2>"$errfile") || true
  alerts_run_err=$(cat "$errfile" 2>/dev/null || true)
  rm -f "$errfile"
  rm -rf "$avar"
}

# 1. One producer file: one FAIL, one WARN, one docref-less row.
a1=$(mktemp -d); chmod 755 "$a1"
now_iso=$(date -Iseconds)
{
  printf '# gday-alerts v1\n@ source=demo-check\n@ generated=%s\n@ expires=26h\n' "$now_iso"
  printf 'FAIL\tunattended-upgrades\tu-u has never run on this box\tRUNBOOK.md#unattended-upgrades\n'
  printf 'WARN\tnetbootbuild\tjob not scheduled on this box\tRUNBOOK.md#netbootbuild\n'
  printf 'WARN\tnodocref\tno doc for this one\n'
} > "$a1/demo-check.alerts"
chmod 644 "$a1/demo-check.alerts"
alerts_run "$a1"
if grep -qF 'unattended-upgrades: u-u has never run on this box' <<< "$alerts_run_out" \
   && grep -qF 'RUNBOOK.md#unattended-upgrades' <<< "$alerts_run_out" \
   && grep -qF 'netbootbuild: job not scheduled on this box' <<< "$alerts_run_out" \
   && grep -qF 'nodocref: no doc for this one' <<< "$alerts_run_out"; then
  ok "alerts/basic-fail-warn-nodocref"
else
  fail "alerts/basic-fail-warn-nodocref"
  printf '    output: %s\n' "$alerts_run_out"
fi
# FAIL rows must render before WARN rows regardless of file order.
fail_line=$(grep -n 'unattended-upgrades' <<< "$alerts_run_out" | head -1 | cut -d: -f1)
warn_line=$(grep -n 'netbootbuild' <<< "$alerts_run_out" | head -1 | cut -d: -f1)
if [[ -n $fail_line && -n $warn_line && $fail_line -lt $warn_line ]]; then
  ok "alerts/fail-before-warn-ordering"
else
  fail "alerts/fail-before-warn-ordering"
fi
rm -rf "$a1"

# 2. Malformed row (too few fields; unknown severity) dropped, others render.
a2=$(mktemp -d); chmod 755 "$a2"
{
  printf '# gday-alerts v1\n@ source=demo2\n@ generated=%s\n' "$now_iso"
  printf 'FAIL\ttoofewfields\n'
  printf 'BADSEV\tlabel\tmessage\n'
  printf 'WARN\tgoodone\tthis one is fine\n'
} > "$a2/demo2.alerts"
chmod 644 "$a2/demo2.alerts"
alerts_run "$a2"
if grep -qF 'goodone: this one is fine' <<< "$alerts_run_out" \
   && ! grep -qF 'toofewfields' <<< "$alerts_run_out" \
   && ! grep -qF 'BADSEV' <<< "$alerts_run_out"; then
  ok "alerts/malformed-row-dropped-others-render"
else
  fail "alerts/malformed-row-dropped-others-render"
  printf '    output: %s\n' "$alerts_run_out"
fi
rm -rf "$a2"

# 3. Expired file ⇒ staleness line, records suppressed.
a3=$(mktemp -d); chmod 755 "$a3"
{
  printf '# gday-alerts v1\n@ source=demo3\n@ generated=2020-01-01T00:00:00-07:00\n'
  printf 'FAIL\tshouldnotshow\tstale record\n'
} > "$a3/demo3.alerts"
chmod 644 "$a3/demo3.alerts"
alerts_run "$a3"
if grep -qF 'demo3: no report since' <<< "$alerts_run_out" \
   && ! grep -qF 'shouldnotshow' <<< "$alerts_run_out"; then
  ok "alerts/expired-file-staleness-line-records-suppressed"
else
  fail "alerts/expired-file-staleness-line-records-suppressed"
  printf '    output: %s\n' "$alerts_run_out"
fi
rm -rf "$a3"

# 4. Declared-but-missing producer ⇒ warning line.
a4=$(mktemp -d); chmod 755 "$a4"   # empty: no .alerts file at all
alerts_run "$a4" GDAY_ALERTS_EXPECT=nightly-check
if grep -qF 'nightly-check: no report file' <<< "$alerts_run_out"; then
  ok "alerts/declared-missing-producer-warns"
else
  fail "alerts/declared-missing-producer-warns"
  printf '    output: %s\n' "$alerts_run_out"
fi
rm -rf "$a4"

# 5. Group-writable file, producer NOT declared ⇒ skipped silently.
a5=$(mktemp -d); chmod 755 "$a5"
printf '# gday-alerts v1\n@ source=undeclared-check\n@ generated=%s\nFAIL\tx\ty\n' "$now_iso" \
  > "$a5/undeclared-check.alerts"
chmod 664 "$a5/undeclared-check.alerts"
alerts_run "$a5"
if ! grep -qF 'undeclared-check' <<< "$alerts_run_out"; then
  ok "alerts/group-writable-undeclared-silent"
else
  fail "alerts/group-writable-undeclared-silent"
  printf '    output: %s\n' "$alerts_run_out"
fi
rm -rf "$a5"

# 6. Group-writable file, producer DECLARED ⇒ "report file unusable" line,
# records suppressed, reason on stderr — never in the banner (§11 Alerts;
# a test that only covers case 5 would let the regression back in).
a6=$(mktemp -d); chmod 755 "$a6"
printf '# gday-alerts v1\n@ source=nightly-check\n@ generated=%s\nFAIL\tx\ty\n' "$now_iso" \
  > "$a6/nightly-check.alerts"
chmod 664 "$a6/nightly-check.alerts"
alerts_run "$a6" GDAY_ALERTS_EXPECT=nightly-check
if grep -qF 'nightly-check: report file unusable' <<< "$alerts_run_out" \
   && ! grep -qF 'FAIL' <<< "$alerts_run_out" \
   && ! grep -q 'mode\|owner\|permission' <<< "$alerts_run_out" \
   && grep -qi 'rejected' <<< "$alerts_run_err"; then
  ok "alerts/group-writable-declared-unusable-line-reason-on-stderr"
else
  fail "alerts/group-writable-declared-unusable-line-reason-on-stderr"
  printf '    stdout: %s\n    stderr: %s\n' "$alerts_run_out" "$alerts_run_err"
fi
rm -rf "$a6"

# 7. ANSI escape in a message ⇒ stripped by render::sanitize.
a7=$(mktemp -d); chmod 755 "$a7"
esc=$'\x1b'
printf '# gday-alerts v1\n@ source=demo7\n@ generated=%s\nFAIL\tcolour\thas %s[31mred%s[0mtext\n' \
  "$now_iso" "$esc" "$esc" > "$a7/demo7.alerts"
chmod 644 "$a7/demo7.alerts"
alerts_run "$a7"
if ! grep -qP '\x1b' <<< "$alerts_run_out" 2>/dev/null; then
  ok "alerts/ansi-escape-stripped"
else
  fail "alerts/ansi-escape-stripped"
fi
rm -rf "$a7"

# 8. Row cap exceeded ⇒ truncation line.
a8=$(mktemp -d); chmod 755 "$a8"
{
  printf '# gday-alerts v1\n@ source=demo8\n@ generated=%s\n' "$now_iso"
  for i in $(seq 1 10); do printf 'FAIL\tcheck%d\tmessage %d\n' "$i" "$i"; done
} > "$a8/demo8.alerts"
chmod 644 "$a8/demo8.alerts"
alerts_run "$a8"
if grep -qF 'and 2 more' <<< "$alerts_run_out" && grep -qF 'check8' <<< "$alerts_run_out" \
   && ! grep -qF 'check9' <<< "$alerts_run_out"; then
  ok "alerts/row-cap-truncation-line"
else
  fail "alerts/row-cap-truncation-line"
  printf '    output: %s\n' "$alerts_run_out"
fi
rm -rf "$a8"

# 9. Empty and absent alerts.d ⇒ section renders, no alert output, exit 0.
# Checked via the FAIL/WARN glyphs (❌/⚠️), not the words "FAIL"/"WARN" —
# "No failed units" (from status::services, sharing this sandboxed run)
# contains the substring "fail" and would otherwise false-positive.
a9_empty=$(mktemp -d); chmod 755 "$a9_empty"
alerts_run "$a9_empty"
if ! grep -qi 'no report\|unusable' <<< "$alerts_run_out" \
   && ! grep -qF '❌' <<< "$alerts_run_out" \
   && ! grep -qF '⚠️' <<< "$alerts_run_out"; then
  ok "alerts/empty-dir-silent"
else
  fail "alerts/empty-dir-silent"
  printf '    output: %s\n' "$alerts_run_out"
fi
rm -rf "$a9_empty"

alerts_run "/nonexistent/gday-alerts-test-dir"
gday_exit=0
env GDAY_FIXTURE_DIR="$alerts_empty_fixtures" GDAY_VAR="$(mktemp -d)" \
  GDAY_ALERTS_DIR=/nonexistent/gday-alerts-test-dir "$gday" --section status >/dev/null 2>&1 \
  || gday_exit=$?
if [[ $gday_exit -eq 0 ]]; then
  ok "alerts/absent-dir-exit-zero"
else
  fail "alerts/absent-dir-exit-zero: exit=$gday_exit"
fi

# 10. A declared producer is never silent, whatever is wrong with the
# directory: absent ⇒ "no report file"; group-writable ⇒ "unusable", records
# suppressed, reason on stderr only.
alerts_run "/nonexistent/gday-alerts-test-dir" GDAY_ALERTS_EXPECT='nightly-check other-check'
if grep -qF 'nightly-check: no report file' <<< "$alerts_run_out" \
   && grep -qF 'other-check: no report file' <<< "$alerts_run_out"; then
  ok "alerts/absent-dir-declared-warns"
else
  fail "alerts/absent-dir-declared-warns"
  printf '    output: %s\n' "$alerts_run_out"
fi

a10=$(mktemp -d)
printf '# gday-alerts v1\n@ generated=%s\nFAIL\tshouldnotshow\ty\n' "$now_iso" \
  > "$a10/nightly-check.alerts"
chmod 644 "$a10/nightly-check.alerts"; chmod 775 "$a10"
alerts_run "$a10" GDAY_ALERTS_EXPECT=nightly-check
if grep -qF 'nightly-check: report file unusable' <<< "$alerts_run_out" \
   && ! grep -qF 'shouldnotshow' <<< "$alerts_run_out" \
   && ! grep -q 'mode\|owner\|permission' <<< "$alerts_run_out" \
   && grep -qF 'directory rejected' <<< "$alerts_run_err"; then
  ok "alerts/group-writable-dir-declared-unusable"
else
  fail "alerts/group-writable-dir-declared-unusable"
  printf '    stdout: %s\n    stderr: %s\n' "$alerts_run_out" "$alerts_run_err"
fi
alerts_run "$a10"
if ! grep -qF 'nightly-check' <<< "$alerts_run_out" \
   && ! grep -qF 'shouldnotshow' <<< "$alerts_run_out" \
   && ! grep -qF 'rejected' <<< "$alerts_run_err"; then
  ok "alerts/group-writable-dir-undeclared-silent"
else
  fail "alerts/group-writable-dir-undeclared-silent"
  printf '    stdout: %s\n    stderr: %s\n' "$alerts_run_out" "$alerts_run_err"
fi

# 11. Unreadable file, producer DECLARED ⇒ unusable line. Root reads anything,
# so this can only be exercised unprivileged.
if (( EUID != 0 )); then
  chmod 755 "$a10"; chmod 000 "$a10/nightly-check.alerts"
  alerts_run "$a10" GDAY_ALERTS_EXPECT=nightly-check
  if grep -qF 'nightly-check: report file unusable' <<< "$alerts_run_out"; then
    ok "alerts/unreadable-file-declared-unusable"
  else
    fail "alerts/unreadable-file-declared-unusable"
    printf '    output: %s\n' "$alerts_run_out"
  fi
fi
rm -rf "$a10"

rm -rf "$alerts_empty_fixtures"

# ── Degradation: sparse fixture set (many probe outputs absent) ───────────────
# Simulates missing optional tools by providing a fixture set with only the
# bare minimum files. gday::probe returns empty for absent fixtures, which
# is exactly what happens when a real tool is absent (§5, §15).
hdr "degradation (sparse fixtures — most probes absent)"
sparse=$(mktemp -d)
# Only the bare minimum: OS identity, uptime, hostname, a df snapshot.
cp "$here/test/fixtures/os-release" "$sparse/"
cp "$here/test/fixtures/uptime"     "$sparse/"
cp "$here/test/fixtures/hostname"   "$sparse/"
cp "$here/test/fixtures/df"         "$sparse/"
# No dmidecode, no lscpu, no lspci, no lsblk, no figlet, no gnome-shell,
# no loginctl, no systemctl-failed, no apt/dnf data.

section=''
sparse_var=$(mktemp -d)
out=$(GDAY_FIXTURE_DIR="$sparse" GDAY_VAR="$sparse_var" "$gday" 2>/dev/null) || true
rm -rf "$sparse" "$sparse_var"

# Assembly must produce output with all key sections present (§5).
if grep -qF 'HARDWARE' <<< "$out" && grep -qF 'DISK USAGE' <<< "$out" && \
   grep -qF 'OPERATING SYSTEM' <<< "$out" && grep -qF "g’day" <<< "$out"; then
  ok "degraded/assembly-succeeds-with-sparse-fixtures"
else
  fail "degraded/assembly-succeeds-with-sparse-fixtures"
  printf '    output: %s\n' "$(head -3 <<< "$out")"
fi

# With no lscpu fixture, HARDWARE should still render (header at least).
if grep -qF 'HARDWARE' <<< "$out"; then
  ok "degraded/hardware-section-present-without-lscpu"
else
  fail "degraded/hardware-section-present-without-lscpu"
fi

# With no dmidecode fixtures, System/Mainboard rows should be absent.
if ! grep -qF 'System' <<< "$out" && ! grep -qF 'Mainboard' <<< "$out"; then
  ok "degraded/no-system-row-without-dmidecode"
else
  fail "degraded/no-system-row-without-dmidecode: System or Mainboard appeared without fixture"
fi

# OS section should still render uptime from the sparse uptime fixture.
if grep -qF 'Uptime' <<< "$out"; then
  ok "degraded/os-uptime-from-sparse-fixture"
else
  fail "degraded/os-uptime-from-sparse-fixture"
fi

# Disk bars should appear from the df fixture.
if grep -qF '▕' <<< "$out"; then
  ok "degraded/disk-bars-from-sparse-fixture"
else
  fail "degraded/disk-bars-from-sparse-fixture"
fi

# ── Banner: built-in ANSI Shadow + '=' frame ─────────────────────────────────
hdr "banner (ANSI Shadow frame)"
bv=$(mktemp -d)
out=$(GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$bv" "$gday" --section banner 2>/dev/null) || true
rule80=$(printf '=%.0s' $(seq 1 80))
first=$(head -1 <<< "$out"); last=$(tail -1 <<< "$out")
if [[ $first == "$rule80" ]] && grep -qF '███████╗' <<< "$out"; then
  ok "banner/top-rule-and-ansi-shadow-art"
else
  fail "banner/top-rule-and-ansi-shadow-art"
fi
if [[ $last =~ ^=+\ skylab\ ·\ .+\ =+$ ]] && (( $(LC_ALL=C.UTF-8 awk '{print length}' <<< "$last") == 80 )) \
   && ! grep -qiE 'wayland|x11' <<< "$last"; then
  ok "banner/titled-rule-80-no-session"
else
  fail "banner/titled-rule-80-no-session: «$last»"
fi
out=$(GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$bv" GDAY_BANNER_SUBTITLE=0 "$gday" --section banner 2>/dev/null) || true
if [[ $(tail -1 <<< "$out") == "$rule80" ]]; then
  ok "banner/subtitle-off-plain-rule"
else
  fail "banner/subtitle-off-plain-rule"
fi
# A name too wide for ANSI Shadow falls back; nothing exceeds 80 columns.
lh=$(mktemp -d); cp "$here/test/fixtures/os-release" "$lh/"
printf 'averyveryverylonghostname\n' > "$lh/hostname"
out=$(GDAY_FIXTURE_DIR="$lh" GDAY_VAR="$bv" "$gday" --section banner 2>/dev/null) || true
if ! grep -qF '██' <<< "$out" && [[ $(LC_ALL=C.UTF-8 awk 'length > 80' <<< "$out" | wc -l) -eq 0 ]] \
   && grep -qF 'averyveryverylonghostname' <<< "$out"; then
  ok "banner/too-wide-falls-back"
else
  fail "banner/too-wide-falls-back"
fi
rm -rf "$lh"
# The built-in renderer must match real figlet for the same font (skip if absent).
if command -v figlet >/dev/null 2>&1; then
  mism=0
  for t in ACME LABPC LAB-PC-07 0123456789 ABCDEFGHIJ KLMNOPQRS TUVWXYZ; do
    mine=$(bash -c 'source "$1/lib/render.sh"; source "$1/lib/banner.sh"; banner::_figrender "$1/lib/fonts/ansi-shadow.flf" "$2"' _ "$here" "$t")
    ref=$(figlet -w 400 -f "$here/lib/fonts/ansi-shadow.flf" "$t" | sed 's/ *$//' | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}')
    [[ $mine == "$ref" ]] || mism=$(( mism + 1 ))
  done
  if (( mism == 0 )); then ok "banner/renderer-matches-figlet"; else fail "banner/renderer-matches-figlet ($mism)"; fi
fi
rm -rf "$bv"

# ── Brief mode (CLAUDE.md §9) ─────────────────────────────────────────────────
hdr "brief mode"
unset GDAY_MOTD_STYLE
fx="$here/test/fixtures"
bvar=$(mktemp -d)
printf 'updates=3\nreboot=0\n' > "$bvar/updates.txt"

out=$(GDAY_FIXTURE_DIR="$fx" GDAY_VAR="$bvar" "$gday" --brief 2>/dev/null) || true
if grep -qF 'gday --full for details' <<< "$out" && ! grep -qF 'HARDWARE' <<< "$out" \
   && ! grep -qF 'STATUS' <<< "$out"; then
  ok "brief/no-section-headers-footer-hint"
else
  fail "brief/no-section-headers-footer-hint"
fi
if grep -qF '3 updates available' <<< "$out" && grep -qF '⚠️  fwupd-refresh.service failed' <<< "$out" \
   && grep -qF '→ systemctl status fwupd-refresh.service' <<< "$out"; then
  ok "brief/attention-lines-and-pointer-kept"
else
  fail "brief/attention-lines-and-pointer-kept"
fi
# Continuation/hint detail is dropped; ✅ lines are dropped.
if ! grep -qF 'journalctl' <<< "$out" && ! grep -qF '✅' <<< "$out"; then
  ok "brief/detail-and-ok-lines-dropped"
else
  fail "brief/detail-and-ok-lines-dropped"
fi
if grep -qE '^ +IPv4 +[0-9.]+ \(eth0\)$' <<< "$out" && grep -qE '^ +MAC +' <<< "$out" \
   && grep -qE '^ +Uptime +[0-9]+d [0-9]{2}:[0-9]{2}$' <<< "$out"; then
  ok "brief/identity-rows"
else
  fail "brief/identity-rows"
fi
# Logged in: distinct user-class accounts, sorted; greeter (gdm) excluded,
# greg's two sessions collapse to one name.
if grep -qE '^ +Logged in +alice, greg$' <<< "$out"; then
  ok "brief/logged-in-users"
else
  fail "brief/logged-in-users"
fi

# Disk threshold: fixture max is 54% (/data).
out=$(GDAY_FIXTURE_DIR="$fx" GDAY_VAR="$bvar" GDAY_BRIEF_DISK_PCT=50 "$gday" --brief 2>/dev/null) || true
if grep -qF '/data 54% full' <<< "$out" && ! grep -qF '/boot/efi' <<< "$out"; then
  ok "brief/disk-over-threshold-only"
else
  fail "brief/disk-over-threshold-only"
fi

# All clear: no updates, no failed units (no systemctl-failed fixture), no hot disks.
sparse_b=$(mktemp -d)
cp "$fx"/{os-release,uptime,hostname,df} "$sparse_b/"
printf 'updates=0\nreboot=0\n' > "$bvar/updates.txt"
out=$(GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" "$gday" --brief 2>/dev/null) || true
if grep -qF 'All clear' <<< "$out"; then
  ok "brief/all-clear"
else
  fail "brief/all-clear"
fi

# Plugin rule: only ⚠️/❌-led plugin lines reach brief; plain rows are full-only.
pdir="$bvar/status.d"; mkdir -p "$pdir"; chmod 0755 "$pdir"
cat > "$pdir/10-mixed" <<'PLUG'
#!/usr/bin/env bash
printf '       %-12s %s\n' 'Info row' 'informational only'
printf '       ⚠️  plugin needs attention\n'
PLUG
chmod 0755 "$pdir/10-mixed"
out=$(GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" GDAY_PLUGIN_DIR="$pdir" "$gday" --brief 2>/dev/null) || true
full=$(GDAY_MOTD_STYLE=full GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" GDAY_PLUGIN_DIR="$pdir" "$gday" 2>/dev/null) || true
if grep -qF 'plugin needs attention' <<< "$out" && ! grep -qF 'informational only' <<< "$out" \
   && grep -qF 'informational only' <<< "$full" && ! grep -qF 'All clear' <<< "$out"; then
  ok "brief/plugin-glyph-rule"
else
  fail "brief/plugin-glyph-rule"
fi

# --write-motd: brief to the motd path, full to report.txt; --full reads it.
motd="$bvar/motd"
GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" GDAY_MOTD="$motd" "$gday" --write-motd 2>/dev/null || true
if grep -qF 'gday --full for details' "$motd" 2>/dev/null && ! grep -qF 'DISK USAGE' "$motd" \
   && grep -qF 'DISK USAGE' "$bvar/report.txt" 2>/dev/null; then
  ok "write-motd/brief-motd-full-report"
else
  fail "write-motd/brief-motd-full-report"
fi
perm=$(stat -c %a "$bvar/report.txt" 2>/dev/null || true)
if [[ $perm == 644 ]]; then ok "write-motd/report-0644"; else fail "write-motd/report-0644 (got ${perm:-none})"; fi
out=$(GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" "$gday" --full 2>/dev/null) || true
if [[ $out == "$(cat "$bvar/report.txt")" ]]; then
  ok "full/prints-saved-report"
else
  fail "full/prints-saved-report"
fi
rm -f "$bvar/report.txt"
out=$(GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" "$gday" --full 2>/dev/null) || true
if grep -qF 'DISK USAGE' <<< "$out"; then ok "full/live-fallback-without-report"
else fail "full/live-fallback-without-report"; fi

# GDAY_MOTD_STYLE=full (via config) puts the full report in the motd.
printf 'GDAY_MOTD_STYLE=full\n' > "$bvar/conf"
GDAY_CONF="$bvar/conf" GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" GDAY_MOTD="$motd" \
  "$gday" --write-motd 2>/dev/null || true
if grep -qF 'DISK USAGE' "$motd"; then ok "write-motd/style-full"; else fail "write-motd/style-full"; fi

# Invalid style warns and falls back to brief (§13: never abort).
printf 'GDAY_MOTD_STYLE=verbose\n' > "$bvar/conf"
err=$(GDAY_CONF="$bvar/conf" GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" GDAY_MOTD="$motd" \
  "$gday" --write-motd 2>&1 >/dev/null) || true
if grep -qF 'invalid GDAY_MOTD_STYLE' <<< "$err" && grep -qF 'gday --full for details' "$motd"; then
  ok "config/invalid-style-falls-back-to-brief"
else
  fail "config/invalid-style-falls-back-to-brief"
fi
# Failed-unit hints: full lists every unit + all pointers; brief keeps one.
fdir2=$(mktemp -d); cp "$sparse_b"/* "$fdir2/"
printf '● fwupd-refresh.service loaded failed failed Refresh fwupd metadata\n' > "$fdir2/systemctl-failed"
full=$(GDAY_MOTD_STYLE=full GDAY_FIXTURE_DIR="$fdir2" GDAY_VAR="$bvar" "$gday" 2>/dev/null) || true
out=$(GDAY_FIXTURE_DIR="$fdir2" GDAY_VAR="$bvar" "$gday" --brief 2>/dev/null) || true
if grep -qF '→ systemctl status fwupd-refresh.service' <<< "$full" \
   && grep -qF '→ journalctl -b -u fwupd-refresh.service' <<< "$full" \
   && ! grep -qF 'systemctl --failed' <<< "$full" \
   && [[ $(grep -c '→' <<< "$out") -eq 1 ]] && grep -qF '→ systemctl status fwupd-refresh.service' <<< "$out"; then
  ok "failed-units/one-unit-hints"
else
  fail "failed-units/one-unit-hints"
fi
printf '%s\n' '● casper-md5check.service loaded failed failed casper-md5check Verify Live ISO checksums' \
  '● geoipupdate.service loaded failed failed Weekly GeoIP update' \
  '● systemd-networkd-wait-online.service loaded failed failed Wait for Network to be Configured' \
  > "$fdir2/systemctl-failed"
full=$(GDAY_MOTD_STYLE=full GDAY_FIXTURE_DIR="$fdir2" GDAY_VAR="$bvar" "$gday" 2>/dev/null) || true
out=$(GDAY_FIXTURE_DIR="$fdir2" GDAY_VAR="$bvar" "$gday" --brief 2>/dev/null) || true
if [[ $(grep -c '⚠️  .*\.service failed' <<< "$full") -eq 3 ]] && grep -qF 'casper-md5check.service' <<< "$full" \
   && grep -qF 'systemd-networkd-wait-online.service' <<< "$full" \
   && grep -qF '→ systemctl --failed' <<< "$full" \
   && grep -qF '→ systemctl status <unit>' <<< "$full" \
   && grep -qF '→ journalctl -b -u <unit>' <<< "$full"; then
  ok "failed-units/full-lists-all-and-hints"
else
  fail "failed-units/full-lists-all-and-hints"
fi
if [[ $(grep -c '→' <<< "$out") -eq 1 ]] && grep -qF '→ systemctl --failed' <<< "$out" \
   && [[ $(grep -c '⚠️  .*\.service failed' <<< "$out") -eq 3 ]]; then
  ok "failed-units/brief-one-pointer"
else
  fail "failed-units/brief-one-pointer"
fi
wide=$( { printf '%s\n' "$full"; printf '%s\n' "$out"; } | awk 'length($0) > 80' | wc -l)
if (( wide == 0 )); then ok "failed-units/width-80"; else fail "failed-units/width-80 ($wide wide lines)"; fi

# Alerts keep their docref pointer in brief (one → per record, unchanged).
adir="$bvar/alerts.d"; mkdir -p "$adir"; chmod 0755 "$adir"
printf '# gday-alerts v1\nFAIL\tnightly-job\tdid not run\tRUNBOOK.md#nightly\nWARN\tother-job\tslow\tRUNBOOK.md#other\n' \
  > "$adir/demo.alerts"; chmod 0644 "$adir/demo.alerts"
out=$(GDAY_ALERTS_DIR="$adir" GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" "$gday" --brief 2>/dev/null) || true
if grep -qF '→ RUNBOOK.md#nightly' <<< "$out" && grep -qF '→ RUNBOOK.md#other' <<< "$out"; then
  ok "brief/alerts-keep-docref-per-record"
else
  fail "brief/alerts-keep-docref-per-record"
fi
rm -rf "$fdir2" "$adir"

# Logged in: logind reachable but no sessions ⇒ "none"; unreachable ⇒ row omitted.
lfx=$(mktemp -d); cp "$sparse_b"/* "$lfx/"; : > "$lfx/loginctl-sessions"
out=$(GDAY_FIXTURE_DIR="$lfx" GDAY_VAR="$bvar" "$gday" --brief 2>/dev/null) || true
if grep -qE '^ +Logged in +none$' <<< "$out"; then ok "logged-in/none"; else fail "logged-in/none"; fi
out=$(GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" "$gday" --brief 2>/dev/null) || true
if ! grep -qF 'Logged in' <<< "$out"; then ok "logged-in/omitted-without-logind"; else fail "logged-in/omitted-without-logind"; fi
rm -rf "$lfx"

# Bare `gday` previews the configured style: brief by default.
out=$(GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" "$gday" 2>/dev/null) || true
if grep -qF 'gday --full for details' <<< "$out" && ! grep -qF 'DISK USAGE' <<< "$out"; then
  ok "bare/previews-brief-by-default"
else
  fail "bare/previews-brief-by-default"
fi
out=$(GDAY_MOTD_STYLE=full GDAY_FIXTURE_DIR="$sparse_b" GDAY_VAR="$bvar" "$gday" 2>/dev/null) || true
if grep -qF 'DISK USAGE' <<< "$out"; then
  ok "bare/previews-full-when-style-full"
else
  fail "bare/previews-full-when-style-full"
fi
rm -rf "$bvar" "$sparse_b"

# ── failed-unit triage (lib/units.sh) ─────────────────────────────────────────
hdr "failed-unit triage"
# Classification: a pure function over metadata + history counts.
cls() {
  ( source "$here/lib/render.sh"; source "$here/lib/units.sh"
    GDAY_UNITS_CRITICAL=${UC:-} GDAY_UNITS_IGNORE=${UI:-} units::classify "$@" )
}
ucheck() {  # ucheck <label> <expected> <classify args…>
  local label=$1 want=$2 got; shift 2
  got=$(cls "$@")
  if [[ $got == "$want" ]]; then ok "units/$label"; else fail "units/$label (got '$got', want '$want')"; fi
}
#                                           unit              meta type    load      ufs      result          ev bt
ucheck harmless-oneshot-first 'info oneshot'          x.service 1 oneshot loaded enabled  exit-code       1 1
ucheck oneshot-timeout-first  'info oneshot'          x.service 1 oneshot loaded static   timeout         1 1
ucheck repeated-events        'investigate repeated'  x.service 1 oneshot loaded static   exit-code       3 1
ucheck repeated-across-boots  'investigate repeated'  x.service 1 oneshot loaded static   exit-code       2 2
ucheck two-events-one-boot    'info oneshot'          x.service 1 oneshot loaded static   exit-code       2 1
ucheck persistent-enabled     'investigate down'      x.service 1 notify  loaded enabled  exit-code       1 1
ucheck persistent-timeout     'investigate down'      x.service 1 simple  loaded enabled  timeout         1 1
ucheck disabled-optional      'info disabled'         x.service 1 simple  loaded disabled exit-code       1 1
ucheck result-dependency      'info dependency'       x.service 1 simple  loaded enabled  dependency      1 1
ucheck start-limit-hit        'investigate looping'   x.service 1 simple  loaded enabled  start-limit-hit 1 1
ucheck unit-file-gone         'info gone'             x.service 1 ''      not-found ''    exit-code       1 1
ucheck missing-metadata       'investigate unknown'   x.service 0 ''      ''     ''       ''              1 1
ucheck failed-mount           'investigate down'      x.mount   1 ''      loaded generated exit-code      1 1
UC='ssh.service' ucheck critical-list   'critical critical'  ssh.service 1 oneshot loaded enabled exit-code 1 1
UI='casper-*'    ucheck ignore-glob     'ignore ignored'     casper-md5check.service 1 oneshot loaded enabled exit-code 1 1
UI='geoipupdate' ucheck ignore-bare-name 'ignore ignored'    geoipupdate.service 1 oneshot loaded enabled exit-code 1 1
UI='*'           ucheck ignore-beats-critical 'ignore ignored' ssh.service 1 simple loaded enabled exit-code 1 1
got=$( source "$here/lib/units.sh"; units::result_text exit-code 2; printf '|'; units::result_text timeout 0 )
if [[ $got == 'exit status 2|timed out' ]]; then ok "units/result-text"; else fail "units/result-text ($got)"; fi

# End to end: history across refreshes and boots. Fixtures are real
# `systemctl show` block format (captured 2026-12-11, systemd 255).
uf=$(mktemp -d); uvar=$(mktemp -d)
cp "$sparse_b"/* "$uf/" 2>/dev/null || cp "$fx"/{os-release,uptime,hostname,df} "$uf/"
ublock() {  # ublock <unit> <desc> <type> <ufs> <result> <mono>
  printf 'Type=%s\nResult=%s\nExecMainCode=1\nExecMainStatus=1\nId=%s\nDescription=%s\nLoadState=loaded\nActiveState=failed\nSubState=failed\nUnitFileState=%s\nInactiveEnterTimestampMonotonic=%s\n' \
    "$3" "$5" "$1" "$2" "$4" "$6"
}
uset() {  # uset <boot> <mono> — apt-daily.service failed with that event key
  printf '%s\n' "$1" > "$uf/boot-id"
  printf '● apt-daily.service loaded failed failed Daily apt download activities\n' > "$uf/systemctl-failed"
  ublock apt-daily.service 'Daily apt download activities' oneshot static exit-code "$2" > "$uf/systemctl-show-failed"
}
urun() {  # urun <now> [record] — STATUS section; record ⇒ history written
  GDAY_FIXTURE_DIR="$uf" GDAY_VAR="$uvar" GDAY_NOW="$1" GDAY_UNITS_RECORD="${2:-0}" \
    "$gday" --section status 2>/dev/null || true
}
ufield() { awk -F'\t' -v u="$1" -v f="$2" '$1 == u { print $f }' "$uvar/failed-units.state" 2>/dev/null; }
t0=1765000000

uset bootA 1000
out=$(urun "$t0")
if [[ ! -e $uvar/failed-units.state ]] && grep -qF 'apt-daily.service (failed once)' <<< "$out"; then
  ok "units/preview-writes-no-state"
else
  fail "units/preview-writes-no-state"
fi
out=$(urun "$t0" 1)
if grep -qF 'Failed units apt-daily.service (failed once)' <<< "$out" && ! grep -qF '⚠️  apt-daily' <<< "$out" \
   && grep -qF 'All clear' <<< "$(GDAY_FIXTURE_DIR="$uf" GDAY_VAR="$uvar" GDAY_NOW="$t0" "$gday" --brief 2>/dev/null)" \
   && [[ $(ufield apt-daily.service 4) == 1 ]]; then
  ok "units/first-transient-is-minor-brief-all-clear"
else
  fail "units/first-transient-is-minor-brief-all-clear"
fi
urun $(( t0 + 300 )) 1 >/dev/null; urun $(( t0 + 600 )) 1 >/dev/null
if [[ $(ufield apt-daily.service 4) == 1 ]]; then
  ok "units/same-event-not-recounted-per-refresh"
else
  fail "units/same-event-not-recounted-per-refresh (events=$(ufield apt-daily.service 4))"
fi
: > "$uf/systemctl-failed"; : > "$uf/systemctl-show-failed"
out=$(urun $(( t0 + 900 )) 1)
if grep -qF 'No failed units' <<< "$out" && [[ $(ufield apt-daily.service 9) == recovered ]]; then
  ok "units/recovered-not-shown-history-kept"
else
  fail "units/recovered-not-shown-history-kept"
fi
uset bootA 2000; out=$(urun $(( t0 + 1200 )) 1)
if grep -qF 'apt-daily.service (failed 2×)' <<< "$out" && [[ $(ufield apt-daily.service 9) == failed ]]; then
  ok "units/fails-again-same-boot-still-minor"
else
  fail "units/fails-again-same-boot-still-minor"
fi
uset bootA 3000; out=$(urun $(( t0 + 1500 )) 1)
if grep -qF '⚠️  apt-daily.service keeps failing · 3× this boot (exit status 1)' <<< "$out" \
   && grep -qF '→ GDAY_UNITS_IGNORE' <<< "$out"; then
  ok "units/repeated-escalates"
else
  fail "units/repeated-escalates"; printf '%s\n' "$out" | sed 's/^/      /'
fi
# Across boots: a fresh history, one failure on each of two boots.
rm -f "$uvar/failed-units.state"
uset bootA 5000; urun "$t0" 1 >/dev/null
uset bootB 400;  out=$(urun $(( t0 + 86400 )) 1)
brief=$(GDAY_FIXTURE_DIR="$uf" GDAY_VAR="$uvar" GDAY_NOW=$(( t0 + 86400 )) "$gday" --brief 2>/dev/null) || true
if grep -qF 'apt-daily.service keeps failing · 2× on 2 boots' <<< "$out" \
   && grep -qF 'apt-daily.service keeps failing' <<< "$brief"; then
  ok "units/repeated-across-boots"
else
  fail "units/repeated-across-boots"
fi
# Pruned once not seen failing for GDAY_UNITS_HISTORY_DAYS (14).
: > "$uf/systemctl-failed"; : > "$uf/systemctl-show-failed"
urun $(( t0 + 86400 * 2 )) 1 >/dev/null
urun $(( t0 + 86400 * 16 )) 1 >/dev/null
if [[ -z $(ufield apt-daily.service 1) ]]; then ok "units/history-pruned-after-window"; else fail "units/history-pruned-after-window"; fi
# Malformed state lines are skipped, not fatal.
printf 'garbage\n$(touch /tmp/x)\t1\t2\t3\t4\tk\tb\tr\tfailed\nok.service\tx\t1\t1\t1\tk\tb\tr\tfailed\nfine.service\t1\t1\t1\t1\tk\tb\tr\trecovered\n' \
  > "$uvar/failed-units.state"
urun $(( t0 + 86400 * 16 )) 1 >/dev/null
if [[ $(wc -l < "$uvar/failed-units.state") -eq 0 || $(cut -f1 "$uvar/failed-units.state") == fine.service ]] \
   && ! grep -qF 'garbage' "$uvar/failed-units.state"; then
  ok "units/malformed-state-skipped"
else
  fail "units/malformed-state-skipped"
fi
# Critical persistent daemon, a dependency casualty and an ignored unit.
rm -f "$uvar/failed-units.state"; printf 'bootC\n' > "$uf/boot-id"
printf '%s\n' '● ssh.service loaded failed failed OpenBSD Secure Shell server' \
  '● sshd-keygen.service loaded failed failed SSH key generation' \
  '● casper-md5check.service loaded failed failed casper-md5check Verify Live ISO checksums' \
  > "$uf/systemctl-failed"
{ ublock ssh.service 'OpenBSD Secure Shell server' notify enabled exit-code 900; echo
  ublock sshd-keygen.service 'SSH key generation' oneshot static dependency 0; echo
  ublock casper-md5check.service 'casper-md5check Verify Live ISO checksums' oneshot enabled exit-code 800
} > "$uf/systemctl-show-failed"
out=$(GDAY_UNITS_CRITICAL='ssh.service' GDAY_UNITS_IGNORE='casper-md5check' urun "$t0")
brief=$(GDAY_UNITS_CRITICAL='ssh.service' GDAY_UNITS_IGNORE='casper-md5check' \
  GDAY_FIXTURE_DIR="$uf" GDAY_VAR="$uvar" GDAY_NOW="$t0" "$gday" --brief 2>/dev/null) || true
if grep -qF '❌  ssh.service down · OpenBSD Secure Shell server' <<< "$out" \
   && grep -qF 'Also failed  sshd-keygen.service (dependency failed) · 1 ignored' <<< "$out" \
   && grep -qF '→ systemctl status ssh.service' <<< "$out" \
   && ! grep -qF 'casper' <<< "$out" \
   && grep -qF '❌  ssh.service down' <<< "$brief" && ! grep -qF 'sshd-keygen' <<< "$brief"; then
  ok "units/critical-dependency-ignored"
else
  fail "units/critical-dependency-ignored"; printf '%s\n' "$out" | sed 's/^/      /'
fi
out=$(GDAY_UNITS_IGNORE='*' urun "$t0")
if grep -qF '✅  No failed units needing attention (3 ignored)' <<< "$out"; then
  ok "units/all-ignored"
else
  fail "units/all-ignored"
fi
out=$(urun "$t0")
wide=$(awk 'length($0) > 80' <<< "$out" | wc -l)
if (( wide == 0 )); then ok "units/width-80"; else fail "units/width-80 ($wide wide lines)"; fi
rm -rf "$uf" "$uvar"

# ── unattended upgrades (lib/updates.sh) ─────────────────────────────────────
hdr "unattended upgrades"
af=$(mktemp -d); avar2=$(mktemp -d)
cp "$here/test/fixtures/os-release" "$here/test/fixtures/hostname" "$af/"
printf 'APT::Periodic::Unattended-Upgrade "1";\n' > "$af/apt-periodic"
printf '40000.00 1.00\n' > "$af/uptime"
anow=$(date -d '2026-12-23 12:00' +%s)
uu_start() { printf '%s INFO Starting unattended upgrades script\n' "$1"; }
uu_plan()  { printf '%s INFO Packages that will be upgraded: %s\n' "$1" "$2"; }
uu_done()  { printf '%s INFO All upgrades installed\n' "$1"; }
# auto_is <name> <pattern> [brief-pattern] — STATUS must match <pattern>;
# brief must match [brief-pattern] (default: the same one).
auto_is() {
  local s b
  s=$(GDAY_FIXTURE_DIR="$af" GDAY_VAR="$avar2" GDAY_NOW="$anow" "$gday" --section status 2>/dev/null) || true
  b=$(GDAY_FIXTURE_DIR="$af" GDAY_VAR="$avar2" GDAY_NOW="$anow" "$gday" --brief 2>/dev/null) || true
  if grep -qE -- "$2" <<< "$s" && grep -qE -- "${3:-$2}" <<< "$b"; then ok "auto-update/$1"
  else fail "auto-update/$1"; printf '    status: %s\n    brief: %s\n' "$s" "$b"; fi
}
d='2026-12-23 07:00'
# A download-only pass after the real run has no outcome and must not win.
# Debug and multi-line noise are as the real log interleaves them.
{ uu_start '2026-12-22 07:00:00,001'; uu_plan '2026-12-22 07:00:02,000' 'old'; uu_done '2026-12-22 07:00:09,000'
  uu_start "$d:01,100"; printf 'jq\nlibjq1\n'; printf '%s:02,000 DEBUG All upgrades installed\n' "$d"
  uu_plan "$d:02,500" 'jq libjq1 vim'; uu_done "$d:30,000"
  uu_start '2026-12-23 07:02:00,000'; } > "$af/uu-log"
auto_is ok-count-and-download-only-skipped '^       Auto-update  2026-12-23 07:00 · 3 packages upgraded$'
if grep -qF 'All clear' <<< "$(GDAY_FIXTURE_DIR="$af" GDAY_VAR="$avar2" GDAY_NOW="$anow" "$gday" --brief 2>/dev/null)"; then
  ok "auto-update/good-run-stays-all-clear"; else fail "auto-update/good-run-stays-all-clear"; fi

{ uu_start "$d:00,000"; printf '%s:03,000 INFO No packages found that can be upgraded unattended and no pending auto-removals\n' "$d"
  printf '%s:04,000 ERROR No /usr/bin/mail or /usr/sbin/sendmail, can not send mail. You probably want to install the mailx package.\n' "$d"; } > "$af/uu-log"
auto_is nothing-to-do-and-mail-error-harmless '07:00 · nothing to upgrade$'
# Kernel clean-up only: empty plan, never says "All upgrades installed".
{ uu_start "$d:00,000"; uu_plan "$d:03,000" ''; } > "$af/uu-log"
auto_is removals-only-is-ok '07:00 · nothing to upgrade$'
{ uu_start "$d:00,000"; uu_plan "$d:03,000" 'a b'; printf '%s:05,000 ERROR Installing the upgrades failed!\n' "$d"; } > "$af/uu-log"
auto_is failed '⚠️  Auto-update failed · 2026-12-23 07:00$'
{ uu_start "$d:00,000"; uu_plan "$d:03,000" 'a b'; } > "$af/uu-log"
auto_is unfinished '⚠️  Auto-update did not finish · 2026-12-23 07:00$'
{ uu_start '2026-12-23 11:30:00,000'; uu_plan '2026-12-23 11:30:03,000' 'a b'; } > "$af/uu-log"
auto_is in-progress '^       Auto-update  2026-12-23 11:30 · in progress$'
{ uu_start "$d:00,000"; printf '%s:01,000 WARNING Package site-conf has conffile prompt and needs to be upgraded manually\n' "$d"
  uu_plan "$d:03,000" 'a'; uu_done "$d:09,000"; } > "$af/uu-log"
auto_is conffile-held '⚠️  Auto-update skipped 1 package · config file conflict$'
auto_is conffile-held-names-full-only '^ {20}site-conf$' '07:00 · 1 package upgraded$'
{ uu_start '2026-12-20 07:00:00,000'; uu_plan '2026-12-20 07:00:03,000' 'a'; uu_done '2026-12-20 07:00:09,000'; } > "$af/uu-log"
auto_is stale '⚠️  Auto-update has not run since 2026-12-20 07:00$'
# Just booted: the catch-up run hasn't had its chance yet.
printf '600.00 1.00\n' > "$af/uptime"
auto_is stale-but-just-booted '^       Auto-update  2026-12-20 07:00 · 1 package upgraded$'
printf '40000.00 1.00\n' > "$af/uptime"
# Log unreadable (not root): the stamp still gives the time, without a count.
rm -f "$af/uu-log"; date -d "$d" +%s > "$af/uu-stamp"
auto_is stamp-only '^       Auto-update  2026-12-23 07:00$'
rm -f "$af/uu-stamp"
auto_is never-run '⚠️  Auto-update is enabled but has never run$'
printf 'APT::Periodic::Unattended-Upgrade "0";\n' > "$af/apt-periodic"
if ! grep -q 'Auto-update' <<< "$(GDAY_FIXTURE_DIR="$af" GDAY_VAR="$avar2" GDAY_NOW="$anow" "$gday" --section status 2>/dev/null)"; then
  ok "auto-update/disabled-silent"; else fail "auto-update/disabled-silent"; fi
rm -rf "$af" "$avar2"

# ── apt base-install strip (lib/packages.sh) ─────────────────────────────────
hdr "apt base-install strip"
# test/aptdata: a Debian server shaped like a real trixie install, where the
# installer marks ~200 packages manual. Seeds come from metadata: priority
# required/important (bash, grep, adduser), Section kernel and */kernel
# (linux-image-amd64, firmware-intel-graphics), task-* (task-ssh-server);
# their closure strips libc6, gcc-14-base, tasksel, openssh-server.
# fortune-mod is priority required but only `rc` (removed): it must not seed.
# apt-baseline holds only what the seeds pull in (real apt-cache output also
# repeats the seeds), so each seed rule is exercised on its own.
got=$( source "$here/lib/render.sh"; source "$here/lib/packages.sh"
       GDAY_FIXTURE_DIR="$here/test/aptdata" GDAY_PM=apt packages::query | tr '\n' ' ' )
if [[ $got == 'apache2 debmirror fortune-mod sudo wakeonlan ' ]]; then
  ok "packages/apt-debian-base-stripped"
else
  fail "packages/apt-debian-base-stripped (got '$got')"
fi
# Ubuntu seed metapackages count only when installed: none installed ⇒ none
# stripped (the old fixed seed list stripped what ubuntu-desktop *would*
# install even on a server where it isn't).
ad=$(mktemp -d); cp "$here/test/fixtures/apt-showmanual" "$here/test/fixtures/apt-baseline" "$ad/"
grep -v '^ii '$'\t''ubuntu-' "$here/test/fixtures/dpkg-seeds" > "$ad/dpkg-seeds"
got=$( source "$here/lib/render.sh"; source "$here/lib/packages.sh"
       GDAY_FIXTURE_DIR="$ad" GDAY_PM=apt packages::_apt_seeds | wc -l )
if (( got == 0 )); then
  ok "packages/apt-uninstalled-seed-metapackage-ignored"
else
  fail "packages/apt-uninstalled-seed-metapackage-ignored (got $got seeds)"
fi
rm -rf "$ad"

# ── snaps + flatpaks (lib/packages.sh) ────────────────────────────────────────
hdr "snaps + flatpaks"
# Fixtures are real `snap list`, meta/snap.yaml and `flatpak list` output
# captured on an Ubuntu 24.04 workstation (2026-12-11).
sd="$here/test/snapdata"
got=$( source "$here/lib/render.sh"; source "$here/lib/packages.sh"
       GDAY_FIXTURE_DIR="$sd" packages::snap_query | tr '\n' ' ' )
# Kept: apps nobody depends on (mesa-2404: known residue, see the plan).
# Dropped: core24 (base), snapd (snapd), gtk-common-themes + gnome-42-2204 +
# cups (default-provider of another snap; cups has apps, so only that rule
# drops it), gnome-46-2404 (no apps, depended on by no installed snap).
if [[ $got == 'bitwarden docker mesa-2404 proton-mail ' ]]; then
  ok "packages/snap-filter-rules"
else
  fail "packages/snap-filter-rules (got '$got')"
fi
pf=$(mktemp -d)
{ printf 'Application ID\n'; cat "$sd/flatpak-list"; } > "$pf/flatpak-list"
got=$( source "$here/lib/render.sh"; source "$here/lib/packages.sh"
       GDAY_FIXTURE_DIR="$pf" packages::flatpak_query | wc -l )
if (( got == $(wc -l < "$sd/flatpak-list") )); then
  ok "packages/flatpak-ids-only"
else
  fail "packages/flatpak-ids-only (got $got)"
fi
# Build: lists written 0644; nothing found ⇒ the stale file is removed.
pv=$(mktemp -d)
( source "$here/lib/render.sh"; source "$here/lib/packages.sh"
  GDAY_VAR="$pv" GDAY_FIXTURE_DIR="$sd" gday::snaps_build
  GDAY_VAR="$pv" GDAY_FIXTURE_DIR="$sd" gday::flatpaks_build )
if [[ $(wc -l < "$pv/snaps.txt") -eq 4 && $(stat -c '%a' "$pv/snaps.txt") == 644 \
      && -s $pv/flatpaks.txt ]]; then
  ok "packages/lists-built"
else
  fail "packages/lists-built"
fi
: > "$pf/snap-list"
( source "$here/lib/render.sh"; source "$here/lib/packages.sh"
  GDAY_VAR="$pv" GDAY_FIXTURE_DIR="$pf" gday::snaps_build )
if [[ ! -e $pv/snaps.txt && -e $pv/flatpaks.txt ]]; then
  ok "packages/empty-source-removes-stale-list"
else
  fail "packages/empty-source-removes-stale-list"
fi
# Display: one row, counts per source, a pointer to just the non-empty lists.
psec() { GDAY_VAR="$pv" GDAY_FIXTURE_DIR="$pf" "$gday" --section packages 2>/dev/null || true; }
printf 'vim\ngit\n' > "$pv/pkgs.txt"; rm -f "$pv/snaps.txt" "$pv/flatpaks.txt"
out=$(psec)
if grep -qF 'Count        2 packages manually installed' <<< "$out" \
   && grep -qF "→ cat $pv/pkgs.txt" <<< "$out"; then
  ok "packages/no-extras-unchanged"
else
  fail "packages/no-extras-unchanged"
fi
printf 'bitwarden\n' > "$pv/snaps.txt"
out=$(psec)
if grep -qF 'Count        2 packages · 1 snap' <<< "$out" \
   && grep -qF "→ cat $pv/{pkgs,snaps}.txt" <<< "$out"; then
  ok "packages/two-sources"
else
  fail "packages/two-sources"; printf '%s\n' "$out" | sed 's/^/      /'
fi
printf 'org.a.B\norg.c.D\n' > "$pv/flatpaks.txt"
out=$(psec)
if grep -qF 'Count        2 packages · 1 snap · 2 flatpaks' <<< "$out" \
   && grep -qF "→ cat $pv/{pkgs,snaps,flatpaks}.txt" <<< "$out" \
   && (( $(awk 'length($0) > 80' <<< "$out" | wc -l) == 0 )); then
  ok "packages/three-sources-width-80"
else
  fail "packages/three-sources-width-80"
fi
rm -f "$pv/pkgs.txt"
out=$(psec)
if grep -qF 'Count        1 snap · 2 flatpaks' <<< "$out" \
   && grep -qF "→ cat $pv/{snaps,flatpaks}.txt" <<< "$out"; then
  ok "packages/no-pm-list"
else
  fail "packages/no-pm-list"
fi
rm -rf "$pf" "$pv"

# ── status.d example: 40-pkg-versions ─────────────────────────────────────────
# The plugin is standalone (not sourced into gday), so it is tested directly:
# a copy with its lists filled in, PM stubs that print a fixture regardless of
# arguments — the plugin must do its own exact-name and ii-only filtering.
pv=$(mktemp -d)
pv_plugin="$pv/40-pkg-versions"
sed -e 's/^PACKAGES=().*/PACKAGES=(site-oxygen site-conf fortune-mod site-desktop a-package-name-longer)/' \
    -e 's/^REQUIRED=().*/REQUIRED=(site-auth site-conf)/' \
    "$here/etc/status.d/40-pkg-versions.sh.example" > "$pv_plugin"
mkdir -p "$pv/dpkg" "$pv/rpm" "$pv/none"
printf '#!/bin/sh\ncat "%s"\nprintf "ii \\ta-package-name-longer\\t1.0\\n"\nexit 1\n' \
  "$fx/dpkg-query-versions" > "$pv/dpkg/dpkg-query"
printf '#!/bin/sh\ncat "%s"\nexit 1\n' "$fx/rpm-q-versions" > "$pv/rpm/rpm"
chmod 0755 "$pv/dpkg/dpkg-query" "$pv/rpm/rpm"
for d in dpkg rpm none; do ln -s "$(command -v tr)" "$pv/$d/tr"; ln -s "$(command -v cat)" "$pv/$d/cat"; done
bash_bin=$(command -v bash)

out=$(PATH="$pv/dpkg" "$bash_bin" "$pv_plugin" 2>/dev/null) || true
expect=$(printf '%s\n' \
  '       site-oxygen  27.0-2024121306-61~noble' \
  '       site-conf    0.48~noble' \
  '       a-package-name-longer' \
  '                    1.0' \
  '       ⚠️  site-auth not installed')
if [[ $out == "$expect" ]]; then
  ok "plugin/pkg-versions-dpkg (exact names, ii only, list order, required)"
else
  fail "plugin/pkg-versions-dpkg"; diff <(printf '%s\n' "$expect") <(printf '%s\n' "$out") | sed 's/^/      /'
fi

out=$(PATH="$pv/rpm" "$bash_bin" "$pv_plugin" 2>/dev/null) || true
expect=$(printf '%s\n' \
  '       site-oxygen  27.0-61.fc40' \
  '       site-conf    0.48-1.fc40' \
  '       ⚠️  site-auth not installed')
if [[ $out == "$expect" ]]; then
  ok "plugin/pkg-versions-rpm-fallback"
else
  fail "plugin/pkg-versions-rpm-fallback"; diff <(printf '%s\n' "$expect") <(printf '%s\n' "$out") | sed 's/^/      /'
fi

out=$(PATH="$pv/none" "$bash_bin" "$pv_plugin" 2>/dev/null); rc=$?
if (( rc == 0 )) && [[ -z $out ]]; then
  ok "plugin/pkg-versions-no-pm-silent"
else
  fail "plugin/pkg-versions-no-pm-silent"
fi

out=$(PATH="$pv/dpkg" "$bash_bin" "$here/etc/status.d/40-pkg-versions.sh.example" 2>/dev/null); rc=$?
if (( rc == 0 )) && [[ -z $out ]]; then
  ok "plugin/pkg-versions-inert-as-shipped"
else
  fail "plugin/pkg-versions-inert-as-shipped"
fi
rm -rf "$pv"

# ── Pending updates: a failed check is unknown, never zero ───────────────────
hdr "pending updates"

# updates_case <label> <expected count, or 'exit N'> <pm> <command> <exit> <output>
# Runs updates::count against a stub <command>, so real exit codes are covered.
updates_case() {
  local label=$1 want=$2 pm=$3 cmd=$4 rc=$5 text=$6 dir got
  dir=$(mktemp -d)
  printf '%s\n' "$text" > "$dir/out"
  printf '#!/bin/sh\n[ -s "%s" ] && cat "%s"\nexit %s\n' "$dir/out" "$dir/out" "$rc" > "$dir/$cmd"
  chmod 0755 "$dir/$cmd"
  # shellcheck disable=SC2016  # expanded by the inner bash
  got=$(env -u GDAY_FIXTURE_DIR PATH="$dir:$PATH" GDAY_PM="$pm" bash -c \
    'set -euo pipefail; source "$1/lib/render.sh"; source "$1/lib/updates.sh"; updates::count' \
    _ "$here" 2>"$dir/err") || got="exit $?"
  if [[ $got != "$want" ]]; then
    fail "updates/$label: got «$got», want «$want»"
  elif [[ $want == "exit 1" ]] && ! grep -qF 'update check failed' "$dir/err"; then
    fail "updates/$label: failure not logged"
  else
    ok "updates/$label"
  fi
  rm -rf "$dir"
}

dnf_out='curl.x86_64    8.15.0-4.fc43    updates
vim-minimal.x86_64    2:9.1.1-1.fc43    updates
Obsoleting packages
new-tool.x86_64    2.0-1.fc43    updates
    old-tool.x86_64    1.0-1.fc43    updates'
updates_case dnf-updates-without-obsoletes 2 dnf dnf 100 "$dnf_out"
updates_case dnf-none 0 dnf dnf 0 ''
updates_case dnf-failed 'exit 1' dnf dnf 1 ''
updates_case pacman-updates 1 pacman checkupdates 0 'linux 6.12.1-1 -> 6.12.4-1'
updates_case pacman-none 0 pacman checkupdates 2 ''
updates_case pacman-failed 'exit 1' pacman checkupdates 1 ''
updates_case zypper-updates 1 zypper zypper 0 'v | repo-oss | curl | 8.1 | 8.2 | x86_64'
updates_case zypper-none 0 zypper zypper 0 'No updates found.'
updates_case zypper-failed 'exit 1' zypper zypper 7 ''
# apt-check (Ubuntu) has a fixed path and wins over a stubbed apt-get.
if [[ ! -x /usr/lib/update-notifier/apt-check ]]; then
  updates_case apt-updates 1 apt apt-get 0 'Inst curl [8.5.0-2] (8.5.0-2ubuntu1 Ubuntu:24.04)'
  updates_case apt-none 0 apt apt-get 0 'Reading package lists...'
  updates_case apt-failed 'exit 1' apt apt-get 100 ''
fi

# End to end: no answer from the package manager ⇒ no Updates line at all.
ufx=$(mktemp -d); uvar=$(mktemp -d)
printf 'ID=fedora\nVERSION_ID=43\n' > "$ufx/os-release"
env GDAY_FIXTURE_DIR="$ufx" GDAY_VAR="$uvar" "$gday" --updates 2>/dev/null || true
out=$(env GDAY_FIXTURE_DIR="$ufx" GDAY_VAR="$uvar" "$gday" --section status 2>/dev/null) || true
if grep -qx 'updates=' "$uvar/updates.txt" && [[ -n $out ]] && ! grep -qiE 'up to date|available' <<< "$out"; then
  ok "updates/failed-check-not-up-to-date"
else
  fail "updates/failed-check-not-up-to-date"
fi
: > "$ufx/dnf-check-update"
env GDAY_FIXTURE_DIR="$ufx" GDAY_VAR="$uvar" "$gday" --updates 2>/dev/null || true
out=$(env GDAY_FIXTURE_DIR="$ufx" GDAY_VAR="$uvar" "$gday" --section status 2>/dev/null) || true
if grep -qF 'System up to date' <<< "$out"; then
  ok "updates/no-updates-is-up-to-date"
else
  fail "updates/no-updates-is-up-to-date"
fi

# A check failing for days warns, in brief too. updates_at <epoch>: run the
# hourly tier, then print the brief view, both at that time.
updates_at() {
  env GDAY_NOW="$1" GDAY_FIXTURE_DIR="$ufx" GDAY_VAR="$uvar" "$gday" --updates 2>/dev/null || true
  env GDAY_NOW="$1" GDAY_FIXTURE_DIR="$ufx" GDAY_VAR="$uvar" "$gday" --brief 2>/dev/null || true
}
# failing_check <label> <yes|no> <brief output>
failing_check() {
  local got=no
  if grep -qF '⚠️  Update check has been failing since' <<< "$3" \
     && grep -qF '→ journalctl -u gday-updates.service' <<< "$3" \
     && ! grep -qF 'All clear' <<< "$3"; then got=yes; fi
  if [[ -n $3 && $got == "$2" ]]; then ok "updates/$1"; else fail "updates/$1: warned=$got, want $2"; fi
}
t0=1790000000 day=86400
printf '90000.00 1.00\n' > "$ufx/uptime"
rm -f "$ufx/dnf-check-update" "$uvar/updates.txt"
failing_check failing-just-now-silent no "$(updates_at $t0)"
failing_check failing-2-days-silent no "$(updates_at $(( t0 + 2 * day )))"
failing_check failing-3-days-warns yes "$(updates_at $(( t0 + 3 * day )))"
printf '600.00 1.00\n' > "$ufx/uptime"
failing_check failing-just-booted-silent no "$(updates_at $(( t0 + 4 * day )))"
printf '90000.00 1.00\n' > "$ufx/uptime"
: > "$ufx/dnf-check-update"
failing_check success-clears-warning no "$(updates_at $(( t0 + 5 * day )))"
rm -f "$ufx/dnf-check-update"
failing_check success-restarts-count no "$(updates_at $(( t0 + 6 * day )))"
printf 'updates=\nreboot=0\nboot=\nfailing=%s\n' $(( t0 + 90 * day )) > "$uvar/updates.txt"
updates_at $(( t0 + 6 * day )) >/dev/null
if grep -qx "failing=$(( t0 + 6 * day ))" "$uvar/updates.txt"; then
  ok "updates/failing-since-future-restarts"
else
  fail "updates/failing-since-future-restarts"
fi
# No way to check (pacman without checkupdates) is not a failure.
# shellcheck disable=SC2016  # expanded by the inner bash
if env -u GDAY_FIXTURE_DIR PATH=/nonexistent GDAY_PM=pacman "$BASH" -c \
     'source "$1/lib/render.sh"; source "$1/lib/updates.sh"; updates::count; [[ $? == 2 ]]' _ "$here"; then
  ok "updates/no-tool-is-not-failing"
else
  fail "updates/no-tool-is-not-failing"
fi
rm -rf "$ufx" "$uvar"

# ── Last login: local sessions read as localhost ──────────────────────────────
hdr "last login host"

# login_case <label> <expected "from"> <host field> <address, '' = no -i>
login_case() {
  local label=$1 want=$2 lfx out ts=2026-12-26T14:11:35-07:00; lfx=$(mktemp -d)
  printf 'greg     pts/2        %-16s %s   still logged in\n' "$3" "$ts" > "$lfx/last"
  if [[ -n $4 ]]; then
    printf 'greg     pts/2        %-16s %s   still logged in\n' "$4" "$ts" > "$lfx/last-ip"
  fi
  out=$(env GDAY_FIXTURE_DIR="$lfx" GDAY_VAR="$lfx" "$gday" --section os 2>/dev/null | grep 'Last login') || true
  if [[ $out == *"greg from $want · 2026-"* ]]; then ok "last-login/$label"; else fail "last-login/$label: $out"; fi
  rm -rf "$lfx"
}
login_case terminal-junk-host localhost f 0.0.0.0
login_case login-screen localhost 'login screen' 0.0.0.0
login_case tmux localhost 'tmux(73233).%0' 0.0.0.0
login_case ssh-loopback localhost ::1 ::1
login_case remote-ip 203.0.113.42 203.0.113.42 203.0.113.42
login_case remote-name bigfig bigfig 203.0.113.42
login_case mosh-keeps-address '203.0.113.42 via mosh [123]' '203.0.113.42 via mosh [123]' 0.0.0.0
login_case address-unknown bigfig bigfig ''

# ── SMART verdicts ────────────────────────────────────────────────────────────
hdr "smart"
sfx=$(mktemp -d); svar=$(mktemp -d)
printf 'sda ACME S1 900G disk\nsdb ACME S2 900G disk\n' > "$sfx/lsblk"
ata='SMART overall-health self-assessment test result:' sas='SMART Health Status:'
# smart_case <label> <expected line, '' = none> <sda verdict> <sdb verdict>
smart_case() {
  local out
  rm -f "$sfx"/smartctl-*
  if [[ -n $3 ]]; then printf '%s\n' "$3" > "$sfx/smartctl-sda"; fi
  if [[ -n $4 ]]; then printf '%s\n' "$4" > "$sfx/smartctl-sdb"; fi
  env GDAY_FIXTURE_DIR="$sfx" GDAY_VAR="$svar" "$gday" --static 2>/dev/null || true
  out=$(env GDAY_FIXTURE_DIR="$sfx" GDAY_VAR="$svar" "$gday" --section status 2>/dev/null | grep SMART | sed 's/^ *//') || true
  if [[ $out == "$2" ]]; then ok "smart/$1"; else fail "smart/$1: got «$out», want «$2»"; fi
}
smart_case ata-and-sas-healthy '✅  SMART healthy (2 disks)' "$ata PASSED" "$sas OK"
smart_case sas-failing '❌  SMART: 1 of 2 disks failing' "$ata PASSED" \
  "$sas FAILURE PREDICTION THRESHOLD EXCEEDED [asc=5d, ascq=10]"
smart_case ata-failing '❌  SMART: 1 of 2 disks failing' "$ata FAILED!" "$sas OK"
smart_case sas-warning '⚠️  SMART: warning on 1 of 2 disks' "$ata PASSED" \
  "$sas WARNING - SPECIFIED TEMPERATURE EXCEEDED [asc=b, ascq=1]"
smart_case unknown-not-counted '✅  SMART healthy (1 disk)' "$ata PASSED" "$ata UNKNOWN!"
smart_case no-verdict-drops-old-result '' '' ''
rm -rf "$sfx" "$svar"

# ── Hung commands ─────────────────────────────────────────────────────────────
hdr "time limits"
tl=$(mktemp -d); mkdir -p "$tl/bin" "$tl/status.d"; chmod 0755 "$tl/status.d"
# A df that hangs unless limited to local filesystems (-l).
cat > "$tl/bin/df" <<'STUB'
#!/bin/sh
[ "$1" = -l ] || exec sleep 30
echo '/dev/sda1 ext4 1000 500 50% /'
STUB
printf '#!/bin/sh\nexec sleep 30\n' > "$tl/status.d/10-hangs"
printf '#!/bin/sh\necho "       after the hung one"\n' > "$tl/status.d/20-fine"
chmod 0755 "$tl/bin/df" "$tl/status.d/"*
SECONDS=0
out=$(env -u GDAY_FIXTURE_DIR PATH="$tl/bin:$PATH" GDAY_PROBE_TIMEOUT=1 GDAY_VAR="$tl" "$gday" --section disk 2>/dev/null) || true
if grep -qF ' 50% ' <<< "$out" && (( SECONDS < 15 )); then
  ok "timeout/df-hang-falls-back-to-local"
else
  fail "timeout/df-hang-falls-back-to-local (${SECONDS}s)"
fi
SECONDS=0
out=$(env GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_PLUGIN_TIMEOUT=1 GDAY_PLUGIN_DIR="$tl/status.d" \
      GDAY_VAR="$tl" "$gday" --section status 2>"$tl/err") || true
if grep -qF 'after the hung one' <<< "$out" && grep -qF 'plugin timed out' "$tl/err" && (( SECONDS < 15 )); then
  ok "timeout/hung-plugin-skipped"
else
  fail "timeout/hung-plugin-skipped (${SECONDS}s)"
fi
rm -rf "$tl"

# ── Mistakes in gday.conf never stop the banner ───────────────────────────────
hdr "config mistakes"
cf=$(mktemp -d)
# conf_case <label> <first line> — a later line must still apply (unless the
# file doesn't parse), with a warning on stderr.
conf_case() {
  local out
  printf '%s\nGDAY_EMOJI=0\n' "$2" > "$cf/conf"
  out=$(env GDAY_CONF="$cf/conf" GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$cf" "$gday" --brief 2>"$cf/err") || true
  if grep -qF 'gday --full for details' <<< "$out" && [[ $out == *'[!!]'* || $3 == unparsable ]] \
     && grep -qF 'warning: problem in' "$cf/err"; then
    ok "config/$1"
  else
    fail "config/$1: $(head -c 200 "$cf/err")"
  fi
}
# shellcheck disable=SC2016  # the unexpanded $ is the mistake under test
conf_case unset-variable 'GDAY_NET_IFACE=$NO_SUCH_VARIABLE' ''
conf_case syntax-error "GDAY_SECTIONS='banner" unparsable
printf 'false\nGDAY_EMOJI=0\n' > "$cf/conf"
out=$(env GDAY_CONF="$cf/conf" GDAY_FIXTURE_DIR="$here/test/fixtures" GDAY_VAR="$cf" "$gday" --brief 2>/dev/null) || true
if [[ $out == *'[!!]'* ]]; then ok "config/failing-command"; else fail "config/failing-command"; fi
rm -rf "$cf"

# ── Reboot required: running vs newest installed kernel ──────────────────────
hdr "reboot required"

# kernel_case <label> <expected 0|1> <running release> [path under the root…]
# Paths ending in / are directories (a removed kernel's leftover modules).
kernel_case() {
  local label=$1 want=$2 kfx kvar f got; shift 2
  kfx=$(mktemp -d); kvar=$(mktemp -d)
  printf '%s\n' "$1" > "$kfx/uname"; shift
  for f in "$@"; do
    if [[ $f == */* ]]; then mkdir -p "$kfx/${f%/*}"; fi
    if [[ $f != */ ]]; then : > "$kfx/$f"; fi
  done
  env GDAY_FIXTURE_DIR="$kfx" GDAY_VAR="$kvar" "$gday" --updates 2>/dev/null || true
  got=$(sed -n 's/^reboot=//p' "$kvar/updates.txt" 2>/dev/null) || true
  if [[ $got == "$want" ]]; then ok "reboot/$label"; else fail "reboot/$label: got «$got», want «$want»"; fi
  rm -rf "$kfx" "$kvar"
}

kernel_case debian-newer-installed 1 6.12.121+deb13-amd64 \
  boot/vmlinuz-6.12.121+deb13-amd64 boot/vmlinuz-6.12.122+deb13-amd64
kernel_case debian-running-newest 0 6.12.122+deb13-amd64 \
  boot/vmlinuz-6.12.121+deb13-amd64 boot/vmlinuz-6.12.122+deb13-amd64
kernel_case debian-point-abi 1 6.12.115+deb13-amd64 \
  boot/vmlinuz-6.12.115+deb13-amd64 boot/vmlinuz-6.12.115+deb13.1-amd64
kernel_case numeric-not-lexical 1 6.12.99+deb13-amd64 \
  boot/vmlinuz-6.12.99+deb13-amd64 boot/vmlinuz-6.12.105+deb13-amd64
kernel_case leftover-modules-ignored 0 6.12.94+deb13-amd64 \
  boot/vmlinuz-6.12.94+deb13-amd64 lib/modules/6.12.122+deb13-amd64/
kernel_case other-flavour-ignored 0 6.12.121+deb13-amd64 \
  boot/vmlinuz-6.12.121+deb13-amd64 boot/vmlinuz-6.12.122+deb13-cloud-amd64
kernel_case fedora-newer-installed 1 6.11.4-301.fc41.x86_64 \
  boot/vmlinuz-6.11.4-301.fc41.x86_64 boot/vmlinuz-6.11.10-300.fc41.x86_64
kernel_case fedora-rescue-ignored 0 6.11.4-301.fc41.x86_64 \
  boot/vmlinuz-6.11.4-301.fc41.x86_64 boot/vmlinuz-0-rescue-9f3c2b7a41d04e0c8a5b6c7d8e9f0a1b
kernel_case arch-upgraded 1 6.12.1-arch1-1 \
  boot/vmlinuz-linux lib/modules/6.12.4-arch1-1/vmlinuz
kernel_case arch-lts-beside-mainline 0 6.6.63-1-lts \
  boot/vmlinuz-linux-lts lib/modules/6.6.63-1-lts/vmlinuz lib/modules/6.12.4-arch1-1/vmlinuz
kernel_case no-kernels-visible 0 6.12.122+deb13-amd64
kernel_case flag-file 1 6.12.122+deb13-amd64 reboot-required

# The cached flag stops counting once the machine has rebooted.
rfx=$(mktemp -d); rvar=$(mktemp -d)
: > "$rfx/reboot-required"; printf 'bootA\n' > "$rfx/boot-id"
env GDAY_FIXTURE_DIR="$rfx" GDAY_VAR="$rvar" "$gday" --updates 2>/dev/null || true
# reboot_line <label> <yes|no> — is "Reboot required" in STATUS?
reboot_line() {
  local out got=no
  out=$(env GDAY_FIXTURE_DIR="$rfx" GDAY_VAR="$rvar" "$gday" --section status 2>/dev/null) || true
  if grep -qF 'Reboot required' <<< "$out"; then got=yes; fi
  if [[ $got == "$2" ]]; then ok "reboot/$1"; else fail "reboot/$1: shown=$got, want $2"; fi
}
reboot_line cached-this-boot yes
printf 'bootB\n' > "$rfx/boot-id"
reboot_line cached-before-reboot no
printf 'updates=0\nreboot=1\n' > "$rvar/updates.txt"
reboot_line cache-without-boot-id yes
rm -rf "$rfx" "$rvar"

# ── Summary ───────────────────────────────────────────────────────────────────
echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
