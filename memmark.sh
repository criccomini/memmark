#!/usr/bin/env bash
# memmark.sh - Sample memory usage of a process and all descendants, output CSV, optional chart
# Portable to macOS and Linux. Default is fast mode; Linux smaps metrics only with --smaps.

set -euo pipefail
IFS=$' \t\n'

# Preserve caller's LC_ALL for launched commands while forcing C locale for internal tools
ORIG_LC_ALL_SET=0
ORIG_LC_ALL=""
if [[ ${LC_ALL+x} == x ]]; then
  ORIG_LC_ALL_SET=1
  ORIG_LC_ALL="$LC_ALL"
fi
export LC_ALL=C

# Globals used by traps
ROOT_PID=""
LAUNCHED=0
STOP_REQUESTED=0
INT_COUNT=0
SLEEP_PID=""
NOW_MS_METHOD=""
GRAPH_LIVE=0
GRAPH_DRAWN=0

VERSION="0.1.0"

usage() {
  cat <<USAGE
memmark v${VERSION} - sample memory usage over time

Usage:
  memmark.sh --pid <PID> [options]
  memmark.sh [options] -- <COMMAND ...>

Options:
  --pid <PID>           Attach to an existing PID (mutually exclusive with command).
  --interval <DUR>      Sampling interval (e.g., 200ms, 1s, 2m). Default: 1s.
  --duration <DUR>      Maximum duration to run (e.g., 30s, 5m). Default: until target exits.
  --out <PATH>          CSV output path. Use - for stdout. Default: memmark.csv
  --graph               Draw live RSS and VSZ graphs on stderr (one snapshot when redirected).
  --smaps               Linux: enable PSS/swap via /proc/<pid>/smaps (higher overhead; off by default).
  --chart <PNG>         If set and gnuplot is available, generate chart to given PNG path.
  -h, --help            Show this help.

CSV columns:
  timestamp,unix_ms,root_pid,pid_count,rss_kib,vsz_kib,swap_kib,pss_kib,phys_footprint_kib,mapped_regions
USAGE
}

log() { printf '[memmark] %s\n' "$*" >&2; }
warn() { printf '[memmark][warn] %s\n' "$*" >&2; }
err() { printf '[memmark][error] %s\n' "$*" >&2; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

require_opt_arg() {
  local opt="$1" argc="$2"
  if [[ $argc -lt 2 ]]; then
    err "Option $opt requires an argument"
    usage >&2
    exit 2
  fi
}

# Parse human durations into milliseconds. Supports: ms, s, m, h. Allows decimals.
# e.g., 200ms -> 200; 1s -> 1000; 2.5s -> 2500; 2m -> 120000
parse_duration_to_ms() {
  local input="$1"
  if [[ -z "$input" ]]; then
    err "Invalid duration: (empty)"; exit 2
  fi
  local num unit
  if [[ "$input" =~ ^([0-9]+(\.[0-9]+)?)(ms|s|m|h)$ ]]; then
    num="${BASH_REMATCH[1]}"; unit="${BASH_REMATCH[3]}"
  elif [[ "$input" =~ ^([0-9]+(\.[0-9]+)?)$ ]]; then
    # Treat bare number as seconds
    num="${BASH_REMATCH[1]}"; unit="s"
  else
    err "Invalid duration: $input"; exit 2
  fi
  case "$unit" in
    ms) awk -v n="$num" 'BEGIN{printf "%.0f", n}' ;;
    s)  awk -v n="$num" 'BEGIN{printf "%.0f", n*1000}' ;;
    m)  awk -v n="$num" 'BEGIN{printf "%.0f", n*60*1000}' ;;
    h)  awk -v n="$num" 'BEGIN{printf "%.0f", n*3600*1000}' ;;
    *)  echo 0 ;;
  esac
}

# Some versions of uutils date drop leading zeros in %3N. Take the first
# three digits of the full nanosecond field and reject unsupported formats.
date_ms() {
  local stamp
  stamp=$("$1" +%s.%N) || return 1
  [[ $stamp =~ ^([0-9]+)\.([0-9]{3})[0-9]{6}$ ]] || return 1
  printf '%s%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}

detect_now_ms_method() {
  local cmd
  for cmd in gdate date; do
    if have_cmd "$cmd" && date_ms "$cmd" >/dev/null 2>&1; then
      NOW_MS_METHOD="$cmd"
      return
    fi
  done
  if have_cmd python3; then NOW_MS_METHOD="python3"; return; fi
  if have_cmd python; then NOW_MS_METHOD="python"; return; fi
  if have_cmd perl; then NOW_MS_METHOD="perl"; return; fi
  NOW_MS_METHOD="date_s"
}

# Current Unix epoch milliseconds, with fallbacks for macOS/BSD without GNU date
now_ms() {
  if [[ -z "$NOW_MS_METHOD" ]]; then
    detect_now_ms_method
  fi
  case "$NOW_MS_METHOD" in
    gdate|date) date_ms "$NOW_MS_METHOD" ;;
    python3) python3 -c 'import time; print(int(time.time()*1000))' ;;
    python)  python -c 'import time; print(int(time.time()*1000))' ;;
    perl)    perl -MTime::HiRes=time -e 'printf("%d\n", int(time()*1000))' ;;
    *)       printf "%d\n" $(( $(date +%s) * 1000 )) ;;
  esac
}

iso8601_utc() {
  # Use UTC Zulu timestamp to match README examples
  if have_cmd gdate; then gdate -u +%Y-%m-%dT%H:%M:%SZ || true; else date -u +%Y-%m-%dT%H:%M:%SZ || true; fi
}

# Return 0 if pid is a valid positive integer, exists, and is not a zombie; else 1.
# Uses ps so processes owned by other users (where kill -0 returns EPERM) are detected accurately.
pid_alive() {
  local pid="${1:-}"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  local st
  st=$(ps -o state= -p "$pid" 2>/dev/null || true)
  st=${st//[[:space:]]/}
  [[ -n "$st" && "$st" != Z* ]]
}

OS=$(uname -s)
IS_DARWIN=0; IS_LINUX=0
case "$OS" in
  Darwin) IS_DARWIN=1 ;;
  Linux)  IS_LINUX=1  ;;
  *) warn "Unsupported OS $OS. Some features may not work." ;;
esac

# Collect descendant PIDs including root, using ps pid/ppid/state (portable).
# Emits nothing if root is not alive or is a zombie.
collect_descendants() {
  local root="$1"
  [[ "$root" =~ ^[1-9][0-9]*$ ]] || return 0
  ps -eo pid=,ppid=,state= 2>/dev/null | awk -v root="$root" '
    $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
      if (substr($3, 1, 1) == "Z") next
      alive[$1] = 1
      ppid[$1] = $2
    }
    END {
      if (!(root in alive)) exit 0
      in_tree[root] = 1
      changed = 1
      while (changed) {
        changed = 0
        for (p in alive) {
          if (!(p in in_tree) && (ppid[p] in in_tree)) {
            in_tree[p] = 1
            changed = 1
          }
        }
      }
      for (p in in_tree) print p
    }
  ' || true
}

sum_ps_rss_vsz_kib() {
  local pids=("$@")
  if [[ ${#pids[@]} -eq 0 ]]; then return 1; fi
  # Build comma-separated list for ps -p (portable on macOS & Linux)
  local csv
  csv=$(printf ",%s" "${pids[@]}"); csv=${csv:1}
  # Sum rss and vsz; both are in KiB on Linux and macOS
  local out
  if ! out=$(ps -o rss=,vsz= -p "$csv" 2>/dev/null | awk '
    NF >= 2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ { rss += $1; vsz += $2; n++ }
    END { if (n > 0) printf "%.0f %.0f", rss, vsz; else exit 1 }
  '); then
    return 1
  fi
  echo "$out"
}

linux_smaps_pss_swap() {
  local total_pss=0 total_swap=0 any_ok=0
  local pid smap out pss swap
  for pid in "$@"; do
    smap="/proc/$pid/smaps"
    [[ -r "$smap" ]] || continue
    if out=$(awk '/^Pss:/ {p+=$2} /^Swap:/ {s+=$2} END{printf "%.0f %.0f", p+0, s+0}' "$smap" 2>/dev/null); then
      read -r pss swap <<<"$out"
      if [[ "$pss" =~ ^[0-9]+$ && "$swap" =~ ^[0-9]+$ ]]; then
        total_pss=$(( total_pss + pss ))
        total_swap=$(( total_swap + swap ))
        any_ok=1
      fi
    fi
  done
  if [[ $any_ok -eq 1 ]]; then
    printf "%d %d\n" "$total_pss" "$total_swap"
  else
    return 1
  fi
}

linux_mapped_regions() {
  local total=0 any_ok=0
  local pid maps c
  for pid in "$@"; do
    maps="/proc/$pid/maps"
    [[ -r "$maps" ]] || continue
    # Open inside awk (not shell redirection) so EACCES/ENOENT/ESRCH never leak stderr or corrupt output
    if c=$(awk 'END{printf "%d", NR+0}' "$maps" 2>/dev/null); then
      if [[ "$c" =~ ^[0-9]+$ ]]; then
        total=$(( total + c ))
        any_ok=1
      fi
    fi
  done
  if [[ $any_ok -eq 1 ]]; then
    echo "$total"
  else
    return 1
  fi
}

signal_tree() {
  local sig="$1" root="$2"
  [[ -z "$root" ]] && return 0
  local pids=() _p
  while IFS= read -r _p; do
    [[ -n "$_p" ]] && pids+=("$_p")
  done < <(collect_descendants "$root")
  if [[ ${#pids[@]} -gt 0 ]]; then
    kill -"$sig" "${pids[@]}" 2>/dev/null || true
  else
    kill -"$sig" "$root" 2>/dev/null || true
  fi
}

# shellcheck disable=SC2329 # invoked indirectly via INT/TERM traps
interrupt_sleep() {
  if [[ -n "${SLEEP_PID:-}" ]]; then
    kill -TERM "$SLEEP_PID" 2>/dev/null || true
  fi
}

# shellcheck disable=SC2329 # invoked indirectly via INT/TERM traps
graph_clear_live() {
  if [[ ${GRAPH_LIVE:-0} -eq 1 && ${GRAPH_DRAWN:-0} -eq 1 ]]; then
    printf '\033[J' >&2
    GRAPH_DRAWN=0
  fi
}

# shellcheck disable=SC2329 # invoked via trap on_sigint INT
on_sigint() {
  STOP_REQUESTED=1
  INT_COUNT=$((INT_COUNT+1))
  interrupt_sleep
  graph_clear_live
  # Only forward to launched commands; do not kill attached PIDs we didn't start.
  if [[ $LAUNCHED -eq 1 && -n "$ROOT_PID" ]]; then
    local sig="INT"
    if [[ $INT_COUNT -ge 3 ]]; then sig="KILL"; elif [[ $INT_COUNT -ge 2 ]]; then sig="TERM"; fi
    signal_tree "$sig" "$ROOT_PID"
  fi
}

# shellcheck disable=SC2329 # invoked via trap on_sigterm TERM
on_sigterm() {
  STOP_REQUESTED=1
  interrupt_sleep
  graph_clear_live
  if [[ $LAUNCHED -eq 1 && -n "$ROOT_PID" ]]; then
    signal_tree TERM "$ROOT_PID"
  fi
}

# macOS: sum physical footprint (KiB) and region counts via vmmap -summary.
# Outputs "<phys_kib>,<regions>" where either side is empty if unavailable.
macos_vmmap_footprint_regions() {
  local total_kib=0 total_regions=0 any_pf=0 any_reg=0 pid out parsed pf reg
  if ! have_cmd vmmap; then printf ",\n"; return 0; fi
  for pid in "$@"; do
    out=$(vmmap -summary "$pid" 2>/dev/null || true)
    [[ -z "$out" ]] && continue

    parsed=$(printf "%s\n" "$out" | awk '
      BEGIN { got_pf = 0; got_reg = 0; in_region_table = 0; seen_malloc = 0 }
      {
        low = tolower($0)
        # Prefer exact "Physical footprint:" (not "(peak)")
        if (!got_pf && low ~ /^[[:space:]]*physical[[:space:]]+footprint[[:space:]]*:/) {
          rest = low
          sub(/^[^:]*:[[:space:]]*/, "", rest)
          if (match(rest, /^[0-9]+([.,][0-9]+)?[[:space:]]*((k|m|g|t)i?b?|b)/)) {
            tok = substr(rest, RSTART, RLENGTH)
            gsub(/[[:space:]]+/, "", tok)
            gsub(/,/, ".", tok)
            num = tok
            sub(/[^0-9.].*$/, "", num)
            unit = tok
            sub(/^[0-9]+(\.[0-9]+)?/, "", unit)
            val = num + 0
            if (unit == "b") kib = int(val / 1024)
            else if (unit == "k" || unit == "kb" || unit == "kib") kib = int(val)
            else if (unit == "m" || unit == "mb" || unit == "mib") kib = int(val * 1024)
            else if (unit == "g" || unit == "gb" || unit == "gib") kib = int(val * 1048576)
            else if (unit == "t" || unit == "tb" || unit == "tib") kib = int(val * 1073741824)
            else kib = -1
            if (kib >= 0) { pf = kib; got_pf = 1 }
          }
        }
        if ($0 ~ /^[[:space:]]*REGION[[:space:]]+TYPE([[:space:]]|$)/) {
          in_region_table = 1
        }
        if ($0 ~ /^[[:space:]]*MALLOC[[:space:]]+ZONE([[:space:]]|$)/) {
          seen_malloc = 1
          in_region_table = 0
        }
        # Match the TOTAL row of the REGION TYPE table (COUNT is the final numeric column)
        if (!got_reg && (in_region_table || !seen_malloc) && $1 == "TOTAL" && NF >= 2 && $NF ~ /^[0-9,]+$/) {
          cnt = $NF
          gsub(/,/, "", cnt)
          if (cnt ~ /^[0-9]+$/) {
            reg = cnt + 0
            got_reg = 1
            in_region_table = 0
          }
        }
      }
      END {
        printf "%s,%s\n", (got_pf ? pf : ""), (got_reg ? reg : "")
      }
    ' || printf ",\n")

    IFS=, read -r pf reg <<<"$parsed"
    if [[ "$pf" =~ ^[0-9]+$ ]]; then
      total_kib=$(( total_kib + pf ))
      any_pf=1
    fi
    if [[ "$reg" =~ ^[0-9]+$ ]]; then
      total_regions=$(( total_regions + reg ))
      any_reg=1
    fi
  done

  local pf_out="" reg_out=""
  [[ $any_pf -eq 1 ]] && pf_out="$total_kib"
  [[ $any_reg -eq 1 ]] && reg_out="$total_regions"
  printf "%s,%s\n" "$pf_out" "$reg_out"
}

write_header_if_needed() {
  local path="$1"
  if [[ "$path" == "-" ]]; then
    echo "timestamp,unix_ms,root_pid,pid_count,rss_kib,vsz_kib,swap_kib,pss_kib,phys_footprint_kib,mapped_regions"
    return
  fi
  # Always overwrite the CSV and write a fresh header
  echo "timestamp,unix_ms,root_pid,pid_count,rss_kib,vsz_kib,swap_kib,pss_kib,phys_footprint_kib,mapped_regions" >"$path"
}

append_csv_row() {
  local path="$1"; shift
  local row="$1"
  if [[ "$path" == "-" ]]; then
    echo "$row"
  else
    echo "$row" >>"$path"
  fi
}

# Keep a bounded window even when CSV goes to stdout. Peaks cover the entire run.
graph_init() {
  GRAPH_ROWS=()
  GRAPH_LIMIT=120
  GRAPH_SIZE=""
  GRAPH_COUNT=0
  GRAPH_RSS_PEAK=0
  GRAPH_VSZ_PEAK=0
  GRAPH_LIVE=0
  GRAPH_DRAWN=0
  GRAPH_COLOR=0
  GRAPH_UTF8=0
  case "${ORIG_LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
    *[Uu][Tt][Ff]*8*) GRAPH_UTF8=1 ;;
  esac
  if [[ -t 2 && -n ${TERM:-} && ${TERM} != dumb ]]; then
    if [[ -z ${NO_COLOR:-} ]]; then GRAPH_COLOR=1; fi
    # Do not redraw over CSV rows sharing the screen.
    if [[ $1 != - || ! -t 1 ]]; then GRAPH_LIVE=1; fi
  fi
}

graph_sample() {
  local row="$1" rss="${2:-0}" vsz="${3:-0}"
  [[ $rss =~ ^[0-9]+$ ]] || rss=0
  [[ $vsz =~ ^[0-9]+$ ]] || vsz=0
  GRAPH_ROWS+=("$row")
  if (( ${#GRAPH_ROWS[@]} > GRAPH_LIMIT )); then
    GRAPH_ROWS=("${GRAPH_ROWS[@]:1}")
  fi
  GRAPH_COUNT=$((GRAPH_COUNT + 1))
  if (( rss > GRAPH_RSS_PEAK )); then GRAPH_RSS_PEAK=$rss; fi
  if (( vsz > GRAPH_VSZ_PEAK )); then GRAPH_VSZ_PEAK=$vsz; fi
}

graph_render() {
  (( GRAPH_COUNT > 0 && ${#GRAPH_ROWS[@]} > 0 )) || return 0
  local start_ms="$1" final="$2" cols=${COLUMNS:-80} lines=${LINES:-24} size="" resolved width height
  if [[ -t 2 ]]; then
    size=$(stty size <&2 2>/dev/null || true)
    if [[ $size =~ ^([1-9][0-9]*)[[:space:]]+([1-9][0-9]*)$ ]]; then
      lines=${BASH_REMATCH[1]}
      cols=${BASH_REMATCH[2]}
    fi
  fi
  [[ $cols =~ ^[1-9][0-9]{0,3}$ ]] || cols=80
  [[ $lines =~ ^[1-9][0-9]{0,3}$ ]] || lines=24
  resolved="${lines} ${cols}"
  # A resize can leave wrapped rows below the new frame.
  if [[ $GRAPH_LIVE -eq 1 && -n $GRAPH_SIZE && $GRAPH_SIZE != "$resolved" ]]; then
    graph_clear_live
  fi
  GRAPH_SIZE=$resolved
  if (( !final && (lines < 6 || cols < 19) )); then return 0; fi
  # Leave the last column free to prevent wrapping. Allow eight lines for labels
  # and spacing plus one for the cursor below the graph.
  width=$((cols > GRAPH_LIMIT ? GRAPH_LIMIT - 1 : cols - 1))
  if (( width < 1 )); then width=1; fi
  height=$((lines >= 19 ? 5 : (lines - 9) / 2))
  if (( width < 36 || height < 2 )); then height=1; fi

  printf '%s\n' "${GRAPH_ROWS[@]}" | awk -F, \
    -v width="$width" -v height="$height" -v start="$start_ms" \
    -v count="$GRAPH_COUNT" -v rss_peak="$GRAPH_RSS_PEAK" -v vsz_peak="$GRAPH_VSZ_PEAK" \
    -v live="$GRAPH_LIVE" -v final="$final" -v color="$GRAPH_COLOR" -v utf8="$GRAPH_UTF8" '
    BEGIN {
      # Split on spaces, not bytes: memmark runs awk in the C locale.
      split(utf8 ? "▁ ▂ ▃ ▄ ▅ ▆ ▇ █" : ". : - = + * # @", block, " ")
      fill = utf8 ? block[8] : ":"
      bar = utf8 ? "│" : "|"
      tick = utf8 ? "┤" : "+"
      dash = utf8 ? "─" : "-"
      compact = (height == 1)
      w = compact ? width : width - 12
      if (color) {
        reset = "\033[0m"; bold = "\033[1m"; dim = "\033[2m"
        cyan = "\033[36m"; violet = "\033[35m"
      }
    }
    function size(k,    v) {
      # Keep formatted sizes <= 10 chars and avoid rounding to 1024.0 in the lower unit.
      if (k < 1024) return sprintf("%.0f KiB", k)
      v = k / 1024
      if (v < 1023.95) return sprintf("%.1f MiB", v)
      v = k / 1048576
      if (v < 1023.95) return sprintf("%.1f GiB", v)
      v = k / 1073741824
      if (v < 99.995) return sprintf("%.2f TiB", v)
      if (v < 1023.95) return sprintf("%.1f TiB", v)
      return sprintf("%.1f PiB", k / 1099511627776)
    }
    function ends(left, right, span,    gap) {
      if (span <= 0) return ""
      if (left == "") return length(right) <= span ? sprintf("%*s", span, right) : substr(right, 1, span)
      gap = span - length(left) - length(right)
      if (gap > 0) return left sprintf("%*s", gap, "") right
      return length(left) <= span ? left : substr(left, 1, span)
    }
    function line(s) {
      frame = frame s (live ? "\033[K" : "") "\n"
      nlines++
    }
    function plot(name, v, peak, ink,    lo,hi,i,x,y,h,level,label,row,cell) {
      lo = hi = v[first]
      for (i=first+1; i<=NR; i++) {
        if (v[i] < lo) lo = v[i]
        if (v[i] > hi) hi = v[i]
      }
      if (!compact) line("")
      line(ink bold ends(name "  " size(v[NR]), "peak " size(peak), width) reset)
      # Interpolate between samples at eight vertical levels per cell.
      for (i=first+1; hi != lo && i<=NR; i++) {
        for (x=col[i-1]; x<=col[i]; x++) {
          h = v[i-1] + (v[i]-v[i-1])*(x-col[i-1])/(col[i]-col[i-1])
          level[x] = 1 + int((h-lo)/(hi-lo)*(height*8-1) + 0.5)
        }
      }
      for (y=height; y>=1; y--) {
        label = ""
        if (hi == lo && y == int((height+1)/2)) label = size(lo)
        if (hi != lo && y == height) label = size(hi)
        if (hi != lo && y == 1) label = size(lo)
        row = ""
        for (x=0; x<w; x++) {
          h = level[x] - (y-1)*8
          if (hi == lo) {
            cell = label == "" ? " " : dash
            if (first == NR) cell = label != "" && x == w-1 ? (utf8 ? "●" : "*") : " "
          } else cell = h <= 0 ? " " : (h > 8 ? fill : block[h])
          row = row cell
        }
        row = ink row reset
        if (!compact) row = dim sprintf("%10s ", label) (label == "" ? bar : tick) reset row
        line(row)
      }
    }
    { ms[NR] = ($2 >= start ? $2 - start : 0); rss[NR] = $5+0; vsz[NR] = $6+0 }
    END {
      first = NR > w ? NR-w+1 : 1
      # Give each sample its own column so a brief spike never disappears.
      col[first] = 0
      span = ms[NR] - ms[first]
      for (i=first+1; i<=NR; i++) {
        t = span > 0 ? (ms[i]-ms[first])/span : (i-first)/(NR-first)
        x = int(t*(w-1) + 0.5)
        if (x <= col[i-1]) x = col[i-1]+1
        if (x > w-1-(NR-i)) x = w-1-(NR-i)
        col[i] = x
      }
      if (!compact) {
        line(bold ends("PID " $3 "   " $4 ($4 == 1 ? " process" : " processes"),
                       count (count == 1 ? " sample" : " samples"), width) reset)
      }
      plot("RSS", rss, rss_peak, cyan)
      plot("VSZ", vsz, vsz_peak, violet)
      if (!compact) {
        axis = utf8 ? "╰" : "+"
        for (i=0; i<w; i++) axis = axis dash
        line(dim "           " axis reset)
        line(dim "            " ends(first == NR ? "" : sprintf("%.2fs", ms[first]/1000),
                                   sprintf("%.2fs", ms[NR]/1000), w) reset)
      }
      # Leave the cursor above the plots between frames. Output from the
      # command can then advance the cursor without being erased on redraw.
      if (live) printf "\033[K\n"
      printf "%s", frame
      if (live && !final) printf "\033[%dA", nlines+1
    }
  ' >&2 || return $?
  if [[ $GRAPH_LIVE -eq 1 ]]; then
    if [[ $final -eq 1 ]]; then
      GRAPH_DRAWN=0
    else
      GRAPH_DRAWN=1
    fi
  fi
}

gnuplot_escape() {
  local sq="'"
  printf '%s' "${1//$sq/$sq$sq}"
}

# Generate a chart via gnuplot using csv at $1 to PNG at $2
generate_chart() {
  local csv="$1" png="$2" title="memmark"
  if ! have_cmd gnuplot; then warn "gnuplot not found; skipping chart"; return 0; fi
  if [[ ! -s "$csv" ]]; then warn "CSV '$csv' missing or empty; skipping chart"; return 0; fi

  local data_rows has_swap has_pos_y
  data_rows=$(awk -F, 'NR>1 && NF>=6 {c++} END{printf "%d", c+0}' "$csv" 2>/dev/null || echo 0)
  if [[ $data_rows -lt 1 ]]; then
    warn "CSV '$csv' has no data rows; skipping chart"
    return 0
  fi
  has_swap=$(awk -F, 'NR>1 && $7 ~ /^[0-9]+$/ && ($7+0) > 0 {found=1; exit} END{printf "%d", found+0}' "$csv" 2>/dev/null || echo 0)
  has_pos_y=$(awk -F, 'NR>1 && (($5 ~ /^[0-9]+$/ && ($5+0) > 0) || ($6 ~ /^[0-9]+$/ && ($6+0) > 0) || ($7 ~ /^[0-9]+$/ && ($7+0) > 0)) {found=1; exit} END{printf "%d", found+0}' "$csv" 2>/dev/null || echo 0)

  local csv_esc png_esc title_esc
  csv_esc=$(gnuplot_escape "$csv")
  png_esc=$(gnuplot_escape "$png")
  title_esc=$(gnuplot_escape "$title")

  local style="lines lw 2"
  if [[ $data_rows -lt 2 ]]; then
    style="points pt 7 ps 1.5"
  fi

  local yscale_cmds=""
  if [[ $has_pos_y -eq 1 ]]; then
    yscale_cmds=$'set logscale y\nset yrange [1:*]'
  fi

  local plot_cmd
  plot_cmd="'${csv_esc}' every ::1 using (column(2)/1000):5 with ${style} title 'RSS KiB'"
  plot_cmd+=", '${csv_esc}' every ::1 using (column(2)/1000):6 with ${style} title 'VSZ KiB'"
  if [[ $has_swap -eq 1 ]]; then
    plot_cmd+=", '${csv_esc}' every ::1 using (column(2)/1000):7 with ${style} title 'SWAP KiB'"
  fi

  gnuplot <<GP
set datafile separator ','
set terminal pngcairo size 1280,720
set output '${png_esc}'
set grid
set key outside
set xdata time
set timefmt '%s'
set format x '%H:%M:%S'
${yscale_cmds}
set title '${title_esc}'
plot ${plot_cmd}
GP
}

# Interruptible sleep so SIGINT/SIGTERM traps fire immediately without aborting under set -e
sleep_seconds() {
  local seconds="$1"
  [[ $STOP_REQUESTED -eq 1 ]] && return 0
  sleep "$seconds" &
  SLEEP_PID=$!
  if [[ $STOP_REQUESTED -eq 1 ]]; then
    kill -TERM "$SLEEP_PID" 2>/dev/null || true
    wait "$SLEEP_PID" 2>/dev/null || true
    SLEEP_PID=""
    return 0
  fi
  wait "$SLEEP_PID" 2>/dev/null || true
  if [[ $STOP_REQUESTED -eq 1 ]]; then
    kill -TERM "$SLEEP_PID" 2>/dev/null || true
    wait "$SLEEP_PID" 2>/dev/null || true
  fi
  SLEEP_PID=""
}

# Wait for launched root process, continuing across trapped signals so 3-stage SIGINT escalation works
wait_for_root() {
  local pid="$1" ec=0
  while :; do
    ec=0
    wait "$pid" 2>/dev/null || ec=$?
    if [[ $ec -gt 128 ]] && pid_alive "$pid"; then
      continue
    fi
    break
  done
  return "$ec"
}

# Stop launched command when --duration expires (TERM, short grace period, then KILL)
stop_launched_on_duration() {
  local pid="$1"
  if ! pid_alive "$pid"; then
    return 0
  fi
  signal_tree TERM "$pid"
  local i=0
  while [[ $i -lt 20 ]]; do
    if ! pid_alive "$pid"; then
      return 0
    fi
    sleep 0.05 2>/dev/null || true
    i=$((i + 1))
  done
  if pid_alive "$pid"; then
    signal_tree KILL "$pid"
  fi
}

main() {
  local root_pid="" pid_set=0 out_path="memmark.csv" interval_ms=1000 duration_ms=0 duration_set=0 do_smaps=0 chart_path="" chart_set=0
  local graph=0
  local -a cmd=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --pid)       require_opt_arg "$1" "$#"; root_pid="$2"; pid_set=1; shift 2 ;;
      --interval)  require_opt_arg "$1" "$#"; interval_ms=$(parse_duration_to_ms "$2"); shift 2 ;;
      --duration)  require_opt_arg "$1" "$#"; duration_ms=$(parse_duration_to_ms "$2"); duration_set=1; shift 2 ;;
      --out)       require_opt_arg "$1" "$#"; out_path="$2"; shift 2 ;;
      --graph)     graph=1; shift ;;
      --smaps)     do_smaps=1; shift ;;
      --chart)     require_opt_arg "$1" "$#"; chart_path="$2"; chart_set=1; shift 2 ;;
      -h|--help)   usage; exit 0 ;;
      --)          shift; if [[ $# -gt 0 ]]; then cmd=("$@"); fi; break ;;
      *)           err "Unknown argument: $1"; usage >&2; exit 2 ;;
    esac
  done

  if [[ $pid_set -eq 1 && ${#cmd[@]} -gt 0 ]]; then err "--pid is mutually exclusive with command"; exit 2; fi
  if [[ $pid_set -eq 0 && ${#cmd[@]} -eq 0 ]]; then err "Provide --pid or a command after -- (see --help for more details)"; exit 2; fi
  if [[ $pid_set -eq 1 && ! "$root_pid" =~ ^[1-9][0-9]*$ ]]; then err "Invalid PID: $root_pid"; exit 2; fi
  if [[ $interval_ms -le 0 ]]; then err "--interval must be greater than 0"; exit 2; fi
  if [[ $duration_set -eq 1 && $duration_ms -le 0 ]]; then err "--duration must be greater than 0"; exit 2; fi
  if [[ -z "$out_path" ]]; then err "--out path cannot be empty"; exit 2; fi
  if [[ $chart_set -eq 1 && -z "$chart_path" ]]; then err "--chart path cannot be empty"; exit 2; fi

  # In attach mode, verify PID is alive before creating/overwriting output CSV
  if [[ ${#cmd[@]} -eq 0 ]]; then
    if ! pid_alive "$root_pid"; then err "PID $root_pid not running"; exit 1; fi
  fi

  # Initialize output CSV before launching any child so failures never orphan a background command
  write_header_if_needed "$out_path"
  if [[ $graph -eq 1 ]]; then graph_init "$out_path"; fi

  # Install traps before launch so signals are handled immediately
  trap on_sigint INT
  trap on_sigterm TERM

  local launched=0 cmd_exit=0 duration_expired=0
  if [[ ${#cmd[@]} -gt 0 ]]; then
    if (( BASH_VERSINFO[0] == 3 )); then
      # With errexit, Bash 3.2's exec returns 1 for a missing path.
      if [[ ${cmd[0]} == */* && ! -e ${cmd[0]} ]]; then
        err "${cmd[0]}: No such file or directory"
        exit 127
      fi
      # Without job control Bash 3.2 ignores INT/QUIT in background jobs
      # even after trap -. Enable it only for launch so signals can be forwarded.
      set -m
    fi
    (
      trap - INT QUIT TERM
      if [[ $ORIG_LC_ALL_SET -eq 1 ]]; then
        export LC_ALL="$ORIG_LC_ALL"
      else
        unset LC_ALL
      fi
      exec "${cmd[@]}"
    ) </dev/null &
    root_pid=$!
    if (( BASH_VERSINFO[0] == 3 )); then set +m; fi
    launched=1
    log "Launched command as PID $root_pid"
  fi

  # Export to globals for trap handlers
  ROOT_PID="$root_pid"
  LAUNCHED=$launched

  detect_now_ms_method

  local start_ms now end_ms
  start_ms=$(now_ms)
  if [[ $duration_ms -gt 0 ]]; then end_ms=$(( start_ms + duration_ms )); else end_ms=0; fi
  local interval_s
  interval_s=$(awk -v ms="$interval_ms" 'BEGIN{printf "%.3f", ms/1000.0}')

  # Sampling loop
  while :; do
    # Stop on user interrupt/termination
    if [[ $STOP_REQUESTED -eq 1 ]]; then break; fi
    if [[ $end_ms -gt 0 ]]; then
      now=$(now_ms)
      if [[ $now -ge $end_ms ]]; then duration_expired=1; break; fi
    fi
    if ! pid_alive "$root_pid"; then break; fi

    # Gather PID tree (compatible with bash 3.2)
    local pids=() _pid
    while IFS= read -r _pid; do
      [[ -n "$_pid" ]] && pids+=("$_pid")
    done < <(collect_descendants "$root_pid")
    if [[ ${#pids[@]} -eq 0 ]]; then break; fi

    local pid_count=${#pids[@]}

    # RSS/VSZ; if all PIDs died before ps ran, stop without emitting a bogus zero row
    local rss_vsz rss_kib vsz_kib
    if ! rss_vsz=$(sum_ps_rss_vsz_kib "${pids[@]}"); then
      break
    fi
    rss_kib=${rss_vsz%% *}
    vsz_kib=${rss_vsz##* }

    # Optional metrics
    local pss_kib="" swap_kib="" phys_kib="" regions=""
    if [[ $IS_LINUX -eq 1 ]]; then
      if [[ $do_smaps -eq 1 ]]; then
        if ! read -r pss_kib swap_kib < <(linux_smaps_pss_swap "${pids[@]}"); then
          pss_kib=""; swap_kib=""
        fi
      fi
      regions=$(linux_mapped_regions "${pids[@]}") || regions=""
    elif [[ $IS_DARWIN -eq 1 ]]; then
      if ! IFS=, read -r phys_kib regions < <(macos_vmmap_footprint_regions "${pids[@]}"); then
        phys_kib=""; regions=""
      fi
    fi

    local ts_iso ts_ms
    ts_iso=$(iso8601_utc)
    ts_ms=$(now_ms)

    local row
    row=$(printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s" \
      "$ts_iso" "$ts_ms" "$root_pid" "$pid_count" \
      "${rss_kib:-}" "${vsz_kib:-}" "${swap_kib:-}" "${pss_kib:-}" "${phys_kib:-}" "${regions:-}")

    append_csv_row "$out_path" "$row"
    if [[ $graph -eq 1 ]]; then
      graph_sample "$row" "$rss_kib" "$vsz_kib"
      if [[ $GRAPH_LIVE -eq 1 ]] && ! graph_render "$start_ms" 0; then
        if [[ $STOP_REQUESTED -eq 1 ]]; then
          break
        fi
        graph_clear_live
        warn "Cannot render terminal graph"
        graph=0
      fi
    fi

    # Sleep; but if duration is near, cap sleep
    if [[ $end_ms -gt 0 ]]; then
      now=$(now_ms)
      if [[ $now -ge $end_ms ]]; then duration_expired=1; break; fi
      local remain_ms=$(( end_ms - now ))
      local remain_s sleep_s
      remain_s=$(awk -v ms="$remain_ms" 'BEGIN{printf "%.3f", (ms<0?0:ms)/1000.0}')
      sleep_s=$(awk -v a="$interval_s" -v b="$remain_s" 'BEGIN{printf "%.3f", (a+0<b+0)?a:b}')
      sleep_seconds "$sleep_s"
    else
      sleep_seconds "$interval_s"
    fi
  done

  # Stop/wait for launched command and propagate its real exit code
  if [[ $launched -eq 1 ]]; then
    if [[ $duration_expired -eq 1 && $STOP_REQUESTED -eq 0 ]]; then
      graph_clear_live
      stop_launched_on_duration "$root_pid"
    fi
    cmd_exit=0
    wait_for_root "$root_pid" || cmd_exit=$?
    ROOT_PID=""
  fi

  if [[ $graph -eq 1 ]]; then
    if [[ $GRAPH_COUNT -gt 0 ]]; then
      if ! graph_render "$start_ms" 1; then
        graph_clear_live
        warn "Cannot render terminal graph"
      fi
    else
      log "No samples to plot"
    fi
  fi

  # Generate chart if requested
  if [[ -n "$chart_path" ]]; then
    if [[ "$out_path" == "-" ]]; then
      warn "Cannot chart from stdout; use --out <file>"
    else
      generate_chart "$out_path" "$chart_path" || warn "Chart generation failed"
    fi
  fi

  if [[ $launched -eq 1 ]]; then exit "$cmd_exit"; else exit 0; fi
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
  if [[ $# -gt 0 ]]; then main "$@"; else main; fi
fi
