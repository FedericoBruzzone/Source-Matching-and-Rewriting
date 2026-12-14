#!/usr/bin/env bash
set -euo pipefail

# Usage: ./benchmark_darknet.sh [path/to/gemm.pat]
#
# Configurable environment variables:
#   CC_WITHOUT_PAT            Compiler for WITHOUT_PAT (default: clang)
#   CC_WITH_PAT               Compiler for WITH_PAT (default: $SMR_CC or smr-cc)
#   FLAGS_WITHOUT_PAT         Makefile OPTS flags for WITHOUT_PAT (default: -O3)
#   FLAGS_WITH_PAT            Makefile OPTS flags for WITH_PAT (default: -O3)
#   SMR_CC_FLAGS_WITHOUT_PAT  SMR_CC_FLAGS for WITHOUT_PAT (default: "")
#   SMR_CC_FLAGS_WITH_PAT     SMR_CC_FLAGS for WITH_PAT (default: "")
#   NUM_RUNS                  Detection runs per phase (default: 10)
#   PERF_EVENTS               perf stat events for memory metrics

CC_WITHOUT_PAT="${CC_WITHOUT_PAT:-clang}"
CC_WITH_PAT="${CC_WITH_PAT:-${SMR_CC:-smr-cc}}"

# Use ${VAR-default} (without colon) so explicitly empty values are preserved.
FLAGS_WITHOUT_PAT="${FLAGS_WITHOUT_PAT--O3}"
FLAGS_WITH_PAT="${FLAGS_WITH_PAT--O3}"
SMR_CC_FLAGS_WITHOUT_PAT="${SMR_CC_FLAGS_WITHOUT_PAT-}"
SMR_CC_FLAGS_WITH_PAT="${SMR_CC_FLAGS_WITH_PAT-}"

PAT_FILE="${1:-${PAT_FILE:-./gemm.pat}}"
NUM_RUNS="${NUM_RUNS:-10}"
PERF_EVENTS="${PERF_EVENTS:-page-faults,minor-faults,major-faults,cache-references,cache-misses}"

ROOT_DIR="$(pwd)"
REPO_URL="https://github.com/pjreddie/darknet.git"
WEIGHTS_URL="https://data.pjreddie.com/files/yolov3.weights"

resolve_cmd() {
  local cmd="$1"
  if [[ "$cmd" == */* ]]; then
    realpath "$cmd"
  else
    command -v "$cmd"
  fi
}

if ! command -v "$CC_WITHOUT_PAT" >/dev/null 2>&1; then
  echo "Error: WITHOUT_PAT compiler '$CC_WITHOUT_PAT' not found." >&2
  exit 1
fi

if ! command -v "$CC_WITH_PAT" >/dev/null 2>&1; then
  echo "Error: WITH_PAT compiler '$CC_WITH_PAT' not found." >&2
  exit 1
fi

if ! command -v perf >/dev/null 2>&1; then
  echo "Error: 'perf' not found in PATH." >&2
  exit 1
fi

if [ ! -f "$PAT_FILE" ]; then
  echo "Error: pattern file not found at '$PAT_FILE'." >&2
  exit 1
fi

# Resolve absolute paths before changing directories
CC_WITHOUT_PAT="$(resolve_cmd "$CC_WITHOUT_PAT")"
CC_WITH_PAT="$(resolve_cmd "$CC_WITH_PAT")"
PAT_FILE="$(realpath "$PAT_FILE")"

TMP_DIR="$(mktemp -d)"
CLONE_DIR="$TMP_DIR/darknet"

cleanup() {
  local exit_code=$?
  cd "$ROOT_DIR" 2>/dev/null || true
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    echo ""
    echo ">>> Cleaning up cloned Darknet repository and temporary files..."
    rm -rf "$TMP_DIR"
  fi
  exit "$exit_code"
}
trap cleanup EXIT

echo "=== Starting Darknet Benchmark ==="
echo "Date                     : $(LC_ALL=C date)"
echo "WITHOUT_PAT CC           : $CC_WITHOUT_PAT"
echo "WITHOUT_PAT FLAGS        : ${FLAGS_WITHOUT_PAT:-<none>}"
echo "WITH_PAT CC              : $CC_WITH_PAT"
echo "WITH_PAT FLAGS           : ${FLAGS_WITH_PAT:-<none>}"
echo "WITH_PAT SMR_CC_FLAGS    : ${SMR_CC_FLAGS_WITH_PAT:-<none>}"
echo "Pattern File             : $PAT_FILE"
echo "Runs / Phase             : $NUM_RUNS"
echo "Perf Events              : $PERF_EVENTS"
echo "Workspace                : $CLONE_DIR"
echo ""

# 1. Clone repository into temporary workspace
echo ">>> Cloning Darknet repository..."
git clone "$REPO_URL" "$CLONE_DIR"

cd "$CLONE_DIR"

# 2. Remove hardcoded -Ofast from Makefile so OPTS controls flags cleanly
echo ">>> Patching Makefile (removing hardcoded -Ofast)..."
sed -i 's/-Ofast//g' Makefile

# 3. Download YOLOv3 weights
echo ">>> Downloading yolov3.weights..."
wget -O yolov3.weights "$WEIGHTS_URL"

extract_pred_time() {
  LC_ALL=C awk '/Predicted in/ {
    for (i = 1; i <= NF; i++) {
      if ($i == "in" && (i + 1) <= NF) {
        print $(i + 1)
        exit
      }
    }
  }' "$1"
}

extract_perf_event() {
  local file="$1"
  local target="$2"
  LC_ALL=C awk -F',' -v target="$target" '
    {
      val = $1
      ev = $3
      gsub(/^[ \t]+|[ \t]+$/, "", val)
      gsub(/^[ \t]+|[ \t]+$/, "", ev)
      sub(/:.*$/, "", ev)
      sub(/^[^\/]+\//, "", ev)
      sub(/\/$/, "", ev)
      if (ev == target && val ~ /^[0-9]+(\.[0-9]+)?$/) {
        sum += val
        found = 1
      }
    }
    END {
      if (found) printf "%.0f", sum
      else print "N/A"
    }
  ' "$file"
}

summarize_cc_log() {
  LC_ALL=C awk '
    /^OK / {
      ok++
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^rewrites=/) {
          split($i, a, "=")
          rewrites += a[2]
        }
      }
    }
    /^SKIP / { skip++ }
    /^FALLBACK / { fb++ }
    END {
      printf "    Translation units: %d compiled via SMR (%d rewrites), %d skipped, %d fallbacks\n", ok + 0, rewrites + 0, skip + 0, fb + 0
    }
  ' "$1"
}

format_diff() {
  # Args: base opt unit decimals
  LC_ALL=C awk -v base="$1" -v opt="$2" -v unit="$3" -v dec="${4:-2}" 'BEGIN {
    if (base == "N/A" || opt == "N/A" || base == "" || opt == "") {
      print "N/A"
      exit
    }
    diff = opt - base
    fmt = "%+." dec "f %s"
    if (base != 0) {
      pct = (diff / base) * 100.0
      printf fmt " (%+.2f%%)", diff, unit, pct
    } else {
      printf fmt " (N/A%%)", diff, unit
    }
  }'
}

format_bytes() {
  LC_ALL=C awk -v b="$1" 'BEGIN {
    printf "%d bytes (%.2f KiB)", b, b / 1024.0
  }'
}

run_experiment() {
  local label="$1"
  local cc="$2"
  local flags="$3"
  local smr_cc_flags="$4"
  local pats="$5"
  local cc_log="$TMP_DIR/cc_${label}.log"
  local build_out="$TMP_DIR/build_${label}.log"
  local run_out="$TMP_DIR/run_${label}.log"
  local perf_out="$TMP_DIR/perf_${label}.csv"

  : > "$cc_log"

  echo ""
  echo "=========================================="
  echo ">>> Phase: $label"
  echo "    CC=$cc | OPTS='${flags}' | SMR_CC_FLAGS='${smr_cc_flags}' | SMR_PATS='${pats}'"
  echo "=========================================="

  echo ">>> Building Darknet ($label)..."
  if ! make clean >"$build_out" 2>&1; then
    echo "Error: 'make clean' failed ($label):" >&2
    cat "$build_out" >&2
    exit 1
  fi

  local build_start build_end build_time bin_size
  build_start=$(LC_ALL=C date +%s.%N)
  if ! SMR_PATS="$pats" SMR_CC_FLAGS="$smr_cc_flags" SMR_CC_LOG="$cc_log" \
    make -j"$(nproc)" CC="$cc" CPP="$cc" OPTS="$flags" >"$build_out" 2>&1; then
    echo "Error: Darknet build failed ($label):" >&2
    cat "$build_out" >&2
    if [ -s "$cc_log" ]; then
      echo "--- Translation Unit Log ($label) ---" >&2
      cat "$cc_log" >&2
    fi
    exit 1
  fi
  build_end=$(LC_ALL=C date +%s.%N)

  build_time=$(LC_ALL=C awk -v s="$build_start" -v e="$build_end" 'BEGIN { printf "%.6f", e - s }')
  bin_size=$(stat -c%s ./darknet)

  if [ -s "$cc_log" ]; then
    summarize_cc_log "$cc_log"
  fi
  echo "    Compilation time : ${build_time} s"
  echo "    Binary size      : $(format_bytes "$bin_size")"

  echo ">>> Running detection $NUM_RUNS times with perf ($label)..."
  local sum_pred="0"
  local sum_wall="0"
  local sum_pf="0" cnt_pf=0
  local sum_minf="0" cnt_minf=0
  local sum_majf="0" cnt_majf=0
  local sum_cref="0" cnt_cref=0
  local sum_cmiss="0" cnt_cmiss=0
  local run start_t end_t wall_t pred_t pf minf majf cref cmiss
  local avg_pred avg_wall avg_pf avg_minf avg_majf avg_cref avg_cmiss

  for run in $(seq 1 "$NUM_RUNS"); do
    start_t=$(LC_ALL=C date +%s.%N)
    if ! LC_ALL=C perf stat -x, -o "$perf_out" -e "$PERF_EVENTS" -- \
      ./darknet detect cfg/yolov3.cfg yolov3.weights data/dog.jpg >"$run_out" 2>&1; then
      echo "Error: Darknet execution (or perf) failed ($label, run $run/$NUM_RUNS):" >&2
      cat "$run_out" >&2
      if [ -s "$perf_out" ]; then
        echo "--- perf output ---" >&2
        cat "$perf_out" >&2
      fi
      exit 1
    fi
    end_t=$(LC_ALL=C date +%s.%N)

    wall_t=$(LC_ALL=C awk -v s="$start_t" -v e="$end_t" 'BEGIN { printf "%.6f", e - s }')
    pred_t=$(extract_pred_time "$run_out")

    if [ -z "$pred_t" ]; then
      echo "Error: Could not parse prediction time from Darknet output ($label, run $run/$NUM_RUNS):" >&2
      cat "$run_out" >&2
      exit 1
    fi

    pf=$(extract_perf_event "$perf_out" "page-faults")
    minf=$(extract_perf_event "$perf_out" "minor-faults")
    majf=$(extract_perf_event "$perf_out" "major-faults")
    cref=$(extract_perf_event "$perf_out" "cache-references")
    cmiss=$(extract_perf_event "$perf_out" "cache-misses")

    echo "    Run ${run}/${NUM_RUNS}: prediction=${pred_t} s, wall-clock=${wall_t} s, page-faults=${pf}, cache-misses=${cmiss}"

    sum_pred=$(LC_ALL=C awk -v a="$sum_pred" -v b="$pred_t" 'BEGIN { printf "%.9f", a + b }')
    sum_wall=$(LC_ALL=C awk -v a="$sum_wall" -v b="$wall_t" 'BEGIN { printf "%.9f", a + b }')

    if [ "$pf" != "N/A" ]; then
      sum_pf=$(LC_ALL=C awk -v a="$sum_pf" -v b="$pf" 'BEGIN { printf "%.0f", a + b }')
      cnt_pf=$((cnt_pf + 1))
    fi
    if [ "$minf" != "N/A" ]; then
      sum_minf=$(LC_ALL=C awk -v a="$sum_minf" -v b="$minf" 'BEGIN { printf "%.0f", a + b }')
      cnt_minf=$((cnt_minf + 1))
    fi
    if [ "$majf" != "N/A" ]; then
      sum_majf=$(LC_ALL=C awk -v a="$sum_majf" -v b="$majf" 'BEGIN { printf "%.0f", a + b }')
      cnt_majf=$((cnt_majf + 1))
    fi
    if [ "$cref" != "N/A" ]; then
      sum_cref=$(LC_ALL=C awk -v a="$sum_cref" -v b="$cref" 'BEGIN { printf "%.0f", a + b }')
      cnt_cref=$((cnt_cref + 1))
    fi
    if [ "$cmiss" != "N/A" ]; then
      sum_cmiss=$(LC_ALL=C awk -v a="$sum_cmiss" -v b="$cmiss" 'BEGIN { printf "%.0f", a + b }')
      cnt_cmiss=$((cnt_cmiss + 1))
    fi
  done

  avg_pred=$(LC_ALL=C awk -v s="$sum_pred" -v n="$NUM_RUNS" 'BEGIN { printf "%.6f", s / n }')
  avg_wall=$(LC_ALL=C awk -v s="$sum_wall" -v n="$NUM_RUNS" 'BEGIN { printf "%.6f", s / n }')
  avg_pf=$([ "$cnt_pf" -gt 0 ] && LC_ALL=C awk -v s="$sum_pf" -v n="$cnt_pf" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_minf=$([ "$cnt_minf" -gt 0 ] && LC_ALL=C awk -v s="$sum_minf" -v n="$cnt_minf" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_majf=$([ "$cnt_majf" -gt 0 ] && LC_ALL=C awk -v s="$sum_majf" -v n="$cnt_majf" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_cref=$([ "$cnt_cref" -gt 0 ] && LC_ALL=C awk -v s="$sum_cref" -v n="$cnt_cref" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_cmiss=$([ "$cnt_cmiss" -gt 0 ] && LC_ALL=C awk -v s="$sum_cmiss" -v n="$cnt_cmiss" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")

  echo "    Average (${NUM_RUNS} runs): prediction=${avg_pred} s, wall-clock=${avg_wall} s, page-faults=${avg_pf}, cache-misses=${avg_cmiss}"

  eval "BUILD_TIME_${label}='$build_time'"
  eval "BIN_SIZE_${label}='$bin_size'"
  eval "AVG_WALL_${label}='$avg_wall'"
  eval "AVG_PRED_${label}='$avg_pred'"
  eval "AVG_PF_${label}='$avg_pf'"
  eval "AVG_MINF_${label}='$avg_minf'"
  eval "AVG_MAJF_${label}='$avg_majf'"
  eval "AVG_CREF_${label}='$avg_cref'"
  eval "AVG_CMISS_${label}='$avg_cmiss'"
}

# 4. Build and run WITHOUT pat.pat (baseline: base clang with -O3 by default)
run_experiment "WITHOUT_PAT" "$CC_WITHOUT_PAT" "$FLAGS_WITHOUT_PAT" "$SMR_CC_FLAGS_WITHOUT_PAT" ""

# 5. Build and run WITH pat.pat (smr-cc without -O3 by default)
run_experiment "WITH_PAT" "$CC_WITH_PAT" "$FLAGS_WITH_PAT" "$SMR_CC_FLAGS_WITH_PAT" "$PAT_FILE"

# 6. Compute speedups and differences (WITH_PAT - WITHOUT_PAT)
SPEEDUP_PRED=$(LC_ALL=C awk -v base="$AVG_PRED_WITHOUT_PAT" -v opt="$AVG_PRED_WITH_PAT" 'BEGIN {
  if (opt > 0) printf "%.4fx", base / opt; else print "N/A"
}')
SPEEDUP_WALL=$(LC_ALL=C awk -v base="$AVG_WALL_WITHOUT_PAT" -v opt="$AVG_WALL_WITH_PAT" 'BEGIN {
  if (opt > 0) printf "%.4fx", base / opt; else print "N/A"
}')

DIFF_BUILD_TIME=$(format_diff "$BUILD_TIME_WITHOUT_PAT" "$BUILD_TIME_WITH_PAT" "s" 6)
DIFF_BIN_SIZE=$(format_diff "$BIN_SIZE_WITHOUT_PAT" "$BIN_SIZE_WITH_PAT" "bytes" 0)
DIFF_PRED=$(format_diff "$AVG_PRED_WITHOUT_PAT" "$AVG_PRED_WITH_PAT" "s" 6)
DIFF_WALL=$(format_diff "$AVG_WALL_WITHOUT_PAT" "$AVG_WALL_WITH_PAT" "s" 6)
DIFF_PF=$(format_diff "$AVG_PF_WITHOUT_PAT" "$AVG_PF_WITH_PAT" "faults" 1)
DIFF_MINF=$(format_diff "$AVG_MINF_WITHOUT_PAT" "$AVG_MINF_WITH_PAT" "faults" 1)
DIFF_MAJF=$(format_diff "$AVG_MAJF_WITHOUT_PAT" "$AVG_MAJF_WITH_PAT" "faults" 1)
DIFF_CREF=$(format_diff "$AVG_CREF_WITHOUT_PAT" "$AVG_CREF_WITH_PAT" "refs" 1)
DIFF_CMISS=$(format_diff "$AVG_CMISS_WITHOUT_PAT" "$AVG_CMISS_WITH_PAT" "misses" 1)

echo ""
echo "=========================================="
echo "=== RESULTS & DIFFERENCES (AVG OF ${NUM_RUNS} RUNS) ==="
echo "=========================================="
echo "WITHOUT_PAT : CC=${CC_WITHOUT_PAT} | OPTS='${FLAGS_WITHOUT_PAT}'"
echo "WITH_PAT    : CC=${CC_WITH_PAT} | OPTS='${FLAGS_WITH_PAT}' | SMR_CC_FLAGS='${SMR_CC_FLAGS_WITH_PAT}'"
echo "------------------------------------------"
echo "Compilation time WITHOUT pat.pat              : ${BUILD_TIME_WITHOUT_PAT} s"
echo "Compilation time WITH pat.pat                 : ${BUILD_TIME_WITH_PAT} s"
echo "Difference (WITH - WITHOUT)                   : ${DIFF_BUILD_TIME}"
echo "------------------------------------------"
echo "Binary size WITHOUT pat.pat                   : $(format_bytes "$BIN_SIZE_WITHOUT_PAT")"
echo "Binary size WITH pat.pat                      : $(format_bytes "$BIN_SIZE_WITH_PAT")"
echo "Difference (WITH - WITHOUT)                   : ${DIFF_BIN_SIZE}"
echo "------------------------------------------"
echo "Avg prediction time (Darknet) WITHOUT pat.pat : ${AVG_PRED_WITHOUT_PAT} s"
echo "Avg prediction time (Darknet) WITH pat.pat    : ${AVG_PRED_WITH_PAT} s"
echo "Difference (WITH - WITHOUT)                   : ${DIFF_PRED}"
echo "Speedup (avg prediction)                      : ${SPEEDUP_PRED}"
echo "------------------------------------------"
echo "Avg wall-clock time WITHOUT pat.pat           : ${AVG_WALL_WITHOUT_PAT} s"
echo "Avg wall-clock time WITH pat.pat              : ${AVG_WALL_WITH_PAT} s"
echo "Difference (WITH - WITHOUT)                   : ${DIFF_WALL}"
echo "Speedup (avg wall-clock)                      : ${SPEEDUP_WALL}"
echo "------------------------------------------"
echo "Memory usage via perf (avg over ${NUM_RUNS} runs):"
echo "  page-faults      WITHOUT / WITH / diff      : ${AVG_PF_WITHOUT_PAT} / ${AVG_PF_WITH_PAT} / ${DIFF_PF}"
echo "  minor-faults     WITHOUT / WITH / diff      : ${AVG_MINF_WITHOUT_PAT} / ${AVG_MINF_WITH_PAT} / ${DIFF_MINF}"
echo "  major-faults     WITHOUT / WITH / diff      : ${AVG_MAJF_WITHOUT_PAT} / ${AVG_MAJF_WITH_PAT} / ${DIFF_MAJF}"
echo "  cache-references WITHOUT / WITH / diff      : ${AVG_CREF_WITHOUT_PAT} / ${AVG_CREF_WITH_PAT} / ${DIFF_CREF}"
echo "  cache-misses     WITHOUT / WITH / diff      : ${AVG_CMISS_WITHOUT_PAT} / ${AVG_CMISS_WITH_PAT} / ${DIFF_CMISS}"
echo "=========================================="