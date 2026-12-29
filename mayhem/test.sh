#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# RUN the Unity/CMock unit suite that mayhem/build.sh built (tests/unit/build). ctest passes a test on
# exit status alone, so a binary neutered to exit(0) would still "pass": count from the Unity summary
# line each test prints ("<N> Tests <F> Failures <I> Ignored") instead, and treat a test that prints
# no summary as failed.
B="$SRC/tests/unit/build"
[ -f "$B/CTestTestfile.cmake" ] || { echo "unit tests not built ($B): build.sh bug" >&2; emit_ctrf "unity" 0 1 0; exit 1; }
nctest=$(cd "$B" && ctest -N | sed -n 's/^Total Tests: *//p')
log=$(mktemp)
(cd "$B" && ctest -V -j"$MAYHEM_JOBS" --timeout 120) > "$log" 2>&1 || true
total=0; failures=0; ignored=0; nsum=0
while read -r n f i; do
  total=$((total + n)); failures=$((failures + f)); ignored=$((ignored + i)); nsum=$((nsum + 1))
done < <(sed -n 's/^[0-9]*: \([0-9][0-9]*\) Tests \([0-9][0-9]*\) Failures \([0-9][0-9]*\) Ignored.*/\1 \2 \3/p' "$log")
missing=$(( nctest - nsum )); [ "$missing" -lt 0 ] && missing=0
# a ctest entry that printed no Unity summary did not run its assertions: one failure each
failures=$(( failures + missing ))
passed=$(( total - failures - ignored + missing )); [ "$passed" -lt 0 ] && passed=0
echo "ctest entries=$nctest unity summaries=$nsum tests=$total failures=$failures ignored=$ignored"
[ "$nctest" -gt 0 ] && [ "$total" -gt 0 ] || { emit_ctrf "unity" 0 1 0; exit 1; }
emit_ctrf "unity" "$passed" "$failures" "$ignored"
