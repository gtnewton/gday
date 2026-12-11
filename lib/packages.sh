#!/usr/bin/env bash
# packages.sh — EXPLICITLY INSTALLED section (CLAUDE.md §11). Static tier
# writes the full explicit-package list to pkgs.txt; assemble shows just the
# count and a pointer to the file — not the names themselves, which on a
# real machine (hundreds of packages) blew well past a useful line count for
# a login banner. Snaps and system flatpaks get their own lists (snaps.txt,
# flatpaks.txt); pipx/cargo/npm are out of scope.

[[ -n ${GDAY_PACKAGES_SH:-} ]] && return 0
GDAY_PACKAGES_SH=1

# Ubuntu's seed metapackages; only those actually installed count as base.
readonly GDAY_APT_SEEDS='ubuntu-minimal ubuntu-standard ubuntu-desktop-minimal ubuntu-desktop ubuntu-server-minimal ubuntu-server ubuntu-cloud-minimal'

# packages::_apt_seeds — installed packages that *are* the base install, by
# metadata rather than by name: Essential, Priority required/important/
# standard (Debian policy's base + "standard system utilities"), Section
# kernel or */kernel (kernel and firmware the installer picked for the
# hardware), Debian tasks (task-*), and installed Ubuntu seed metapackages.
packages::_apt_seeds() {
  # shellcheck disable=SC2016  # dpkg-query's own ${field} syntax
  gday::probe dpkg-seeds dpkg-query -W \
      -f='${db:Status-Abbrev}\t${Package}\t${Priority}\t${Section}\t${Essential}\n' \
    | awk -F'\t' -v seeds=" $GDAY_APT_SEEDS " '
        $1 ~ /^ii/ && ($3 ~ /^(required|important|standard)$/ || $5 == "yes" \
          || $4 ~ /(^|\/)kernel$/ || $2 ~ /^task-/ || index(seeds, " " $2 " ")) { print $2 }'
}

# packages::_apt_baseline — the seeds plus everything they pull in (Depends,
# Pre-Depends and Recommends, recursively — apt installs Recommends by
# default, so they are part of the base install too). apt-mark showmanual
# would otherwise list the installer's whole package set: on a fresh Debian
# server that is ~200 "manual" packages, from libc6 to grep.
packages::_apt_baseline() {
  local -a seeds=()
  mapfile -t seeds < <(packages::_apt_seeds)
  (( ${#seeds[@]} )) || return 0
  printf '%s\n' "${seeds[@]}"
  # apt-cache depends --recurse reads local cache only; never syncs.
  gday::probe apt-baseline apt-cache depends --recurse --installed \
      --no-suggests --no-conflicts --no-breaks --no-replaces --no-enhances \
      -- "${seeds[@]}" \
    | awk '/^[[:alnum:]]/{print $1}'
}

# packages::query — one explicit-package name per line for the detected PM.
packages::query() {
  case ${GDAY_PM:-} in
    apt)
      local manual baseline
      manual=$(gday::probe apt-showmanual apt-mark showmanual)
      baseline=$(packages::_apt_baseline)
      # Subtract the base install (required, or the list is 200+).
      comm -23 <(sort -u <<< "$manual") <(sort -u <<< "$baseline")
      ;;
    dnf)
      gday::probe dnf-userinstalled dnf repoquery --userinstalled --qf '%{name}\n' \
        | grep -v '^@' || true
      ;;
    pacman)
      comm -23 \
        <(gday::probe pacman-qqe pacman -Qqe | sort -u) \
        <(gday::probe pacman-base pacman -Qqg base base-devel | awk '{print $2}' | sort -u)
      ;;
    zypper)
      gday::probe zypper-installed zypper se -i -t package \
        | awk -F'|' '$1 ~ /i\+/ {gsub(/ /,"",$2); print $2}'
      ;;
    *) return 0 ;;
  esac
}

# packages::_snapdir — where snaps are mounted: /snap (Debian/Ubuntu) or
# /var/lib/snapd/snap (Fedora, Arch).
packages::_snapdir() {
  if [[ -d /snap ]]; then printf '/snap'; else printf '/var/lib/snapd/snap'; fi
}

# packages::snap_query — snaps a person installed, one per line. snapd keeps
# no "installed by user" flag, so strip what was pulled in, from each snap's
# own meta/snap.yaml (plain file reads — no REST API, no JSON, no name list):
#   1. type base/core/os/snapd/gadget/kernel — the platform, not an install;
#   2. named as a default-provider by another installed snap — a dependency;
#   3. no top-level apps: key — a content/runtime-only snap.
# A runtime pulled in through an interface snapd resolves implicitly (e.g.
# mesa-2404) still counts; the total is a summary, not an audit.
packages::snap_query() {
  command -v snap >/dev/null 2>&1 || [[ -n ${GDAY_FIXTURE_DIR:-} ]] || return 0
  local dir name yaml type p
  local -a names=()
  local -A typ=() apps=() provider=()
  dir=$(packages::_snapdir)
  mapfile -t names < <(gday::probe snap-list snap list \
    | awk 'NR > 1 && $1 ~ /^[a-z0-9][a-z0-9-]*$/ { print $1 }')
  for name in "${names[@]}"; do
    yaml=$(gday::read_proc "snap-yaml-$name" "$dir/$name/current/meta/snap.yaml")
    type=$(awk -F': *' '/^type:/ { gsub(/["\047 ]/, "", $2); print $2; exit }' <<< "$yaml")
    typ[$name]=$type
    if grep -q '^apps:' <<< "$yaml"; then apps[$name]=1; fi
    while IFS= read -r p; do
      [[ -n $p ]] && provider[$p]=1
    done < <(awk -F': *' '/^[[:space:]]+default-provider:/ {
               v = $2; gsub(/["\047 ]/, "", v); sub(/:.*/, "", v); print v }' <<< "$yaml")
  done
  for name in "${names[@]}"; do
    case ${typ[$name]} in base|core|os|snapd|gadget|kernel) continue ;; esac
    [[ -z ${provider[$name]:-} ]] || continue
    [[ -n ${apps[$name]:-} ]] || continue
    printf '%s\n' "$name"
  done
}

# packages::flatpak_query — flatpak apps in the *system* installation.
# --app already excludes runtimes and extensions. Per-user installs are
# deliberately not listed: they live in each user's home, and this list is a
# world-readable file.
packages::flatpak_query() {
  command -v flatpak >/dev/null 2>&1 || [[ -n ${GDAY_FIXTURE_DIR:-} ]] || return 0
  gday::probe flatpak-list flatpak list --app --system --columns=application \
    | awk '$1 ~ /^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$/ { print $1 }'
}

# packages::_build_list <name> <query-fn> — write <query-fn>'s output, sorted
# and de-duplicated, to <name>.txt. Nothing found (or no such tool) removes
# the file, so an uninstalled snapd leaves no stale count behind.
packages::_build_list() {
  local name=$1 fn=$2 tmp
  mkdir -p "$GDAY_VAR"
  tmp=$(mktemp "${GDAY_VAR}/.${name}.XXXXXX") || return 1
  "$fn" 2>/dev/null | sed '/^[[:space:]]*$/d' | sort -u > "$tmp" || true
  if [[ -s $tmp ]]; then
    chmod 0644 "$tmp"
    mv -f "$tmp" "$GDAY_VAR/${name}.txt"
  else
    rm -f "$tmp" "$GDAY_VAR/${name}.txt"
  fi
}

gday::snaps_build()    { packages::_build_list snaps packages::snap_query; }
gday::flatpaks_build() { packages::_build_list flatpaks packages::flatpak_query; }

# gday::packages_build — write the sorted, de-duplicated full list to pkgs.txt.
gday::packages_build() {
  mkdir -p "$GDAY_VAR"
  local tmp
  tmp=$(mktemp "${GDAY_VAR}/.pkgs.XXXXXX") || return 1
  packages::query 2>/dev/null | sed '/^[[:space:]]*$/d' | sort -u > "$tmp" || true
  chmod 0644 "$tmp"
  mv -f "$tmp" "$GDAY_VAR/pkgs.txt"
}

# packages::_format_count <n> — thousands-separated integer ("1,000").
packages::_format_count() {
  printf '%d' "$1" | sed ':a;s/\B[0-9]\{3\}\>/,&/;ta'
}

# packages::_count <file> — non-blank lines in <file>; 0 if unreadable.
packages::_count() {
  if [[ -r $1 ]]; then grep -c '[^[:space:]]' "$1" || true; else printf 0; fi
}

# packages::_n <count> <noun> — "1 snap", "1,200 packages".
packages::_n() {
  printf '%s %s%s' "$(packages::_format_count "$1")" "$2" "$([[ $1 -ne 1 ]] && printf s)"
}

# gday::packages_section — assemble EXPLICITLY INSTALLED: a count and a
# pointer to the full list, not the names themselves (§9 length budget —
# hundreds of package names wrapped across several lines is exactly the "long
# enough to scroll" case that budget exists to catch). Snaps and flatpaks
# join the same row when present; without them the output is unchanged.
gday::packages_section() {
  render::header '📦' 'EXPLICITLY INSTALLED'
  local total snaps flatpaks value
  local -a files=()
  [[ -r $GDAY_VAR/pkgs.txt || -r $GDAY_VAR/snaps.txt || -r $GDAY_VAR/flatpaks.txt ]] || return 0
  total=$(packages::_count "$GDAY_VAR/pkgs.txt")
  snaps=$(packages::_count "$GDAY_VAR/snaps.txt")
  flatpaks=$(packages::_count "$GDAY_VAR/flatpaks.txt")
  if (( snaps == 0 && flatpaks == 0 )); then
    render::row 'Count' "$(packages::_n "$total" package) manually installed"
    if (( total > 0 )); then render::cont "→ cat ${GDAY_VAR}/pkgs.txt"; fi
    return 0
  fi
  local -a parts=()
  if (( total > 0 )); then parts+=("$(packages::_n "$total" package)"); files+=(pkgs); fi
  if (( snaps > 0 )); then parts+=("$(packages::_n "$snaps" snap)"); files+=(snaps); fi
  if (( flatpaks > 0 )); then parts+=("$(packages::_n "$flatpaks" flatpak)"); files+=(flatpaks); fi
  value=$(printf '%s · ' "${parts[@]}"); value=${value% · }
  render::row 'Count' "$value"
  if (( ${#files[@]} == 1 )); then
    render::cont "→ cat ${GDAY_VAR}/${files[0]}.txt"
  else
    local joined
    joined=$(IFS=,; printf '%s' "${files[*]}")
    render::cont "→ cat ${GDAY_VAR}/{${joined}}.txt"
  fi
}
