#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# Pinned, in-image dependency cache (Dockerfile; SPEC 6.2 item 19). Nothing is fetched here.
DEPS=/opt/toolchains/deps
export BOLOS_SDK="$DEPS/ledger-secure-sdk-fc9c283a1b1411d8b96c27e789939ce8cda0f066/src"
export LEDGER_FUZZ_ABSOLUTION_LOCAL_DIR="$DEPS/absolution-v1.1.2"
PLUGIN_SDK="$DEPS/ethereum-plugin-sdk-fe7d8b05de96bf719eb16ea381f841ff0d95ac56/src"
UNITY="$DEPS/unity-b6763fbd9cedfacaa89e2ad9fd00d615a234e355/src"
CMOCK="$DEPS/cmock-6ea503340b1d3fdc0f2bcaf69273ba0160ec83af/src"

# ethereum-plugin-sdk is a git submodule; a checkout without --recurse-submodules leaves it empty.
# Fill it from the pinned copy (same commit as the gitlink); keep an existing populated one.
if [ ! -d "$SRC/ethereum-plugin-sdk/src" ]; then
  mkdir -p "$SRC/ethereum-plugin-sdk"
  cp -r "$PLUGIN_SDK/." "$SRC/ethereum-plugin-sdk/"
fi

# 1) Fuzz build: upstream's own tests/fuzzing tree (Ledger SDK fuzzing framework + Absolution),
#    instrumented with the base sanitizers. The framework reads the sanitizer set from CFLAGS
#    (the base exports LIB_FUZZING_ENGINE) and generates one libFuzzer binary per target.
FB="$SRC/tests/fuzzing/build"
mkdir -p "$FB"
# LeakSanitizer off for every fuzz and -standalone binary (SPEC 6.2 item 15); linked via the exe linker flags.
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/lsan_off.cc" -o "$FB/lsan_off.o"
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/standalone_stub.c" -o "$FB/standalone_stub.o"
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$FB/standalone_main.o"
# UBSan relaxed for two checks that fire on every input from the framework's own plumbing, never from app
# logic (everything else stays halting): `alignment` (Absolution maps app globals into one state blob, so
# packed globals/list nodes are reported as misaligned) and `pointer-overflow` (NULL + 0 in buffer code).
RELAX="-fno-sanitize=alignment,pointer-overflow"
CFLAGS="$SANITIZER_FLAGS $RELAX -fsanitize=fuzzer-no-link $DEBUG_FLAGS" cmake -S "$SRC/tests/fuzzing" -B "$FB" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS_RELEASE="-O1" \
    -DCMAKE_EXE_LINKER_FLAGS="$FB/lsan_off.o" \
    -DBOLOS_SDK="$BOLOS_SDK" -DTARGET=flex -DAPP_BUILD_PATH="$SRC" \
    -DFUZZ_ENABLE_SOURCE_COVERAGE=OFF
INV="$SRC/tests/fuzzing/invariants"
for t in fuzz_app fuzz_app_clone fuzz_plugin fuzz_parser; do
  # Absolution derives each target's state model on the first build; the SDK's own flow (cfl-build.sh)
  # then folds the app's zero-symbols / domain-overrides into it with invariant.py and rebuilds, so the
  # fuzzer stops choosing pointer-valued globals (list heads, allocator state) that no run could have.
  cmake --build "$FB" --target "$t" -j"$MAYHEM_JOBS"
  # the model file each target was declared with in tests/fuzzing/CMakeLists.txt (fuzz_app uses fuzz_globals.zon)
  zon="$INV/$t.zon"; [ -f "$zon" ] || zon="$INV/fuzz_globals.zon"
  python3 "$BOLOS_SDK/fuzzing/scripts/invariant.py" "$FB/_absolution/$t/fuzzer.c.zon" "$zon" \
      --framework-zeros "$BOLOS_SDK/fuzzing/invariants/sdk-zero-symbols.txt" \
      --app-zeros "$INV/zero-symbols.txt" --domain-overrides "$INV/domain-overrides.txt"
  cmake --build "$FB" --target "$t" -j"$MAYHEM_JOBS"
  cp "$FB/$t" "$SRC/$t"
  # 2) Standalone reproducer: the same link line with the libFuzzer runtime swapped for the run-once driver.
  link=$(cd "$FB" && ninja -t commands "$t" | tail -1 | sed 's/^: && //; s/ && :$//')
  link=$(printf '%s' "$link" | sed "s/-fsanitize=fuzzer,/-fsanitize=/; s/ -fsanitize=fuzzer / /; s# -o $t # -o $SRC/$t-standalone $FB/standalone_main.o $FB/standalone_stub.o #")
  (cd "$FB" && eval "$link")
done

# 3) Unit tests (cmocka-style Unity/CMock suite upstream runs in CI), NORMAL flags, no sanitizers.
env -u CFLAGS -u CXXFLAGS BOLOS_SDK="$BOLOS_SDK" cmake -S "$SRC/tests/unit" -B "$SRC/tests/unit/build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Debug -DLEDGER_UT_SANITIZERS=OFF \
    -DFETCHCONTENT_FULLY_DISCONNECTED=ON \
    -DFETCHCONTENT_SOURCE_DIR_UNITY="$UNITY" -DFETCHCONTENT_SOURCE_DIR_CMOCK="$CMOCK" \
    -DCMAKE_C_FLAGS="$COVERAGE_FLAGS"
env -u CFLAGS -u CXXFLAGS BOLOS_SDK="$BOLOS_SDK" cmake --build "$SRC/tests/unit/build" -j"$MAYHEM_JOBS"
