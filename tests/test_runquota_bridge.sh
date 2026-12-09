#!/usr/bin/env bash
# test_runquota_bridge
#
# RQE-M6b: the heavy, finite `nix build` commands of scripts/ci.sh and scripts/ci-all.sh (the devShell
# builds) take a RunQuota lease and run at the granted width instead of assuming every core is theirs.
# A script that lost its bridge still PASSES (nix just runs wider), so the only thing that can notice
# is a test of the bound itself. This is that test.
#
# WHAT IS REAL. A private `runquotad` (small CPU budget, socket in a scratch directory,
# RUNQUOTA_SOCKET + RUNQUOTA_ENDPOINT_SCOPE=private, so no other daemon is touched); the REAL
# `runquota run` with its REAL `nix` adapter; the REAL scripts/runquota-bridge.sh; and the REAL
# scripts/ci.sh and scripts/ci-all.sh, run several sessions at once (a scratch copy of scripts/, so
# --mutate can edit it; the default run copies it unchanged).
#
# WHAT IS STUBBED, AND WHY. `nix` and `nom` are shims first on PATH. The real devShell builds take
# minutes to hours on a shared host and are forbidden here; the unit under test is WHICH commands
# reach the bridge and WHAT ARGUMENTS they arrive with, not what nix does. The shim records argv and
# RUNQUOTA_RUN_WIDTH, then starts one `sleep $STUB_SLEEP` per build slot nix would use (max-jobs x
# cores; unconstrained is modelled as 8), holds them all together until every one is running and the
# /proc sampler has made a full pass after that (at least 0.25 s), then ends them. STUB_SLEEP is
# unique to this run (its fraction is derived from its pid), so /proc sampling by exact command line
# counts the CPU slots in use across this run's sessions only, even when another copy of a test of
# this shape runs on the same host. Peaks are read from /proc every 5 ms, never from a log. Not
# exercised: real nix's treatment of --max-jobs/--cores, and distributed builds (`--builders`: Nix's
# build hook does not count remote jobs against max-jobs). NOT BOUNDED: `nix flake check` (it also
# builds the checks, but the adapter does not recognise it).
#
# TIMING. Nothing here depends on how the host schedules the test: a build holds all its slots
# together until the /proc sampler has made a full pass that began after they were up, and the
# sessions start only after the sampler's first pass.
#
# LIMITS OF ITS PROCESS HANDLING. An interrupt stops what this script started by walking parent
# links from the processes it recorded (stop_tree), so a descendant that was reparented away from
# them first (a double fork, or a child whose parent exited) is not found and is left running. Only
# the concurrent sessions of a measurement are bounded in time (RQB_SESSION_TIMEOUT): the single
# foreground calls of `run_ci` / `run_ci_all` (the real scripts) elsewhere in the test have no time
# limit, and a hung one hangs the test.
#
# WHAT IT ASSERTS
#   1. static: every `build` line in scripts/*.sh, tests/*.sh and the Justfile carries the bridge
#      (one file is excluded by name: test_no_nix_gc_override.sh quotes `nix build` as data), and
#      every script that enters `nix develop .#move` first builds that shell through the bridge;
#   2. dynamic: N sessions running the real scripts at once never exceed the budget AND exceed 1;
#   3. `--max-jobs 1 --cores N` arrives right after `build`; the rest of argv (brace-expanded attrs,
#      --json, -L, ...) is unchanged and in order; `nix flake check` is unchanged (not wrapped);
#   4. stdout and exit status pass through;
#   5. controls: RQ= turns the bridge off, a runquota lacking the verb is not used, no runquota on
#      PATH runs nix unchanged, `nom build` is run as `nix build` under a lease only;
#   6. NEGATIVE CONTROL (--mutate): the bridge is deleted from a copy of the real scripts and the same
#      measurement must then exceed the budget. Prints "MUTATION KILLED" when it does.
#
# Usage: tests/test_runquota_bridge.sh [--mutate]      (or: just test-runquota-bridge [--mutate])
set -uo pipefail

MUTATE=0
[ "${1:-}" = "--mutate" ] && MUTATE=1
REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
BUDGET=3
# The RQ= and --mutate controls must exceed the budget by construction, not by timing: the stub
# models an unbounded build as 8 slots held together until the sampler has seen them.
[ 8 -gt "$BUDGET" ] || { echo "test_runquota_bridge: an unbounded build (8 slots) must exceed BUDGET" >&2; exit 2; }
SESSIONS=6
# How long the sessions of one measurement may run before they are stopped and it fails. They take
# seconds; the bound exists so that a hung `runquota run` or build fails the test instead of hanging it.
SESSION_TIMEOUT="${RQB_SESSION_TIMEOUT:-300}"
case "$SESSION_TIMEOUT" in
  ''|*[!0-9]*|0*) echo "test_runquota_bridge: RQB_SESSION_TIMEOUT must be a positive integer of seconds, not [$SESSION_TIMEOUT]" >&2; exit 2 ;;
esac
PASS=0; FAILED=0
pass() { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL $1"; }
die() { echo "test_runquota_bridge: $*" >&2; exit 2; }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected [$2], got [$3])"; fi; }
assert_ge() { if [ "$3" -ge "$2" ]; then pass "$1 ($3 >= $2)"; else fail "$1 (expected >= $2, got $3)"; fi; }
assert_contains() { case "$3" in *"$2"*) pass "$1" ;; *) fail "$1 (missing [$2] in [$3])" ;; esac; }

command -v runquota >/dev/null || die "runquota and runquotad are required on PATH"
command -v runquotad >/dev/null || die "runquota and runquotad are required on PATH"
command -v python3 >/dev/null || die "python3 is required (the /proc sampler)"

# A Unix socket path is limited to ~100 bytes: keep the scratch directory under a short parent.
S="$(mktemp -d "/tmp/rqd.XXXXXX")" || die "mktemp failed"
DAEMON_PID=""
# stop_daemon PID SOCKET: stop a daemon this script started, and only if the pid still names its
# socket: TERM, up to 5 s for it to exit (a zombie has exited; it is this script's child), then KILL.
stop_daemon() {
  local pid="$1" sock="$2" st
  [ -n "$pid" ] || return 0
  ps -o args= -p "$pid" 2>/dev/null | grep -q -- "--socket $sock" || return 0
  kill "$pid" 2>/dev/null
  for _ in $(seq 50); do
    st="$(ps -o stat= -p "$pid" 2>/dev/null)"
    case "$st" in ''|Z*) return 0 ;; esac
    sleep 0.1
  done
  kill -9 "$pid" 2>/dev/null
}
# --- processes started during a measurement -------------------------------------------------------
# measure_peak runs the sampler and the sessions in the background. Each is recorded here as
# "<pid> <start time>", so cleanup can stop the ones still running when the script is interrupted:
# a Ctrl-C does not reach them (a non-interactive shell starts background jobs with SIGINT ignored),
# and TERM is delivered to this script only.
PIDDIR="$S/pids"
mkdir -p "$PIDDIR" || die "mkdir"
# start_of PID: set START to the process's start time (field 22 of /proc/PID/stat, proc(5)); with
# the pid it names one process, where a pid alone may name a later process once this one is gone.
# Fails when there is no such process or it is a zombie (it has exited and only waits to be reaped).
# Builtins only (no command substitution, no fork), so measure_into can call it while it holds
# INT and TERM.
start_of() {
  local s f
  START=""
  { read -r s <"/proc/$1/stat"; } 2>/dev/null || return 1
  s="${s##*) }"   # drop "pid (comm) ": comm may hold spaces, and ends at the last ") "
  read -r -a f <<<"$s"
  [ "${f[0]:-}" != Z ] && [ -n "${f[19]:-}" ] || return 1
  START="${f[19]}"
}
# is_running PID START: PID still names the process that started at START.
is_running() { start_of "$1" && [ "$START" = "$2" ]; }
# record_pid NAME PID / forget_pid NAME...: note, or drop the note of, a process cleanup must stop.
record_pid() { start_of "$2" && echo "$2 $START" >"$PIDDIR/$1"; return 0; }
forget_pid() { local n; for n in "$@"; do rm -f "$PIDDIR/$n"; done; }
# recorded_running NAME: the process recorded as NAME is still running.
recorded_running() {
  local pid st
  [ -f "$PIDDIR/$1" ] && read -r pid st <"$PIDDIR/$1" && is_running "$pid" "$st"
}
# stop_recorded_one NAME: stop the process recorded as NAME, and what it started, if it still runs.
stop_recorded_one() {
  local pid st
  [ -f "$PIDDIR/$1" ] && read -r pid st <"$PIDDIR/$1" && stop_tree "$pid" "$st"
  return 0
}
# stop_tree PID [START]: stop PID and everything it started: TERM, up to 5 s for them to exit, then
# KILL. With START, only if PID still names the process that started then. Each process is stopped
# (SIGSTOP) before its children are listed, so none can start another unseen; the list is taken
# before any is ended, because a child whose parent has gone can no longer be found from it.
stop_tree() {
  local want="${2:-}" queue=("$1") procs=() p st i
  if [ -n "$want" ]; then is_running "$1" "$want" || return 0; fi
  while [ "${#queue[@]}" -gt 0 ]; do
    p="${queue[0]}"; queue=("${queue[@]:1}")
    start_of "$p" || continue
    kill -STOP "$p" 2>/dev/null || continue
    procs+=("$p:$START")
    # shellcheck disable=SC2207 # pids: no spaces or globs
    queue+=($(ps -o pid= --ppid "$p" 2>/dev/null))
  done
  [ "${#procs[@]}" -gt 0 ] || return 0
  for p in "${procs[@]}"; do kill -TERM "${p%%:*}" 2>/dev/null; done
  for p in "${procs[@]}"; do kill -CONT "${p%%:*}" 2>/dev/null; done
  for i in $(seq 50); do
    st=0
    for p in "${procs[@]}"; do is_running "${p%%:*}" "${p#*:}" && st=1; done
    [ "$st" = 0 ] && return 0
    sleep 0.1
  done
  for p in "${procs[@]}"; do is_running "${p%%:*}" "${p#*:}" && kill -KILL "${p%%:*}" 2>/dev/null; done
  return 0
}
# stop_recorded: stop every recorded process still running, with what it started.
stop_recorded() {
  local f pid st
  for f in "$PIDDIR"/*; do
    [ -f "$f" ] || continue
    read -r pid st <"$f" && stop_tree "$pid" "$st"
  done
}
cleanup() {
  # A second INT or TERM must not cut cleanup short: it would leave processes SIGSTOPped in the middle
  # of stop_tree, the daemon running and $S behind. The processes it starts inherit the ignore; none
  # of them needs either signal.
  trap '' INT TERM
  # Daemons are stopped on every exit, RQB_KEEP included: RQB_KEEP keeps the files, never a process.
  # (A kept run once left its daemon running for hours after its directory had been deleted.)
  # The sessions and the sampler go first: their `runquota run` clients talk to the daemon.
  stop_recorded
  stop_daemon "$DAEMON_PID" "$S/rq.sock"
  [ -n "${RQB_KEEP:-}" ] && { echo "kept $S" >&2; return; }
  rm -rf "$S"
}
trap cleanup EXIT
# A signal ends the script through `exit`, so the EXIT trap (cleanup) runs then too.
trap 'exit 130' INT
trap 'exit 143' TERM

# --- the tree under test: a scratch copy of the real scripts (or of the mutated ones) ------------
TREE="$S/tree"
mkdir -p "$TREE/scripts" || die "mkdir"
cp "$REPO_ROOT"/scripts/*.sh "$TREE/scripts/" || die "copy scripts"
if [ "$MUTATE" = 1 ]; then
  # Delete the bridge from every call site: `"$bridge" run -- $nix build` becomes `$nix build`.
  sed -i -e 's/"\$bridge" run -- //' "$TREE/scripts/ci.sh" "$TREE/scripts/ci-all.sh" || die "mutate"
  grep -q '"\$bridge" run --' "$TREE"/scripts/ci.sh "$TREE"/scripts/ci-all.sh && die "mutation left a bridge behind"
  echo "mutation removed the bridge from scripts/ci.sh and scripts/ci-all.sh"
fi

# --- private daemon ------------------------------------------------------------------------------
export RUNQUOTA_SOCKET="$S/rq.sock" RUNQUOTA_ENDPOINT_SCOPE=private
# Isolate the private daemon from this host's configuration. Without --host-config it reads
# /etc/runquota/runquotad.toml where one exists, and settings there (predictive admission into the
# tails of running leases, an admission order, a starvation bound) would make what this test
# measures depend on the host it runs on. The file names only the default it relies on.
printf '[admission]\npredictive = "off"\n' >"$S/host.toml"
# CPU pressure is read from a file held at zero for the same reason. It has no effect in the runquota
# installed today, where pressure only gates predictive admission and widening; newer builds also
# hold declared-width admissions on pressure (above a floor of one slot at this budget), and a
# loaded host would then serialise the leases this test measures.
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' >"$S/psi"
runquotad --socket "$S/rq.sock" --cpu-milli $((BUDGET * 1000)) --memory-bytes 17179869184 \
  --no-write-stats --host-config "$S/host.toml" --cpu-pressure-file "$S/psi" --estimate-db "$S/est.db" --observation-db "$S/obs.db" --log-file "$S/rqd.log" \
  >"$S/rqd.out" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 100); do runquota status >/dev/null 2>&1 && break; sleep 0.1; done
runquota status >/dev/null 2>&1 || die "the private runquotad did not answer: $(tail -3 "$S/rqd.log" "$S/rqd.out" 2>/dev/null)"

# --- the nix and nom stubs -----------------------------------------------------------------------
# A slot's command line: a long sleep the stub ends itself, unique to this run (see the header).
STUB_SLEEP="59.$(printf '%07d' "$$")"; export STUB_SLEEP
mkdir -p "$S/bin"
cat >"$S/bin/nix" <<'EOF2'
#!/usr/bin/env bash
# test shim: record argv and the granted width, answer like nix, hold the slots a build would use.
prog="$(basename "$0")"
# One write per line: sessions append at once, and a line written in pieces (one printf per word)
# interleaves with another session's (seen: "nix W=unsetnix W=3 [flake] [build] ...").
line="$(printf '%s W=%s' "$prog" "${RUNQUOTA_RUN_WIDTH:-unset}"; for a in "$@"; do printf ' [%s]' "$a"; done)"
printf '%s\n' "$line" >>"$NIX_STUB_LOG"
case "${1:-}" in
  build) ;;
  *) exit 0 ;;                                   # `nix flake check`: recorded, no slots
esac
json=0; for a in "$@"; do [ "$a" = "--json" ] && json=1; done
if [ "$json" = 1 ]; then
  echo '[{"drvPath":"/nix/store/stub.drv","outputs":{"out":"/nix/store/stub-out"}}]'
else
  echo "nix-stub-output"
fi
[ -n "${NIX_STUB_FAIL:-}" ] && exit 7
# Slots in use = max-jobs x cores; a nix with neither flag is modelled as using every core (8).
jobs=1; cores=8
while [ $# -gt 0 ]; do
  case "$1" in
    --max-jobs|-j) jobs="$2"; shift ;;
    --cores) cores="$2"; shift ;;
  esac
  shift
done
t0="$(date +%s.%N)"
# Hold the slots TOGETHER: start them all, keep them until every one is running and the sampler
# has made a full pass after that (at least 0.25 s), then end them. Separate fixed-length sleeps
# overlapped only by luck: on a saturated host the second slot of a build could start after the
# first had ended, and a run read a peak of 1.
slots=()
trap 'kill "${slots[@]}" 2>/dev/null' EXIT   # a stub that is killed leaves no slot behind
for _ in $(seq $((jobs * cores))); do sleep "$STUB_SLEEP" & slots+=($!); done
# A fork that has returned is not yet a `sleep` in /proc: wait until every slot has exec'd it
# (bounded, 5 s per slot), so the sampler passes counted below can see all of them.
for pid in "${slots[@]}"; do
  for _ in $(seq 500); do
    [ "$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null)" = "sleep $STUB_SLEEP " ] && break
    sleep 0.01
  done
done
# Keep holding until the sampler (when one is running) has made a full pass that began after the
# slots were all up, so it sees them however the host schedules it. Bounded at 30 s.
c0=""; [ -n "${SAMPLER_PASSES:-}" ] && [ -e "$SAMPLER_PASSES" ] && c0="$(cat "$SAMPLER_PASSES" 2>/dev/null)"
sleep 0.25
if [ -n "$c0" ]; then
  for _ in $(seq 300); do c="$(cat "$SAMPLER_PASSES" 2>/dev/null)"; [ "${c:-0}" -ge $((c0 + 2)) ] && break; sleep 0.1; done
fi
kill "${slots[@]}" 2>/dev/null
wait "${slots[@]}" 2>/dev/null || true
slots=()   # reaped: the EXIT trap must not signal pids that may have been reused
# One write per line, as for the log: when this build held its slots, for the failure dump.
printf '%s %s W=%s slots=%s\n' "$t0" "$(date +%s.%N)" "${RUNQUOTA_RUN_WIDTH:-unset}" "$((jobs * cores))" >>"$NIX_STUB_TIMELINE"
EOF2
chmod +x "$S/bin/nix"; cp "$S/bin/nix" "$S/bin/nom"
export PATH="$S/bin:$PATH" NIX_STUB_LOG="$S/stub.log" NIX_STUB_TIMELINE="$S/timeline"
unset RUNQUOTA_RUN_WIDTH RQ NIX_STUB_FAIL

cat >"$S/sample.py" <<'EOF2'
import os, sys, time
stop, out, dur, ready, passes_file = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
passes = 0
want = b'sleep\x00' + dur.encode() + b'\x00'
peak = 0
while not os.path.exists(stop):
    n = 0
    for p in os.listdir('/proc'):
        if p.isdigit():
            try:
                with open('/proc/%s/cmdline' % p, 'rb') as f:
                    if f.read() == want:
                        n += 1
            except OSError:
                pass
    peak = max(peak, n)
    passes += 1
    with open(passes_file + '.tmp', 'w') as f:
        f.write(str(passes))
    os.replace(passes_file + '.tmp', passes_file)  # a reader never sees half a number
    if not os.path.exists(ready):
        open(ready, 'w').close()  # one full pass done: the caller may start the sessions
    time.sleep(0.005)
open(out, 'w').write(str(peak))
EOF2

# stdin is /dev/null so `tty -s` is false and the scripts pick `nix`, whatever terminal runs this test.
run_ci() { bash "$TREE/scripts/ci.sh" </dev/null; }
run_ci_all() { bash "$TREE/scripts/ci-all.sh" </dev/null; }
run_scripts() { run_ci >/dev/null 2>&1 && run_ci_all >/dev/null 2>&1; }

# measure_peak <label>: SESSIONS sessions at once, each running both real scripts; print the peak.
# dump_timeline <label>: when each stub build held its slots and when each session ran, relative to
# the first session's start; printed when the "more than one slot" check fails, to diagnose it.
dump_timeline() {
  echo "  diagnosis: builds (start end width slots), then sessions, seconds from the first session start"
  local t0; t0="$(sort -k4 -n "$S/sessions.$1" | awk 'NR == 1 { print $4 }')"
  sort -n "$NIX_STUB_TIMELINE" | awk -v t="$t0" '{ printf "    build %.3f %.3f %s %s\n", $1 - t, $2 - t, $3, $4 }'
  sort -k4 -n "$S/sessions.$1" | awk -v t="$t0" '{ printf "    session %s %s %.3f %s\n", $2, $3, $4 - t, $5 }'
}

# await_sessions LABEL N: wait for sessions 1..N of one measurement, for at most SESSION_TIMEOUT
# seconds in all. A plain `wait` has no bound, and one hung `runquota run` or build hung the test.
# Each session is followed through its record (pid and start time), so a pid reused after it ended
# is never mistaken for it; the caller's `wait` then only collects the statuses. On time-out, stop
# the sessions still running (and what they started) and fail.
await_sessions() {
  local label="$1" n="$2" deadline=$((SECONDS + SESSION_TIMEOUT)) i late=0
  for i in $(seq "$n"); do
    while recorded_running "$label.session.$i" && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.1; done
  done
  for i in $(seq "$n"); do
    recorded_running "$label.session.$i" || continue
    late=$((late + 1)); stop_recorded_one "$label.session.$i"
  done
  [ "$late" = 0 ] && return 0
  echo "test_runquota_bridge: $late of $n sessions ($label) did not finish within $SESSION_TIMEOUT s (RQB_SESSION_TIMEOUT); they were stopped" >&2
  return 1
}

# measure_into VAR LABEL: set VAR to the peak measure_peak LABEL prints (empty when it failed). It
# runs measure_peak in the background and waits for it rather than inside $(...): bash runs a trap
# only once a command substitution has ended, so an INT or TERM would otherwise reach cleanup only
# after every session had finished. Recorded, so cleanup stops it and what it started.
measure_into() {
  local out="$S/measure.$2" mp pending=""
  : >"$out"
  # Between the fork and its record an interrupt would leave the measurement unrecorded: hold INT and
  # TERM across that gap (noted, not acted on; the background child gets the default actions back),
  # then act on one that came. record_pid uses builtins only, so no fork defers the trap further.
  trap 'pending=130' INT; trap 'pending=143' TERM
  measure_peak "$2" >"$out" & mp=$!
  record_pid "$2.measure" "$mp"
  trap 'exit 130' INT; trap 'exit 143' TERM
  [ -n "$pending" ] && exit "$pending"
  wait "$mp"
  forget_pid "$2.measure"
  printf -v "$1" '%s' "$(cat "$out")"
}

measure_peak() {
  local label="$1" rc_total=0 pids=() sp i p
  rm -rf "$S/stop" "$S/peak.$label" "$S/ready.$label" "$S/passes.$label"; : >"$NIX_STUB_LOG"; : >"$NIX_STUB_TIMELINE"; : >"$S/sessions.$label"
  python3 -I "$S/sample.py" "$S/stop" "$S/peak.$label" "$STUB_SLEEP" "$S/ready.$label" "$S/passes.$label" & sp=$!
  record_pid "$label.sampler" "$sp"
  # Start the sessions only after the sampler has made one full pass over /proc. A sampler that
  # starts late misses the builds and reports a low peak, which passes the budget check without
  # measuring anything (measured: with its start delayed 2.3 s, the peak read 0).
  for _ in $(seq 1200); do [ -e "$S/ready.$label" ] && break; sleep 0.05; done
  if [ ! -e "$S/ready.$label" ]; then
    # `die` here would only end the background subshell measure_into runs this in: stop the
    # sampler, print nothing, and let the caller fail on the empty peak.
    : >"$S/stop"; stop_recorded_one "$label.sampler"; wait "$sp" 2>/dev/null; forget_pid "$label.sampler"
    echo "test_runquota_bridge: the /proc sampler did not complete a pass within 60 s" >&2
    return 1
  fi
  for i in $(seq "$SESSIONS"); do
    ( export SAMPLER_PASSES="$S/passes.$label"; echo "session $i start $(date +%s.%N)" >>"$S/sessions.$label"; run_scripts; rc=$?; echo "session $i end $(date +%s.%N) rc=$rc" >>"$S/sessions.$label"; exit "$rc" ) & pids+=($!)
    record_pid "$label.session.$i" "$!"
  done
  if ! await_sessions "$label" "${#pids[@]}"; then
    : >"$S/stop"; stop_recorded_one "$label.sampler"; wait "$sp" 2>/dev/null
    forget_pid "$label.sampler"; rm -f "$PIDDIR/$label".session.*
    return 1
  fi
  for p in "${pids[@]}"; do wait "$p" || rc_total=$((rc_total + 1)); done
  : >"$S/stop"; wait "$sp"
  forget_pid "$label.sampler"; rm -f "$PIDDIR/$label".session.*
  echo "$rc_total" >"$S/rc.$label"
  cat "$S/peak.$label"
}

if [ "$MUTATE" = 1 ]; then
  measure_into peak mutated
  [ -n "$peak" ] || die "no peak was measured (mutated)"
  echo "mutated (bridge deleted from the real scripts): peak concurrent build slots = $peak, budget = $BUDGET"
  if [ "$peak" -gt "$BUDGET" ]; then echo "MUTATION KILLED"; exit 0; fi
  dump_timeline mutated
  echo "MUTATION SURVIVED: the measurement does not depend on the bridge"; exit 1
fi

# =================================================================================================
echo "== 1. no build is un-bridged (static, over the real scripts) =="
# Every executable line that runs `build` through nix/nom/$nix must carry the bridge. `nix flake
# check` is deliberately not in this set: the adapter does not recognise it. This file is not
# scanned (it quotes the patterns), nor is test_no_nix_gc_override.sh, whose `nix build` lines are
# strings it greps for, never run.
scanned=()
for f in "$REPO_ROOT"/scripts/*.sh "$REPO_ROOT"/tests/*.sh "$REPO_ROOT/Justfile"; do
  case "$(basename "$f")" in test_runquota_bridge.sh|test_no_nix_gc_override.sh) continue ;; esac
  scanned+=("$f")
done
builds="$(grep -nE '(nix|nom|\$nix|\$\{nix\}) +build( |$)|nix-build' "${scanned[@]}" | grep -vE ':[0-9]+:[[:space:]]*#' || true)"
unbridged="$(printf '%s\n' "$builds" | grep -v 'runquota-bridge\.sh" run \|"\$bridge" run ' | grep . || true)"
assert_eq "every executable build line in scripts/, tests/ and the Justfile carries the bridge" "" "$unbridged"
assert_eq "the six known build sites are the only ones" 6 "$(printf '%s\n' "$builds" | grep -c .)"
for f in $(grep -lE '^[^#]*nix develop .*#move' "${scanned[@]}"); do
  if grep -qE 'runquota-bridge\.sh" run -- nix build .*devShells\.\$[a-z]+\.move' "$f"; then
    pass "$(basename "$f"): the move shell is built under the bridge before nix develop"
  else
    fail "$(basename "$f") enters nix develop .#move without building it under the bridge first"
  fi
done

echo "== 2. sessions at once, one budget =="
measure_into peak bridged
[ -n "$peak" ] || die "no peak was measured (bridged)"
assert_eq "all $SESSIONS sessions of the real scripts exited 0" 0 "$(cat "$S/rc.bridged")"
assert_ge "the bridge let more than one build slot run at once (a width above one was really granted)" 2 "$peak"
[ "$peak" -ge 2 ] || dump_timeline bridged
if [ "$peak" -le "$BUDGET" ]; then pass "peak concurrent build slots $peak <= budget $BUDGET"; else fail "peak $peak exceeds budget $BUDGET"; fi
echo "  measured peak $peak of budget $BUDGET across $SESSIONS sessions x 2 scripts"
builds_logged="$(grep -c '^nix W=[^ ]* \[build\]' "$NIX_STUB_LOG")"
assert_eq "every session's two builds reached the stub" $((SESSIONS * 2)) "$builds_logged"
bad="$(grep -E '\[build\]' "$NIX_STUB_LOG" | grep -vE '^nix W=[1-9][0-9]* \[build\] \[--max-jobs\] \[1\] \[--cores\] \[[1-9][0-9]*\] ' || true)"
assert_eq "every build arrives with --max-jobs 1 --cores N right after build" "" "$bad"
mism="$(grep -E '\[build\]' "$NIX_STUB_LOG" | awk '{ split($2,a,"="); match($0,/\[--cores\] \[[0-9]+\]/); w=substr($0,RSTART+11,RLENGTH-12); if (a[2]!=w) print }')"
assert_eq "--cores equals RUNQUOTA_RUN_WIDTH on every line" "" "$mism"

echo "== 3. argv passes through unchanged and in order =="
strip_inserted() { sed -E 's/ \[--max-jobs\] \[1\] \[--cores\] \[[0-9]+\]//; s/ W=[^ ]+//'; }
sys="$(case "$(uname -s).$(uname -m)" in Linux.x86_64) echo x86_64-linux;; Linux.aarch64) echo aarch64-linux;; Darwin.x86_64) echo x86_64-darwin;; Darwin.*) echo aarch64-darwin;; esac)"
: >"$NIX_STUB_LOG"; run_ci >/dev/null 2>&1; cp "$NIX_STUB_LOG" "$S/ci.bridged"
: >"$NIX_STUB_LOG"; RQ='' run_ci >/dev/null 2>&1; cp "$NIX_STUB_LOG" "$S/ci.plain"
assert_eq "ci.sh: bridged argv == unbridged argv minus the adapter's flags (flake check included)" \
  "$(strip_inserted <"$S/ci.plain")" "$(strip_inserted <"$S/ci.bridged")"
assert_contains "ci.sh: the build line is as written" "nix W=unset [build] [--json] [--print-build-logs] [.#devShells.$sys.default]" "$(cat "$S/ci.plain")"
assert_contains "ci.sh: flags land right after build, attrs and flags intact, in order" "[build] [--max-jobs] [1] [--cores] [" "$(cat "$S/ci.bridged")"
assert_contains "ci.sh: the rest of argv follows" "] [--json] [--print-build-logs] [.#devShells.$sys.default]" "$(cat "$S/ci.bridged")"
: >"$NIX_STUB_LOG"; run_ci_all >/dev/null 2>&1; cp "$NIX_STUB_LOG" "$S/all.bridged"
: >"$NIX_STUB_LOG"; RQ='' run_ci_all >/dev/null 2>&1; cp "$NIX_STUB_LOG" "$S/all.plain"
assert_eq "ci-all.sh: bridged argv == unbridged argv minus the adapter's flags" \
  "$(strip_inserted <"$S/all.plain")" "$(strip_inserted <"$S/all.bridged")"
assert_contains "ci-all.sh: the brace-expanded attrs, --json, -L arrive in order after the flags" \
  "] [-L] [--json] [--no-link] [--keep-going] [.#devShells.x86_64-linux.default] [.#devShells.x86_64-darwin.default] [.#devShells.aarch64-darwin.default]" "$(cat "$S/all.bridged")"
assert_eq "ci-all.sh is one bridged build, not three" 1 "$(grep -c '\[build\]' "$S/all.bridged")"
for f in ci.bridged all.bridged; do
  assert_contains "$f: 'nix flake check' is unchanged (not wrapped, no width flags)" "nix W=unset [flake] [check]" "$(cat "$S/$f")"
done
: >"$NIX_STUB_LOG"; "$TREE/scripts/runquota-bridge.sh" run -- nix build --cores 2 .#x >/dev/null
assert_contains "an explicit --cores is respected" "[build] [--max-jobs] [1] [--cores] [2] [.#x]" "$(cat "$NIX_STUB_LOG")"

echo "== 4. stdout and exit status =="
out="$("$TREE/scripts/runquota-bridge.sh" run -- nix build .#x)"
assert_eq "a \$(...) capture sees only the command's own output" "nix-stub-output" "$out"
out="$(run_ci 2>/dev/null)"
assert_eq "ci.sh's stdout is the build's JSON only" '[{"drvPath":"/nix/store/stub.drv","outputs":{"out":"/nix/store/stub-out"}}]' "$out"
NIX_STUB_FAIL=1 "$TREE/scripts/runquota-bridge.sh" run -- nix build .#x >/dev/null; assert_eq "the command's exit status passes through the bridge" 7 "$?"
NIX_STUB_FAIL=1 run_ci >/dev/null 2>&1; assert_eq "a failing build fails ci.sh with the build's status" 7 "$?"
NIX_STUB_FAIL=1 run_ci_all >/dev/null 2>&1; assert_eq "a failing build fails ci-all.sh with the build's status" 7 "$?"
"$TREE/scripts/runquota-bridge.sh" >/dev/null 2>&1; assert_eq "a bad invocation (no verb) is a usage error" 2 "$?"
"$TREE/scripts/runquota-bridge.sh" run nix build >/dev/null 2>&1; assert_eq "a missing -- is a usage error" 2 "$?"

echo "== 5. the escape hatch and its controls =="
: >"$NIX_STUB_LOG"
RQ='' "$TREE/scripts/runquota-bridge.sh" run -- nix build .#x >/dev/null
assert_eq "RQ= runs nix with no lease and no width flag" "nix W=unset [build] [.#x]" "$(cat "$NIX_STUB_LOG")"
RQ='' measure_into peak_off off
[ -n "$peak_off" ] || die "no peak was measured (off)"
assert_ge "RQ= turns the bridge off: the same sessions then exceed the budget" $((BUDGET + 1)) "$peak_off"
[ "$peak_off" -gt "$BUDGET" ] || dump_timeline off
: >"$NIX_STUB_LOG"
RQ='env RUNQUOTA_RUN_WIDTH=2' "$TREE/scripts/runquota-bridge.sh" run -- nix build .#x >/dev/null
assert_eq "RQ=<prefix> replaces the prefix (width taken from it)" "nix W=2 [build] [.#x]" "$(cat "$NIX_STUB_LOG")"
# A runquota that predates the verb prints usage and exits 0 -- it must not be used.
mkdir -p "$S/old"; printf '#!/usr/bin/env bash\necho "usage: runquota ..."; exit 0\n' >"$S/old/runquota"; chmod +x "$S/old/runquota"
: >"$NIX_STUB_LOG"
PATH="$S/old:$PATH" "$TREE/scripts/runquota-bridge.sh" run -- nix build .#x >/dev/null
assert_eq "a runquota without the run verb is not used; nix runs unchanged" "nix W=unset [build] [.#x]" "$(cat "$NIX_STUB_LOG")"
# A PATH of symlinks to just the tools the script and the stub use: whole tool directories (e.g. a Nix
# profile's bin/) can also hold `runquota`, which would defeat the control.
mkdir -p "$S/nort"
for t in bash env tr dirname basename seq sleep cat date; do ln -sf "$(command -v "$t")" "$S/nort/$t"; done
: >"$NIX_STUB_LOG"
PATH="$S/bin:$S/nort" "$TREE/scripts/runquota-bridge.sh" run -- nix build .#x >/dev/null
assert_eq "with no runquota on PATH nix runs unchanged" "nix W=unset [build] [.#x]" "$(cat "$NIX_STUB_LOG")"
# nom: the adapter does not know it, so under a lease it is run as nix; unleased it stays nom.
: >"$NIX_STUB_LOG"
"$TREE/scripts/runquota-bridge.sh" run -- nom build -L .#x >/dev/null
assert_contains "under a lease nom build runs as nix build with the width flags" "nix W=" "$(cat "$NIX_STUB_LOG")"
assert_contains "... carrying --max-jobs 1 --cores N" "[build] [--max-jobs] [1] [--cores] [" "$(cat "$NIX_STUB_LOG")"
: >"$NIX_STUB_LOG"
RQ='' "$TREE/scripts/runquota-bridge.sh" run -- nom build -L .#x >/dev/null
assert_eq "with RQ= nom stays nom" "nom W=unset [build] [-L] [.#x]" "$(cat "$NIX_STUB_LOG")"

echo
echo "test_runquota_bridge: $PASS passed, $FAILED failed"
[ "$FAILED" = 0 ]
