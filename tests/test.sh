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
  awk -F, 'NR>2 && $2<prev {exit 1} {prev=$2}' "$f"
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
  [[ "$out" == *"--graph"* ]] || { fail "--help missing --graph"; return 1; }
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
  [[ $elapsed -lt 6 ]] || { fail "--duration hung for ${elapsed}s instead of stopping sleep 10"; return 1; }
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
for _ in range(120):
    if os.path.exists(csv1) and len(open(csv1).read().strip().splitlines()) >= 2:
        break
    time.sleep(0.05)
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
lines = []
for _ in range(120):
    if os.path.exists(csv2):
        lines = open(csv2).read().strip().splitlines()
        if len(lines) >= 2:
            break
    time.sleep(0.05)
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

test_graph_snapshot() {
  local d="$TESTDIR/tmp_dir_graph" ec=0
  mkdir -p "$d"
  COLUMNS=64 LINES=24 "$MEMMARK" --graph --interval 100ms --out - -- \
    sh -c 'sleep 0.5; exit 42' >"$d/data.csv" 2>"$d/graph" || ec=$?
  [[ $ec -eq 42 ]] || { fail "--graph changed command exit status to $ec"; return 1; }
  check_header "$d/data.csv" && check_columns_count "$d/data.csv" && [[ $(csv_row_count "$d/data.csv") -gt 1 ]] ||
    { fail "--graph disrupted CSV on stdout"; return 1; }
  [[ $(grep -c '^RSS .*peak ' "$d/graph") -eq 1 && $(grep -c '^VSZ .*peak ' "$d/graph") -eq 1 ]] ||
    { fail "expected a single graph snapshot on stderr"; return 1; }
  if grep -q $'\033' "$d/graph"; then fail "terminal escapes in redirected graph"; return 1; fi
  return 0
}

test_graph_history() {
  local out
  # Inject a one-sample spike followed by a flat series, then scroll it out of view.
  out=$(COLUMNS=48 LINES=24 bash -c '
    # shellcheck disable=SC1090
    source "$1"
    graph_init -
    for i in 1 2 3; do
      rss=1024
      if [[ $i == 2 ]]; then rss=4096; fi
      graph_sample ",$((i*1000)),123,2,$rss,8192" "$rss" 8192
    done
    graph_render 1000 1
    # The spike should have a solid interior and a fractional top edge.
    unicode=$(GRAPH_UTF8=1 graph_render 1000 1 2>&1)
    [[ "$unicode" == *"██"* && "$unicode" == *"▁"* && "$unicode" != *"░"* ]] ||
      { echo "unexpected UTF-8 graph fill: $unicode"; exit 1; }
    for ((i=4; i<=160; i++)); do
      graph_sample ",$((i*1000)),123,2,1024,8192" 1024 8192
    done
    [[ ${#GRAPH_ROWS[@]} -le 120 ]]
    graph_render 1000 1
  ' _ "$MEMMARK" 2>&1) || { fail "graph renderer failed: $out"; return 1; }
  [[ "$out" == *"@"* && "$out" == *"160 samples"* && "$out" == *"159.00s"* ]] ||
    { fail "missing spike, sample count or elapsed time"; return 1; }
  [[ $(grep -c '^RSS  1\.0 MiB .*peak 4\.0 MiB' <<<"$out") -eq 2 ]] ||
    { fail "lost the run peak as the graph scrolled"; return 1; }
  [[ "$out" == *"8.0 MiB +-----"* ]] || { fail "constant series should render a flat line"; return 1; }
  return 0
}

test_graph_terminal() {
  if ! command -v python3 >/dev/null 2>&1; then
    skip "python3 not found"; return 0
  fi
  local out
  out=$(python3 - "$MEMMARK" <<'PY' 2>&1
import errno, fcntl, os, pty, re, struct, subprocess, sys, termios

for shared in (False, True):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 10, 32, 0, 0))
    env = dict(os.environ, TERM="xterm-256color", LANG="en_US.UTF-8", NO_COLOR="1" if shared else "")
    env.pop("LC_ALL", None)
    env.pop("LC_CTYPE", None)
    cmd = [sys.argv[1], "--graph", "--out", "-", "--interval", "100ms", "--", "sleep", "0.6"]
    with subprocess.Popen(cmd, stdout=slave if shared else subprocess.PIPE, stderr=slave, env=env) as p:
        os.close(slave)
        screen = b""
        while True:
            try:
                chunk = os.read(master, 4096)
            except OSError as exc:
                if exc.errno == errno.EIO:
                    break
                raise
            if not chunk:
                break
            screen += chunk
        os.close(master)
        data, _ = p.communicate(timeout=5)
        assert p.returncode == 0, screen
    if shared:
        assert b"timestamp," in screen and screen.count(b"RSS") == 1, screen
        assert b"\033" not in screen, screen
    else:
        assert b"timestamp," in data and b"RSS" not in data, data
        assert b"\033[36m" in screen and b"\033[35m" in screen, screen
        assert b"\033[5A" in screen and screen.count(b"RSS") >= 2, screen
        plain = re.sub(rb"\033\[[0-9;]*[A-Za-z]", b"", screen).decode()
        assert "●" in plain and max(map(len, plain.splitlines()[1:])) < 32, plain
PY
  ) || { fail "terminal graph test failed: $out"; return 1; }
  return 0
}

test_graph_edge_cases() {
  local out
  # 1. Empty GRAPH_ROWS produces no output; size() rounds cleanly & stays <= 10 chars;
  #    narrow final=1 truncates within width; backward clock steps clamp to 0.00s.
  out=$(bash -c '
    # shellcheck disable=SC1090
    source "$1"
    graph_init -
    empty=$(graph_render 1000 1 2>&1)
    [[ -z "$empty" ]] || { echo "non-empty render on empty GRAPH_ROWS: $empty"; exit 1; }

    # Boundary rounding and huge TiB/PiB labels must never exceed width (39)
    COLUMNS=40 LINES=24
    graph_sample ",900,1234567,10,1048575,1200000000000" 1048575 1200000000000
    graph_sample ",950,1234567,10,1073741823,1300000000000" 1073741823 1300000000000
    render=$(graph_render 1000 1 2>&1)
    if [[ "$render" == *"1024.0 MiB"* || "$render" == *"1024.0 GiB"* ]]; then
      echo "unexpected 1024.0 boundary rounding: $render"; exit 1
    fi
    if [[ "$render" == *"-0."* ]]; then
      echo "negative elapsed time rendered: $render"; exit 1
    fi
    max_len=$(printf "%s\n" "$render" | awk "{ if (length > m) m = length } END { print m+0 }")
    if (( max_len > 39 )); then
      echo "line exceeded width 39 (got $max_len): $render"; exit 1
    fi

    # Narrow final=1 must never exceed width (9)
    COLUMNS=10 LINES=10
    narrow=$(graph_render 1000 1 2>&1)
    max_narrow=$(printf "%s\n" "$narrow" | awk "{ if (length > m) m = length } END { print m+0 }")
    if (( max_narrow > 9 )); then
      echo "narrow final exceeded width 9 (got $max_narrow): $narrow"; exit 1
    fi
  ' _ "$MEMMARK" 2>&1) || { fail "graph unit edge cases failed: $out"; return 1; }

  # 2. PTY checks: empty TERM="" disables escapes; SIGINT during graph_render does not warn or strand cursor;
  #    SIGTERM clears stale live graph before child shutdown output.
  if command -v python3 >/dev/null 2>&1; then
    out=$(python3 - "$MEMMARK" <<'PY' 2>&1
import errno, fcntl, os, pty, re, select, signal, struct, subprocess, sys, tempfile, termios, time

mm = sys.argv[1]

def read_pty_all(master):
    buf = b""
    while True:
        try:
            chunk = os.read(master, 4096)
        except OSError as exc:
            if exc.errno == errno.EIO:
                break
            raise
        if not chunk:
            break
        buf += chunk
    return buf

def drain_pty_until(master, cond, timeout):
    buf = bytearray()
    deadline = time.monotonic() + timeout
    while True:
        wait = min(0.05, max(0.0, deadline - time.monotonic()))
        ready, _, _ = select.select([master], [], [], wait)
        if ready:
            try:
                chunk = os.read(master, 4096)
            except OSError as exc:
                if exc.errno == errno.EIO:
                    return bytes(buf), False
                raise
            if not chunk:
                return bytes(buf), False
            buf.extend(chunk)
        if cond(buf):
            return bytes(buf), True
        if time.monotonic() >= deadline:
            return bytes(buf), False

# A) Explicit empty TERM="" disables live redraws and ANSI escapes
with tempfile.TemporaryDirectory() as tmp:
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 78, 0, 0))
    env = dict(os.environ, TERM="", LANG="en_US.UTF-8")
    env.pop("NO_COLOR", None)
    p = subprocess.Popen(
        [mm, "--graph", "--interval", "100ms", "--duration", "250ms", "--out", os.path.join(tmp, "e.csv"), "--", "sleep", "2"],
        stdout=slave, stderr=slave, env=env,
    )
    os.close(slave)
    buf = read_pty_all(master)
    os.close(master)
    p.wait(timeout=10)
    assert b"\x1b" not in buf, f"ANSI escapes emitted with empty TERM: {buf!r}"

# B) SIGINT hitting awk during live graph_render must not print false warning and must render final graph
with tempfile.TemporaryDirectory() as tmp:
    real_awk = subprocess.check_output(["which", "awk"], text=True).strip()
    wrap = os.path.join(tmp, "awk")
    cnt = os.path.join(tmp, "cnt")
    with open(wrap, "w") as f:
        f.write(
            "#!/bin/sh\n"
            'case "$*" in\n'
            '  *"-v live=1 -v final=0"*)\n'
            f'    n=$(cat "{cnt}" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "{cnt}"\n'
            '    if [ "$n" -eq 2 ]; then sleep 2; fi\n'
            "    ;;\n"
            "esac\n"
            f'exec "{real_awk}" "$@"\n'
        )
    os.chmod(wrap, 0o755)
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 78, 0, 0))
    env = dict(os.environ, PATH=tmp + ":" + os.environ["PATH"], TERM="xterm-256color", LANG="en_US.UTF-8")
    env.pop("NO_COLOR", None)
    p = subprocess.Popen(
        [mm, "--graph", "--interval", "100ms", "--out", os.path.join(tmp, "s.csv"), "--", "sleep", "15"],
        stdout=slave, stderr=slave, env=env, start_new_session=True,
    )
    os.close(slave)
    # Drain master while waiting so macOS's 1 KiB PTY buffer cannot block frame 1.
    pre, reached = drain_pty_until(
        master,
        lambda _: os.path.exists(cnt) and open(cnt).read().strip() == "2",
        15.0,
    )
    if not reached:
        os.killpg(p.pid, signal.SIGKILL)
        os.close(master)
        p.wait(timeout=5)
        cur = open(cnt).read().strip() if os.path.exists(cnt) else "missing"
        raise AssertionError(f"timed out waiting for 2nd live graph render (cnt={cur!r}, pre={pre[-300:]!r})")
    mid, _ = drain_pty_until(master, lambda _: False, 0.1)
    os.killpg(p.pid, signal.SIGINT)
    buf = pre + mid + read_pty_all(master)
    os.close(master)
    p.wait(timeout=10)
    text = buf.decode(errors="replace")
    assert "Cannot render terminal graph" not in text, f"false render warning on SIGINT: {text[-300:]!r}"
    # Final frame must appear after clear (\033[J) and must NOT end with cursor-up (\033[...A)
    assert "\x1b[J" in text, f"expected live graph clear on SIGINT: {text[-300:]!r}"
    assert not text.rstrip().endswith("A"), f"cursor left parked above graph after SIGINT: {text[-120:]!r}"

# C) SIGTERM clears live graph (\033[J) before child prints shutdown output
with tempfile.TemporaryDirectory() as tmp:
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 78, 0, 0))
    env = dict(os.environ, TERM="xterm-256color", LANG="en_US.UTF-8")
    env.pop("NO_COLOR", None)
    csv_t = os.path.join(tmp, "t.csv")
    child = 'trap "echo clean_shutdown_1; echo clean_shutdown_2; exit 0" TERM; sleep 20'
    p = subprocess.Popen(
        [mm, "--graph", "--interval", "1s", "--out", csv_t, "--", "sh", "-c", child],
        stdout=slave, stderr=slave, env=env, start_new_session=True,
    )
    os.close(slave)
    # Wait for the first live frame to finish (\033[...A) while draining master.
    pre, drawn = drain_pty_until(
        master,
        lambda b: re.search(rb"\x1b\[\d+A", b) is not None,
        15.0,
    )
    if not drawn:
        p.kill()
        os.close(master)
        p.wait(timeout=5)
        raise AssertionError(f"timed out waiting for first live graph frame: {pre[-300:]!r}")
    mid, _ = drain_pty_until(master, lambda _: False, 0.1)
    p.send_signal(signal.SIGTERM)
    buf = pre + mid + read_pty_all(master)
    os.close(master)
    p.wait(timeout=10)
    text = buf.decode(errors="replace")
    clear_idx = text.find("\x1b[J")
    msg_idx = text.find("clean_shutdown_1")
    assert clear_idx != -1 and msg_idx != -1 and clear_idx < msg_idx, (
        f"expected \\033[J before child shutdown logs: {text[max(0, msg_idx-80):msg_idx+120]!r}"
    )
PY
    ) || { fail "graph PTY edge cases failed: $out"; return 1; }
  fi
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

test_now_ms_leading_zeros() {
  local d="$TESTDIR/tmp_dir_date" out
  mkdir -p "$d"
  # Ubuntu 26.04's uutils date drops leading zeros before truncating %3N.
  cat > "$d/date" <<'STUB'
#!/bin/sh
case "$1" in
  +%s%3N) echo "1756231800520" ;;
  +%s.%N) echo "1756231800.052012345" ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "$d/date"
  out=$(bash -c '
    # shellcheck disable=SC1090
    source "$1"
    PATH="$2"
    now_ms
  ' _ "$MEMMARK" "$d")
  [[ "$out" == "1756231800052" ]] || { fail "expected 52ms past the second, got '$out'"; return 1; }
  return 0
}

test_now_ms_bsd_date_fallback() {
  local d="$TESTDIR/tmp_dir_date"
  mkdir -p "$d"
  # Simulate BSD date printing an unsupported format literally with exit 0.
  cat > "$d/date" <<'STUB'
#!/bin/sh
if [ "${1:-}" = "+%s.%N" ]; then
  echo "1756231800.N"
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

  # 1. Normal vmmap -summary: Writable regions size (98.3M) must NOT be misparsed as region count (42),
  #    and an inline "(see MALLOC ZONE table below)" note must NOT terminate the REGION TYPE table.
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
MALLOC                             512.0M      40K      40K       0K       0K       0K       0K        1  (see MALLOC ZONE table below)
Stack                               8.0M      16K      16K       0K       0K       0K       0K        1
__TEXT                            528.0M   123.4M       0K       0K       0K       0K       0K       40
===========                      ======= ========    =====  ======= ========   ======    =====   ======
TOTAL                             391.1G    1024K     256K       0K       0K       0K       0K       42
TOTAL, minus reserved VM space    391.1G    1024K     256K       0K       0K       0K       0K       42

MALLOC ZONE                         SIZE    ALLOC      MAX   ALLOCATION
===========                      ======= ========    =====   ==========
DefaultMallocZone                 512.0M      40K      40K            3
===========                      ======= ========    =====   ==========
TOTAL                             512.0M      40K      40K            3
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

  # 4. Comma-formatted region counts and trailing spaces are parsed cleanly
  cat > "$d/vmmap" <<'STUB'
#!/usr/bin/env bash
printf 'Physical footprint: 1.5M\nREGION TYPE SIZE COUNT \nTOTAL 100M 1,234 \n'
STUB
  chmod +x "$d/vmmap"

  res=$(PATH="$d:$PATH" bash -c '
    # shellcheck disable=SC1090
    source "$1"
    macos_vmmap_footprint_regions 101
  ' _ "$MEMMARK")
  [[ "$res" == "1536,1234" ]] || { fail "vmmap comma-count parser expected '1536,1234', got '$res'"; return 1; }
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
  local f="$TESTDIR/tmp_vmmap.csv" d="$TESTDIR/tmp_dir_vmmap_live" ec=0
  if ! command -v vmmap >/dev/null 2>&1; then
    # On macOS without vmmap, columns should still be present as blank; verify CSV shape
    "$MEMMARK" --interval 200ms --duration 600ms --out "$f" -- sleep 0.3 >/dev/null 2>&1 || ec=$?
    [[ $ec -eq 0 ]] || { fail "macos no-vmmap exit code=$ec"; return 1; }
    require_file "$f" || return 1
    check_columns_count "$f" || { fail "csv columns count != 10"; return 1; }
    return 0
  fi

  # Apple-signed system binaries like /bin/sleep are protected by SIP on macOS,
  # so non-root vmmap cannot inspect them. Build and ad-hoc sign a local helper
  # with get-task-allow so vmmap can inspect it on standard macOS runners.
  mkdir -p "$d"
  local spid="" target="$d/vmmap_target" ready="$d/ready" i=0
  cat > "$d/entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.get-task-allow</key>
  <true/>
</dict>
</plist>
PLIST
  if command -v cc >/dev/null 2>&1; then
    cat > "$d/target.c" <<'C'
#include <stdio.h>
#include <unistd.h>
int main(int argc, char **argv) {
  if (argc > 1) { FILE *f = fopen(argv[1], "w"); if (f) fclose(f); }
  sleep(10);
  return 0;
}
C
    if cc -o "$target" "$d/target.c" >/dev/null 2>&1; then
      if command -v codesign >/dev/null 2>&1; then
        codesign -f -s - --entitlements "$d/entitlements.plist" "$target" >/dev/null 2>&1 || true
      fi
      "$target" "$ready" & spid=$!
      while [[ ! -e "$ready" && $i -lt 40 ]]; do
        sleep 0.05
        i=$((i + 1))
      done
    fi
  fi
  if [[ -z "$spid" ]]; then
    if cp /bin/sleep "$target" 2>/dev/null && command -v codesign >/dev/null 2>&1 &&
       codesign -f -s - --entitlements "$d/entitlements.plist" "$target" >/dev/null 2>&1; then
      "$target" 10 & spid=$!
      sleep 0.1
    else
      sleep 10 & spid=$!
    fi
  fi

  "$MEMMARK" --pid "$spid" --interval 200ms --duration 600ms --out "$f" >/dev/null 2>&1 || ec=$?
  if [[ $ec -ne 0 ]]; then
    cleanup_pid "$spid"
    fail "macos vmmap exit code=$ec"
    return 1
  fi
  if ! require_file "$f"; then
    cleanup_pid "$spid"
    return 1
  fi
  # Columns 9 and 10 should be digits (could be 0)
  if ! awk -F, 'NR>1 && $9 ~ /^[0-9]+$/ && $10 ~ /^[0-9]+$/ {ok=1} END{exit ok?0:1}' "$f"; then
    local diag_csv diag_vmmap=""
    diag_csv=$(tail -n 1 "$f" 2>/dev/null || true)
    diag_vmmap=$(vmmap -summary "$spid" 2>&1 | awk 'NR<=5 || /Physical footprint|REGION TYPE|TOTAL/ {print}' | head -n 15 || true)
    cleanup_pid "$spid"
    fail "vmmap columns not numeric (last row: '$diag_csv'; vmmap: $diag_vmmap)"
    return 1
  fi
  cleanup_pid "$spid"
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
  bash -c '
    # shellcheck disable=SC1090
    source "$1"
    PATH="$2"
    in_path_dir "$3"
  ' _ "$INSTALLER" "$d/*:$target_dir/:/usr/bin" "$target_dir" || ec=$?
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
  run_test "graph-snapshot" test_graph_snapshot
  run_test "graph-history" test_graph_history
  run_test "graph-terminal" test_graph_terminal
  run_test "graph-edge-cases" test_graph_edge_cases
  run_test "chart-optional" test_chart_optional
  run_test "chart-gnuplot-escaping-and-guards" test_chart_gnuplot_escaping_and_guards
  run_test "now-ms-leading-zeros" test_now_ms_leading_zeros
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
