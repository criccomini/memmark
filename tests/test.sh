#!/usr/bin/env bash
# tests/test.sh - Smoke and regression tests for memmark.sh and install.sh
# Verifies core behaviors on macOS and Linux with graceful skips for optional features.

# Intentionally do not set -e; we want to continue after failures and report.
set -u
IFS=$' \t\n'
export LC_ALL=C

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
MEMMARK="$REPO_DIR/memmark.sh"
INSTALLER="$REPO_DIR/install.sh"
TESTDIR="$SCRIPT_DIR"
OS=$(uname -s)
IS_DARWIN=0; IS_LINUX=0
case "$OS" in
  Darwin) IS_DARWIN=1 ;;
  Linux)  IS_LINUX=1  ;;
  *) : ;;
esac

HEADER="timestamp,unix_ms,root_pid,pid_count,rss_kib,vsz_kib,swap_kib,pss_kib,phys_footprint_kib,mapped_regions"

PASS=0
FAIL=0
SKIP=0
TOT=0
SKIPPED=0

note() { printf '[test] %s\n' "$*"; }
pass() { printf '\033[32mPASS\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
fail() { printf '\033[31mFAIL\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
skip() { printf '\033[33mSKIP\033[0m %s\n' "$*"; SKIP=$((SKIP+1)); SKIPPED=1; }

cleanup_artifacts() {
  rm -rf "$TESTDIR"/tmp_*.csv "$TESTDIR"/tmp_*.png "$TESTDIR"/tmp_dir_* "$TESTDIR"/tmp_marker_* 2>/dev/null || true
}

require_file() {
  [[ -f "$1" ]] || { fail "File not found: $1"; return 1; }
}

check_header() {
  local f="$1"
  local head
  head=$(head -n1 "$f" 2>/dev/null || echo '')
  [[ "$head" == "$HEADER" ]]
}

check_columns_count() {
  local f="$1"
  awk -F, 'NR>1 && NF!=10 {bad++} END{exit bad>0?1:0}' "$f"
}

check_unix_ms_monotonic() {
  local f="$1"
  awk -F, 'NR==2{prev=$2;next} NR>2{if($2<prev){exit 1} prev=$2} END{exit 0}' "$f"
}

csv_row_count() { wc -l < "$1" | awk '{print $1+0}'; }

cleanup_pid() {
  local p="${1:-}"
  [[ -z "$p" ]] && return 0
  kill -TERM "$p" 2>/dev/null || true
  wait "$p" 2>/dev/null || true
}

run_test() {
  local name="$1"; shift
  TOT=$((TOT+1))
  SKIPPED=0
  local fail_before=$FAIL
  if "$@"; then
    if [[ $SKIPPED -eq 0 ]]; then pass "$name"; fi
  else
    # Ensure FAIL is always incremented even if a test returned non-zero without calling fail()
    if [[ $FAIL -eq $fail_before ]]; then
      fail "$name (returned non-zero without calling fail)"
    fi
  fi
}

# Tests

test_help() {
  local out ec
  out=$("$MEMMARK" --help 2>&1); ec=$?
  [[ $ec -eq 0 ]] || { fail "--help exit code=$ec"; return 1; }
  echo "$out" | grep -q "Usage:" || { fail "--help missing Usage"; return 1; }
  return 0
}

test_no_args_error() {
  local out ec
  out=$("$MEMMARK" 2>&1); ec=$?
  [[ $ec -eq 2 ]] || { fail "no-args expected exit 2, got $ec"; return 1; }
  echo "$out" | grep -qi "Provide --pid or a command" || { fail "no-args error message mismatch"; return 1; }
  return 0
}

test_invalid_args() {
  local ec out
  # Missing value for value-taking options should exit 2 with error message
  local opt
  for opt in --pid --interval --duration --out --chart; do
    out=$("$MEMMARK" "$opt" 2>&1); ec=$?
    [[ $ec -eq 2 ]] || { fail "$opt without value expected exit 2, got $ec"; return 1; }
    [[ -n "$out" ]] || { fail "$opt without value produced no error output"; return 1; }
  done

  # Invalid PIDs (0, negative, non-numeric, empty) must exit 2
  local bad_pid
  for bad_pid in 0 -1 abc ""; do
    out=$("$MEMMARK" --pid "$bad_pid" --out - 2>&1); ec=$?
    [[ $ec -eq 2 ]] || { fail "--pid '$bad_pid' expected exit 2, got $ec"; return 1; }
  done

  # Non-positive interval/duration and empty paths must exit 2
  out=$("$MEMMARK" --interval 0 -- true 2>&1); ec=$?
  [[ $ec -eq 2 ]] || { fail "--interval 0 expected exit 2, got $ec"; return 1; }
  out=$("$MEMMARK" --duration 0 -- true 2>&1); ec=$?
  [[ $ec -eq 2 ]] || { fail "--duration 0 expected exit 2, got $ec"; return 1; }
  out=$("$MEMMARK" --out "" -- true 2>&1); ec=$?
  [[ $ec -eq 2 ]] || { fail "--out '' expected exit 2, got $ec"; return 1; }
  out=$("$MEMMARK" --chart "" -- true 2>&1); ec=$?
  [[ $ec -eq 2 ]] || { fail "--chart '' expected exit 2, got $ec"; return 1; }
  return 0
}

test_launch_mode_basic() {
  local f="$TESTDIR/tmp_launch.csv" ec=0
  "$MEMMARK" --interval 200ms --duration 1000ms --out "$f" -- sleep 0.5 >/dev/null 2>&1 || ec=$?
  [[ $ec -eq 0 ]] || { fail "launch-mode exit code=$ec"; return 1; }
  require_file "$f" || return 1
  check_header "$f" || { fail "header mismatch"; return 1; }
  [[ $(csv_row_count "$f") -ge 2 ]] || { fail "expected at least 2 rows"; return 1; }
  check_columns_count "$f" || { fail "column count != 10"; return 1; }
  check_unix_ms_monotonic "$f" || { fail "unix_ms not monotonic"; return 1; }
  return 0
}

test_exit_code_propagation() {
  local f="$TESTDIR/tmp_exit.csv" ec=0
  "$MEMMARK" --interval 100ms --out "$f" -- sh -c 'sleep 0.15; exit 42' >/dev/null 2>&1 || ec=$?
  [[ $ec -eq 42 ]] || { fail "expected propagated exit code 42, got $ec"; return 1; }

  ec=0
  "$MEMMARK" --interval 100ms --out "$f" -- /nonexistent_memmark_cmd_xyz >/dev/null 2>&1 || ec=$?
  [[ $ec -eq 127 ]] || { fail "expected exit code 127 for missing command, got $ec"; return 1; }
  return 0
}

test_duration_stops_launched_command() {
  local f="$TESTDIR/tmp_dur_stop.csv" t0 t1 elapsed ec=0
  t0=$(date +%s)
  "$MEMMARK" --interval 100ms --duration 400ms --out "$f" -- sleep 10 >/dev/null 2>&1 || ec=$?
  t1=$(date +%s)
  elapsed=$((t1 - t0))
  [[ $elapsed -lt 4 ]] || { fail "--duration hung for ${elapsed}s instead of stopping sleep 10"; return 1; }
  require_file "$f" || return 1
  [[ $(csv_row_count "$f") -ge 2 ]] || { fail "expected samples before duration stop"; return 1; }
  local rp
  rp=$(awk -F, 'NR==2{print $3}' "$f")
  if [[ -n "$rp" ]] && kill -0 "$rp" 2>/dev/null; then
    kill -9 "$rp" 2>/dev/null || true
    fail "launched child PID $rp still alive after --duration expired"
    return 1
  fi
  return 0
}

test_sigterm_responsive() {
  local f="$TESTDIR/tmp_sigterm.csv" mpid t0 t1 elapsed
  "$MEMMARK" --interval 10s --out "$f" -- sleep 30 >/dev/null 2>&1 &
  mpid=$!
  sleep 0.5
  t0=$(date +%s)
  kill -TERM "$mpid" 2>/dev/null || true
  wait "$mpid" 2>/dev/null || true
  t1=$(date +%s)
  elapsed=$((t1 - t0))
  [[ $elapsed -lt 3 ]] || { fail "SIGTERM took ${elapsed}s (stalled on sleep)"; return 1; }
  require_file "$f" || return 1
  local rp
  rp=$(awk -F, 'NR==2{print $3}' "$f")
  if [[ -n "$rp" ]] && kill -0 "$rp" 2>/dev/null; then
    kill -9 "$rp" 2>/dev/null || true
    fail "launched child PID $rp survived SIGTERM"
    return 1
  fi
  return 0
}

test_sigint_chart_and_escalation() {
  if ! command -v python3 >/dev/null 2>&1; then
    skip "python3 not found"; return 0
  fi
  local d="$TESTDIR/tmp_dir_sigint"
  mkdir -p "$d"
  # Fake gnuplot that writes its stdin script to a file and creates the PNG
  cat > "$d/gnuplot" <<'STUB'
#!/usr/bin/env bash
script=$(cat)
printf '%s\n' "$script" > "${GNUPLOT_CAPTURE:?}"
out=$(printf '%s\n' "$script" | sed -n "s/^set output '\(.*\)'$/\1/p" | sed "s/''/'/g")
[[ -n "$out" ]] && printf 'FAKEPNG\n' > "$out"
STUB
  chmod +x "$d/gnuplot"

  local out ec=0
  out=$(PATH="$d:$PATH" GNUPLOT_CAPTURE="$d/captured.gp" MEMMARK_BIN="$MEMMARK" TEST_TMP="$d" python3 - <<'PY' 2>&1
import os, signal, subprocess, time

memmark = os.environ["MEMMARK_BIN"]
tmp = os.environ["TEST_TMP"]

# Part 1: Ctrl-C (process-group SIGINT) during long sleep must NOT abort before chart generation
csv1 = os.path.join(tmp, "sig1.csv")
png1 = os.path.join(tmp, "sig1.png")
p = subprocess.Popen(
    [memmark, "--interval", "5s", "--out", csv1, "--chart", png1, "--", "sleep", "30"],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True,
)
time.sleep(0.5)
os.killpg(p.pid, signal.SIGINT)
p.wait(timeout=5)
if not os.path.isfile(png1) or os.path.getsize(png1) == 0:
    raise SystemExit(f"chart not generated after Ctrl-C (rc={p.returncode}, stderr={p.stderr.read()!r})")

# Part 2: 3-stage SIGINT escalation (INT -> TERM -> KILL) when child ignores INT and TERM
csv2 = os.path.join(tmp, "sig2.csv")
p2 = subprocess.Popen(
    [memmark, "--interval", "200ms", "--out", csv2, "--", "bash", "-c", 'trap "" INT TERM; sleep 30'],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True,
)
time.sleep(0.5)
with open(csv2) as fh:
    lines = fh.read().strip().splitlines()
if len(lines) < 2:
    p2.kill(); p2.wait()
    raise SystemExit("no sample row recorded before SIGINT escalation")
child_pid = int(lines[1].split(",")[2])

# 1st SIGINT -> INT (ignored by child; memmark stays in wait_for_root)
p2.send_signal(signal.SIGINT)
time.sleep(0.35)
if p2.poll() is not None:
    raise SystemExit(f"memmark exited early on 1st SIGINT (rc={p2.returncode})")

# 2nd SIGINT -> TERM (ignored by child; memmark MUST stay in wait_for_root!)
p2.send_signal(signal.SIGINT)
time.sleep(0.35)
if p2.poll() is not None:
    try:
        os.kill(child_pid, signal.SIGKILL)
    except OSError:
        pass
    raise SystemExit(f"memmark exited early on 2nd SIGINT while child still alive (rc={p2.returncode})")

# 3rd SIGINT -> KILL (kills child; memmark exits with 137)
p2.send_signal(signal.SIGINT)
rc2 = p2.wait(timeout=5)
if rc2 == 0:
    raise SystemExit(f"expected non-zero exit after SIGKILL escalation, got {rc2}")
try:
    os.kill(child_pid, 0)
    os.kill(child_pid, signal.SIGKILL)
    raise SystemExit(f"child PID {child_pid} still alive after 3rd SIGINT (KILL)")
except ProcessLookupError:
    pass
PY
  ) || ec=$?
  [[ $ec -eq 0 ]] || { fail "sigint test failed: $out"; return 1; }
  return 0
}

test_out_failure_no_orphan() {
  local marker="$TESTDIR/tmp_marker_orphan"
  rm -f "$marker"
  local ec=0
  "$MEMMARK" --out "$TESTDIR/nonexistent_dir_xyz/out.csv" -- sh -c 'touch "$1"' _ "$marker" >/dev/null 2>&1 || ec=$?
  [[ $ec -ne 0 ]] || { fail "expected non-zero exit when --out directory missing"; return 1; }
  sleep 0.15
  [[ ! -e "$marker" ]] || { fail "command was launched despite --out failure"; return 1; }
  return 0
}

test_attach_mode_basic() {
  local f="$TESTDIR/tmp_attach.csv" ec=0
  (sleep 2.0) & local spid=$!
  "$MEMMARK" --pid "$spid" --interval 200ms --duration 600ms --out "$f" >/dev/null 2>&1 || ec=$?
  cleanup_pid "$spid"
  [[ $ec -eq 0 ]] || { fail "attach-mode exit code=$ec"; return 1; }
  require_file "$f" || return 1
  check_header "$f" || { fail "attach header mismatch"; return 1; }
  check_columns_count "$f" || { fail "attach column count != 10"; return 1; }
  local rp
  rp=$(awk -F, 'NR==2{print $3}' "$f")
  [[ "$rp" == "$spid" ]] || { fail "root_pid $rp != $spid"; return 1; }
  return 0
}

test_attach_zombie_rejected() {
  if ! command -v python3 >/dev/null 2>&1; then
    skip "python3 not found"; return 0
  fi
  local out ec=0
  out=$(MEMMARK_BIN="$MEMMARK" python3 - <<'PY' 2>&1
import os, subprocess, time
child = subprocess.Popen(["true"])
time.sleep(0.2)
try:
    r = subprocess.run(
        [os.environ["MEMMARK_BIN"], "--pid", str(child.pid), "--interval", "100ms", "--duration", "300ms", "--out", "-"],
        capture_output=True, text=True,
    )
    if r.returncode != 1:
        raise SystemExit(f"expected exit 1 for zombie PID, got {r.returncode}; stdout={r.stdout!r} stderr={r.stderr!r}")
finally:
    child.wait()
PY
  ) || ec=$?
  [[ $ec -eq 0 ]] || { fail "zombie attach test failed: $out"; return 1; }
  return 0
}

test_stdout_out() {
  local f="$TESTDIR/tmp_stdout.csv" ec=0
  "$MEMMARK" --interval 200ms --duration 600ms --out - -- sleep 0.2 > "$f" 2>/dev/null || ec=$?
  [[ $ec -eq 0 ]] || { fail "stdout-out exit code=$ec"; return 1; }
  require_file "$f" || return 1
  check_header "$f" || { fail "stdout header mismatch"; return 1; }
  check_columns_count "$f" || { fail "stdout column count != 10"; return 1; }
  return 0
}

test_chart_optional() {
  if ! command -v gnuplot >/dev/null 2>&1; then
    skip "gnuplot not found"; return 0
  fi
  local csv="$TESTDIR/tmp_chart.csv" png="$TESTDIR/tmp_chart.png" ec=0
  "$MEMMARK" --interval 200ms --duration 800ms --out "$csv" --chart "$png" -- sleep 0.5 >/dev/null 2>&1 || ec=$?
  [[ $ec -eq 0 ]] || { fail "chart-optional exit code=$ec"; return 1; }
  require_file "$csv" || return 1
  require_file "$png" || { fail "chart png missing"; return 1; }
  [[ -s "$png" ]] || { fail "chart png is empty"; return 1; }
  return 0
}

test_chart_gnuplot_escaping_and_guards() {
  local d="$TESTDIR/tmp_dir_chart"
  mkdir -p "$d"
  cat > "$d/gnuplot" <<'STUB'
#!/usr/bin/env bash
script=$(cat)
printf '%s\n' "$script" > "${GNUPLOT_CAPTURE:?}"
out=$(printf '%s\n' "$script" | sed -n "s/^set output '\(.*\)'$/\1/p" | sed "s/''/'/g")
[[ -n "$out" ]] && printf 'FAKEPNG\n' > "$out"
STUB
  chmod +x "$d/gnuplot"

  # 1. Single quotes in CSV & PNG paths are properly escaped, and empty SWAP is omitted
  local csv="$d/bob's run.csv" png="$d/bob's chart.png" cap="$d/cap1.gp"
  local ec=0
  PATH="$d:$PATH" GNUPLOT_CAPTURE="$cap" "$MEMMARK" --interval 150ms --duration 600ms --out "$csv" --chart "$png" -- sleep 0.35 >/dev/null 2>&1 || ec=$?
  [[ $ec -eq 0 ]] || { fail "chart stub run exit code=$ec"; return 1; }
  require_file "$png" || { fail "escaped chart png missing"; return 1; }
  grep -Fq "bob''s chart.png" "$cap" || { fail "single quote in png path not escaped"; return 1; }
  grep -Fq "bob''s run.csv" "$cap" || { fail "single quote in csv path not escaped"; return 1; }
  if grep -Fq "SWAP KiB" "$cap"; then
    fail "empty SWAP KiB column should not be plotted"
    return 1
  fi

  # 2. Header-only CSV skips gnuplot cleanly
  local hdr_only="$d/header_only.csv" png2="$d/hdr.png" cap2="$d/cap2.gp"
  printf '%s\n' "$HEADER" > "$hdr_only"
  rm -f "$cap2" "$png2"
  PATH="$d:$PATH" GNUPLOT_CAPTURE="$cap2" bash -c '
    # shellcheck disable=SC1090
    source "$1"
    generate_chart "$2" "$3"
  ' _ "$MEMMARK" "$hdr_only" "$png2" 2>/dev/null
  [[ ! -e "$cap2" ]] || { fail "gnuplot should not be called on header-only CSV"; return 1; }

  # 3. Positive SWAP KiB column IS plotted
  local swap_csv="$d/with_swap.csv" png3="$d/swap.png" cap3="$d/cap3.gp"
  cat > "$swap_csv" <<CSV
$HEADER
2025-08-26T18:10:00Z,1756231800000,123,1,1000,5000,256,900,,10
2025-08-26T18:10:01Z,1756231801000,123,1,1100,5100,300,950,,10
CSV
  PATH="$d:$PATH" GNUPLOT_CAPTURE="$cap3" bash -c '
    # shellcheck disable=SC1090
    source "$1"
    generate_chart "$2" "$3"
  ' _ "$MEMMARK" "$swap_csv" "$png3" 2>/dev/null
  grep -Fq "SWAP KiB" "$cap3" || { fail "positive SWAP KiB column was not plotted"; return 1; }
  return 0
}

test_now_ms_bsd_date_fallback() {
  local d="$TESTDIR/tmp_dir_date"
  mkdir -p "$d"
  # Simulate BSD/macOS/BusyBox date that prints "17562318003N" with exit 0 for +%s%3N
  cat > "$d/date" <<'STUB'
#!/bin/sh
if [ "${1:-}" = "+%s%3N" ]; then
  echo "17562318003N"
  exit 0
fi
echo "1756231800"
STUB
  chmod +x "$d/date"

  local out
  # Source memmark.sh first with full PATH, then restrict PATH to stub dir before calling now_ms
  out=$(bash -c '
    # shellcheck disable=SC1090
    source "$1"
    PATH="$2"
    NOW_MS_METHOD=""
    now_ms
  ' _ "$MEMMARK" "$d" 2>/dev/null)
  [[ "$out" == "1756231800000" ]] || { fail "expected numeric fallback 1756231800000, got '$out'"; return 1; }
  return 0
}

test_collect_descendants_dead_pid() {
  local out
  out=$(bash -c '
    # shellcheck disable=SC1090
    source "$1"
    collect_descendants 99999999
  ' _ "$MEMMARK" 2>/dev/null)
  [[ -z "$out" ]] || { fail "collect_descendants on dead PID should be empty, got '$out'"; return 1; }
  return 0
}

test_macos_vmmap_parser_unit() {
  local d="$TESTDIR/tmp_dir_vmmap"
  mkdir -p "$d"

  # 1. Normal vmmap -summary: Writable regions size (98.3M) must NOT be misparsed as region count (42)
  cat > "$d/vmmap" <<'STUB'
#!/usr/bin/env bash
cat <<'OUT'
Process:         sleep [59860]
Physical footprint:         768K
Physical footprint (peak):  1.2M
----
ReadOnly portion of Libraries: Total=528.0M resident=123.4M(23%) swapped_out_or_unallocated=404.6M(77%)
Writable regions: Total=98.3M written=128K(0%) resident=256K(0%) swapped_out=0K(0%) unallocated=98.0M(100%)

                                 VIRTUAL RESIDENT    DIRTY  SWAPPED VOLATILE   NONVOL    EMPTY   REGION
REGION TYPE                         SIZE     SIZE     SIZE     SIZE     SIZE     SIZE     SIZE    COUNT (non-coalesced)
===========                      ======= ========    =====  ======= ========   ======    =====   ======
Stack                               8.0M      16K      16K       0K       0K       0K       0K        1
__TEXT                            528.0M   123.4M       0K       0K       0K       0K       0K       41
===========                      ======= ========    =====  ======= ========   ======    =====   ======
TOTAL                             391.1G    1024K     256K       0K       0K       0K       0K       42
TOTAL, minus reserved VM space    391.1G    1024K     256K       0K       0K       0K       0K       42
OUT
STUB
  chmod +x "$d/vmmap"

  local res
  res=$(PATH="$d:$PATH" bash -c '
    # shellcheck disable=SC1090
    source "$1"
    macos_vmmap_footprint_regions 59860
  ' _ "$MEMMARK")
  [[ "$res" == "768,42" ]] || { fail "vmmap parser expected '768,42', got '$res'"; return 1; }

  # 2. Byte-sized Physical footprint (0B and 4096B) must NOT abort under pipefail
  cat > "$d/vmmap" <<'STUB'
#!/usr/bin/env bash
if [[ "$2" == "101" ]]; then
  printf 'Physical footprint: 0B\nREGION TYPE SIZE COUNT\nTOTAL 10M 5\n'
else
  printf 'Physical footprint: 4096B\nREGION TYPE SIZE COUNT\nTOTAL 10M 7\n'
fi
STUB
  chmod +x "$d/vmmap"

  res=$(PATH="$d:$PATH" bash -c '
    # shellcheck disable=SC1090
    source "$1"
    macos_vmmap_footprint_regions 101 102
  ' _ "$MEMMARK")
  [[ "$res" == "4,12" ]] || { fail "vmmap byte-unit parser expected '4,12', got '$res'"; return 1; }

  # 3. Failing vmmap returns empty columns "," rather than "0,0"
  cat > "$d/vmmap" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
  chmod +x "$d/vmmap"

  res=$(PATH="$d:$PATH" bash -c '
    # shellcheck disable=SC1090
    source "$1"
    macos_vmmap_footprint_regions 101
  ' _ "$MEMMARK")
  [[ "$res" == "," ]] || { fail "failing vmmap expected ',', got '$res'"; return 1; }
  return 0
}

# Linux-only optional smaps and /proc maps error handling
test_linux_smaps_optional() {
  if [[ $IS_LINUX -ne 1 ]]; then skip "not Linux"; return 0; fi
  local f="$TESTDIR/tmp_smaps.csv" ec=0
  (sleep 2.0) & local spid=$!
  if [[ ! -r "/proc/$spid/smaps" ]]; then
    cleanup_pid "$spid"
    skip "/proc/$spid/smaps not readable"; return 0
  fi
  "$MEMMARK" --pid "$spid" --interval 200ms --duration 600ms --smaps --out "$f" >/dev/null 2>&1 || ec=$?
  cleanup_pid "$spid"
  [[ $ec -eq 0 ]] || { fail "linux-smaps exit code=$ec"; return 1; }
  require_file "$f" || return 1
  # Expect at least one row with digits in swap_kib (col7) or pss_kib (col8)
  awk -F, 'NR>1 && ($7 ~ /^[0-9]+$/ || $8 ~ /^[0-9]+$/){ok=1} END{exit ok?0:1}' "$f" || { fail "smaps columns empty"; return 1; }

  # Verify linux_mapped_regions never leaks Permission denied to stderr and returns empty on unreadable PID
  if [[ -e /proc/1/maps && $(id -u) -ne 0 ]]; then
    local err_out reg_out reg_ec=0
    err_out=$(bash -c '
      # shellcheck disable=SC1090
      source "$1"
      linux_mapped_regions 1 >/dev/null
    ' _ "$MEMMARK" 2>&1) || reg_ec=$?
    [[ -z "$err_out" ]] || { fail "linux_mapped_regions leaked stderr: $err_out"; return 1; }
    [[ $reg_ec -ne 0 ]] || { fail "linux_mapped_regions should return non-zero when unreadable"; return 1; }
    reg_out=$(bash -c '
      # shellcheck disable=SC1090
      source "$1"
      linux_mapped_regions 99999999 || true
    ' _ "$MEMMARK" 2>&1)
    [[ -z "$reg_out" ]] || { fail "linux_mapped_regions on dead PID output '$reg_out'"; return 1; }
  fi
  return 0
}

# macOS-only optional vmmap presence
test_macos_vmmap_columns() {
  if [[ $IS_DARWIN -ne 1 ]]; then skip "not macOS"; return 0; fi
  local f="$TESTDIR/tmp_vmmap.csv" ec=0
  if ! command -v vmmap >/dev/null 2>&1; then
    # On macOS without vmmap, columns should still be present as blank; verify CSV shape
    "$MEMMARK" --interval 200ms --duration 600ms --out "$f" -- sleep 0.3 >/dev/null 2>&1 || ec=$?
    [[ $ec -eq 0 ]] || { fail "macos no-vmmap exit code=$ec"; return 1; }
    require_file "$f" || return 1
    check_columns_count "$f" || { fail "csv columns count != 10"; return 1; }
    return 0
  fi
  (sleep 2.0) & local spid=$!
  "$MEMMARK" --pid "$spid" --interval 200ms --duration 600ms --out "$f" >/dev/null 2>&1 || ec=$?
  cleanup_pid "$spid"
  [[ $ec -eq 0 ]] || { fail "macos vmmap exit code=$ec"; return 1; }
  require_file "$f" || return 1
  # Columns 9 and 10 should be digits (could be 0)
  awk -F, 'NR>1 && $9 ~ /^[0-9]+$/ && $10 ~ /^[0-9]+$/ {ok=1} END{exit ok?0:1}' "$f" || { fail "vmmap columns not numeric"; return 1; }
  return 0
}

test_install_sh() {
  local d="$TESTDIR/tmp_dir_install"
  mkdir -p "$d"
  local ec=0 out

  # Missing option values exit 2
  local opt
  for opt in --bin-dir --name --url; do
    out=$("$INSTALLER" "$opt" 2>&1); ec=$?
    [[ $ec -eq 2 ]] || { fail "install.sh $opt without value expected exit 2, got $ec"; return 1; }
  done

  # Empty / invalid --name exits 2
  out=$("$INSTALLER" --bin-dir "$d/bin" --name "" 2>&1); ec=$?
  [[ $ec -eq 2 ]] || { fail "install.sh --name '' expected exit 2, got $ec"; return 1; }
  out=$("$INSTALLER" --bin-dir "$d/bin" --name "bad/name" 2>&1); ec=$?
  [[ $ec -eq 2 ]] || { fail "install.sh --name 'bad/name' expected exit 2, got $ec"; return 1; }

  # Creates nonexistent --bin-dir and finds script-adjacent memmark.sh even from /tmp
  local target_dir="$d/new/nested/bin"
  ec=0
  (cd /tmp && "$INSTALLER" --bin-dir "$target_dir" --name mmtest >/dev/null 2>&1) || ec=$?
  [[ $ec -eq 0 ]] || { fail "install.sh from /tmp into new --bin-dir failed (ec=$ec)"; return 1; }
  [[ -x "$target_dir/mmtest" ]] || { fail "installed binary $target_dir/mmtest missing or not executable"; return 1; }

  # Fails without --force when target exists, without leaking temp files
  local tmp_sub="$d/tmpdir"
  mkdir -p "$tmp_sub"
  ec=0
  TMPDIR="$tmp_sub" "$INSTALLER" --bin-dir "$target_dir" --name mmtest --url "file://$MEMMARK" >/dev/null 2>&1 || ec=$?
  [[ $ec -ne 0 ]] || { fail "install.sh should fail when target exists without --force"; return 1; }
  local leaked
  leaked=$(find "$tmp_sub" -maxdepth 1 -name 'memmark.*' | wc -l | awk '{print $1+0}')
  [[ $leaked -eq 0 ]] || { fail "install.sh leaked $leaked temp file(s)"; return 1; }

  # Overwrites with --force
  ec=0
  "$INSTALLER" --bin-dir "$target_dir" --name mmtest --force >/dev/null 2>&1 || ec=$?
  [[ $ec -eq 0 ]] || { fail "install.sh --force failed (ec=$ec)"; return 1; }

  # in_path_dir handles trailing slashes and wildcard segments without globbing
  ec=0
  PATH="$d/*:$target_dir/:/usr/bin" bash -c '
    # shellcheck disable=SC1090
    source "$1"
    in_path_dir "$2"
  ' _ "$INSTALLER" "$target_dir" || ec=$?
  [[ $ec -eq 0 ]] || { fail "in_path_dir failed to match trailing-slash PATH entry"; return 1; }

  # Works when piped to bash via stdin (e.g., curl ... | bash -s -- --help)
  ec=0
  out=$(bash -s -- --help < "$INSTALLER" 2>&1) || ec=$?
  [[ $ec -eq 0 ]] || { fail "install.sh via stdin pipe failed (ec=$ec)"; return 1; }
  echo "$out" | grep -q "Usage:" || { fail "install.sh via stdin pipe missing Usage"; return 1; }
  return 0
}

main() {
  note "Running memmark tests from $SCRIPT_DIR"
  cleanup_artifacts

  run_test "help" test_help
  run_test "no-args-error" test_no_args_error
  run_test "invalid-args" test_invalid_args
  run_test "launch-mode" test_launch_mode_basic
  run_test "exit-code-propagation" test_exit_code_propagation
  run_test "duration-stops-launched-command" test_duration_stops_launched_command
  run_test "sigterm-responsive" test_sigterm_responsive
  run_test "sigint-chart-and-escalation" test_sigint_chart_and_escalation
  run_test "out-failure-no-orphan" test_out_failure_no_orphan
  run_test "attach-mode" test_attach_mode_basic
  run_test "attach-zombie-rejected" test_attach_zombie_rejected
  run_test "stdout-out" test_stdout_out
  run_test "chart-optional" test_chart_optional
  run_test "chart-gnuplot-escaping-and-guards" test_chart_gnuplot_escaping_and_guards
  run_test "now-ms-bsd-date-fallback" test_now_ms_bsd_date_fallback
  run_test "collect-descendants-dead-pid" test_collect_descendants_dead_pid
  run_test "macos-vmmap-parser-unit" test_macos_vmmap_parser_unit
  run_test "linux-smaps-optional" test_linux_smaps_optional
  run_test "macos-vmmap-columns" test_macos_vmmap_columns
  run_test "install-sh" test_install_sh

  note "Summary: PASS=$PASS FAIL=$FAIL SKIP=$SKIP TOTAL=$TOT"
  cleanup_artifacts
  [[ $FAIL -eq 0 ]]
}

if [[ $# -gt 0 ]]; then
  main "$@"
else
  main
fi
