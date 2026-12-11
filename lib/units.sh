#!/usr/bin/env bash
# units.sh — failed systemd unit triage (CLAUDE.md §11 Services). Assemble
# tier. Data only: which units failed, their metadata, their failure history,
# and a severity for each. status::services (lib/status.sh) renders it.
#
# Severity is inferred from metadata + history, never from a list of known
# names. The only name lists are the operator's own: GDAY_UNITS_CRITICAL
# (importance to *this* machine cannot be inferred — ssh and cups have
# identical metadata) and GDAY_UNITS_IGNORE.
#
# History lives in $GDAY_VAR/failed-units.state (one TSV line per unit, ≤ 50,
# pruned after GDAY_UNITS_HISTORY_DAYS). It counts failure *events*, not
# observations: the refresh sees a still-failed unit 288 times a day, so an
# event is keyed by boot id + the unit's InactiveEnterTimestampMonotonic.
# Only `gday --write-motd` (GDAY_UNITS_RECORD=1) writes it; a preview merges
# the same way in memory, so it shows what the next motd will.

[[ -n ${GDAY_UNITS_SH:-} ]] && return 0
GDAY_UNITS_SH=1

readonly GDAY_UNITS_STATE_MAX=50
readonly GDAY_UNITS_REPEAT_EVENTS=3   # ≥ this many failure events ⇒ repeated
readonly GDAY_UNITS_REPEAT_BOOTS=2    # failed on ≥ this many boots ⇒ repeated
readonly GDAY_UNITS_SHOW_PROPS='Id,Description,Type,LoadState,ActiveState,SubState,UnitFileState,Result,ExecMainCode,ExecMainStatus,InactiveEnterTimestampMonotonic'

# units::failed_names — unit names from `systemctl --failed --no-legend` on
# stdin, one per line. Modern systemd prefixes each row with a state glyph
# (●), so take the first field ending in a known unit suffix — works with or
# without the glyph column.
units::failed_names() {
  awk '{
    for (i = 1; i <= NF; i++) {
      if ($i ~ /\.(service|socket|target|mount|automount|swap|timer|path|slice|scope|device)$/) {
        print $i; next
      }
    }
    if (NF) print $1
  }'
}

# units::_valid_name <name> — a plausible unit name; also keeps anything that
# could read as an option away from `systemctl show`.
units::_valid_name() {
  [[ $1 =~ ^[A-Za-z0-9:_.@\\-]+$ && $1 != -* ]]
}

# units::_match <list> <unit> — <unit> matches a glob in the space-separated
# <list>. A pattern without a dot also matches a .service by its bare name
# (`casper-md5check` ≡ `casper-md5check.service`). Split with read -a, not
# an unquoted expansion, so a glob is never expanded against the cwd.
units::_match() {
  local list=$1 unit=$2 p
  local -a pats
  read -ra pats <<< "$list"
  for p in "${pats[@]}"; do
    # shellcheck disable=SC2053  # glob match is the point (both tests)
    if [[ $unit == $p ]] || [[ $p != *.* && ${unit%.service} == $p ]]; then return 0; fi
  done
  return 1
}

# units::classify <unit> <has_meta> <type> <load> <unitfilestate> <result>
#                 <events> <boots>
# Prints "<severity> <reason>". First match wins (planning/failed-unit-
# triage.md). Severities: ignore, critical, investigate, info.
units::classify() {
  local unit=$1 meta=$2 type=$3 load=$4 ufs=$5 result=$6 events=$7 boots=$8
  if units::_match "${GDAY_UNITS_IGNORE:-}" "$unit"; then echo 'ignore ignored'; return 0; fi
  if units::_match "${GDAY_UNITS_CRITICAL:-}" "$unit"; then echo 'critical critical'; return 0; fi
  if [[ $meta != 1 ]]; then echo 'investigate unknown'; return 0; fi
  case $load in
    not-found) echo 'info gone'; return 0 ;;
    masked)    echo 'info masked'; return 0 ;;
  esac
  if [[ $result == dependency ]]; then echo 'info dependency'; return 0; fi
  if [[ $result == start-limit-hit ]]; then echo 'investigate looping'; return 0; fi
  if (( events >= GDAY_UNITS_REPEAT_EVENTS || boots >= GDAY_UNITS_REPEAT_BOOTS )); then
    echo 'investigate repeated'; return 0
  fi
  if [[ $type != oneshot ]]; then
    case $ufs in
      enabled|enabled-runtime|static|generated|indirect|alias|linked|linked-runtime|'')
        echo 'investigate down'; return 0 ;;
    esac
    echo 'info disabled'; return 0
  fi
  echo 'info oneshot'
}

# units::result_text <Result> <ExecMainStatus> — plain words for why.
units::result_text() {
  case $1 in
    exit-code)       if [[ $2 =~ ^[0-9]+$ && $2 != 0 ]]; then printf 'exit status %s' "$2"; else printf 'exit code'; fi ;;
    timeout)         printf 'timed out' ;;
    signal)          printf 'killed by signal' ;;
    core-dump)       printf 'crashed' ;;
    watchdog)        printf 'watchdog timeout' ;;
    start-limit-hit) printf 'restarting too often' ;;
    dependency)      printf 'dependency failed' ;;
    resources)       printf 'out of resources' ;;
    oom-kill)        printf 'killed by the OOM killer' ;;
    '')              ;;
    *)               printf '%s' "$1" ;;
  esac
}

# --- systemctl show ----------------------------------------------------------
# units::_parse_show — `systemctl show` blocks on stdin (blank-line separated)
# into the S_* arrays, keyed by Id; S_ids keeps block order.
units::_parse_show() {
  declare -gA S_desc=() S_type=() S_load=() S_ufs=() S_result=() S_status=() S_mono=()
  declare -ga S_ids=()
  local line k v id='' desc='' type='' load='' ufs='' result='' status='' mono='' seen=0
  _units_commit() {
    if (( seen )) && [[ -n $id ]]; then
      S_ids+=("$id")
      S_desc[$id]=$desc S_type[$id]=$type S_load[$id]=$load S_ufs[$id]=$ufs
      S_result[$id]=$result S_status[$id]=$status S_mono[$id]=$mono
    fi
    id='' desc='' type='' load='' ufs='' result='' status='' mono='' seen=0
  }
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ -z $line ]]; then _units_commit; continue; fi
    [[ $line == *=* ]] || continue
    k=${line%%=*} v=${line#*=} seen=1
    case $k in
      Id)                              id=$v ;;
      Description)                     desc=$v ;;
      Type)                            type=$v ;;
      LoadState)                       load=$v ;;
      UnitFileState)                   ufs=$v ;;
      Result)                          result=$v ;;
      ExecMainStatus)                  status=$v ;;
      InactiveEnterTimestampMonotonic) mono=$v ;;
    esac
  done
  _units_commit
  unset -f _units_commit
}

# --- history -----------------------------------------------------------------
# State line: unit first last events boots key boot result state (TAB).
units::_state_file() { printf '%s/failed-units.state' "$GDAY_VAR"; }

units::_state_load() {
  declare -gA H_first=() H_last=() H_events=() H_boots=() H_key=() H_boot=() H_result=() H_state=()
  local f u first last events boots key boot result state
  f=$(units::_state_file)
  [[ -r $f ]] || return 0
  while IFS=$'\t' read -r u first last events boots key boot result state; do
    units::_valid_name "$u" || continue
    [[ $first =~ ^[0-9]+$ && $last =~ ^[0-9]+$ && $events =~ ^[0-9]+$ && $boots =~ ^[0-9]+$ ]] || continue
    [[ $state == failed || $state == recovered ]] || continue
    H_first[$u]=$first H_last[$u]=$last H_events[$u]=$events H_boots[$u]=$boots
    H_key[$u]=$key H_boot[$u]=$boot H_result[$u]=$result H_state[$u]=$state
  done < "$f"
}

# units::_state_observe <unit> <key> <boot> <result> <now> — fold one
# currently-failed unit into H_*: a new key is a new failure event.
units::_state_observe() {
  local u=$1 key=$2 boot=$3 result=$4 now=$5
  if [[ -z ${H_first[$u]:-} ]]; then
    H_first[$u]=$now H_events[$u]=1 H_boots[$u]=1
  elif [[ ${H_key[$u]} != "$key" ]]; then
    # Counts copied to plain locals: an associative subscript inside $(( ))
    # is evaluated, and unit names are data (§17).
    local e=${H_events[$u]} b=${H_boots[$u]}
    H_events[$u]=$(( e + 1 ))
    if [[ ${H_boot[$u]} != "$boot" ]]; then H_boots[$u]=$(( b + 1 )); fi
  fi
  H_last[$u]=$now H_key[$u]=$key H_boot[$u]=$boot H_result[$u]=${result:--} H_state[$u]=failed
}

# units::_state_finish <now> <failed-unit…> — units not failing now are
# recovered (counts kept, so a re-failure reads as repeated); entries not
# seen failing within GDAY_UNITS_HISTORY_DAYS are dropped.
units::_state_finish() {
  local now=$1; shift
  local -A failing=()
  local u last days=${GDAY_UNITS_HISTORY_DAYS:-14}
  for u in "$@"; do failing[$u]=1; done
  for u in "${!H_first[@]}"; do
    if [[ -z ${failing[$u]:-} ]]; then H_state[$u]=recovered; fi
    last=${H_last[$u]}
    if (( now - last > days * 86400 )); then
      unset 'H_first[$u]' 'H_last[$u]' 'H_events[$u]' 'H_boots[$u]' \
            'H_key[$u]' 'H_boot[$u]' 'H_result[$u]' 'H_state[$u]'
    fi
  done
}

# units::_state_save — atomic, 0644, newest ≤ GDAY_UNITS_STATE_MAX lines.
# Only when GDAY_UNITS_RECORD=1 (gday --write-motd); a failed write warns.
units::_state_save() {
  [[ ${GDAY_UNITS_RECORD:-0} == 1 ]] || return 0
  local f tmp u
  f=$(units::_state_file)
  tmp=$(mktemp "${GDAY_VAR}/.failed-units.XXXXXX" 2>/dev/null) || {
    printf 'gday: warning: cannot write %s\n' "$f" >&2; return 0; }
  for u in "${!H_first[@]}"; do
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$u" "${H_first[$u]}" "${H_last[$u]}" \
      "${H_events[$u]}" "${H_boots[$u]}" "${H_key[$u]}" "${H_boot[$u]}" \
      "${H_result[$u]}" "${H_state[$u]}"
  done | sort -t $'\t' -k3,3nr -k1,1 | head -n "$GDAY_UNITS_STATE_MAX" > "$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$f" 2>/dev/null || { rm -f "$tmp"; printf 'gday: warning: cannot write %s\n' "$f" >&2; }
}

# --- triage ------------------------------------------------------------------
# units::triage — probe, merge history, classify. One TSV line per currently
# failed unit:
#   severity reason unit events boots oneshot result_text description
units::triage() {
  local out now boot i u id meta key sr sev reason oneshot
  local -a names=() valid=()
  out=$(gday::probe systemctl-failed systemctl --failed --no-legend)
  mapfile -t names < <(units::failed_names <<< "$out")
  for u in "${names[@]}"; do
    if units::_valid_name "$u"; then valid+=("$u"); fi
  done

  declare -gA S_desc=() S_type=() S_load=() S_ufs=() S_result=() S_status=() S_mono=()
  declare -ga S_ids=()
  if (( ${#valid[@]} )); then
    units::_parse_show < <(gday::probe systemctl-show-failed \
      systemctl show -p "$GDAY_UNITS_SHOW_PROPS" -- "${valid[@]}")
  fi

  now=${GDAY_NOW:-$(printf '%(%s)T' -1)}
  boot=$(gday::read_proc boot-id /proc/sys/kernel/random/boot_id)
  boot=${boot:-unknown}
  units::_state_load

  i=0
  for u in "${names[@]}"; do
    id=$u
    # Match by Id; fall back to block order (an alias resolves to its
    # canonical Id) only when every unit got exactly one block.
    if [[ -z ${S_load[$id]+x} && ${#S_ids[@]} -eq ${#names[@]} ]]; then id=${S_ids[$i]}; fi
    i=$(( i + 1 ))
    if [[ -n ${S_load[$id]+x} && -n ${S_load[$id]} ]]; then meta=1; else meta=0; fi
    if (( meta )) && [[ ${S_mono[$id]} =~ ^[0-9]+$ && ${S_mono[$id]} != 0 ]]; then
      key=$boot:${S_mono[$id]}
    else
      key="$boot:?"
    fi
    units::_valid_name "$u" && units::_state_observe "$u" "$key" "$boot" "${S_result[$id]:-}" "$now"
    sr=$(units::classify "$u" "$meta" "${S_type[$id]:-}" "${S_load[$id]:-}" \
      "${S_ufs[$id]:-}" "${S_result[$id]:-}" "${H_events[$u]:-1}" "${H_boots[$u]:-1}")
    sev=${sr%% *} reason=${sr#* }
    if [[ ${S_type[$id]:-} == oneshot ]]; then oneshot=1; else oneshot=0; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$sev" "$reason" "$u" \
      "${H_events[$u]:-1}" "${H_boots[$u]:-1}" "$oneshot" \
      "$(units::result_text "${S_result[$id]:-}" "${S_status[$id]:-}")" \
      "$(render::sanitize "${S_desc[$id]:-}")"
  done

  units::_state_finish "$now" "${names[@]}"
  units::_state_save
}
