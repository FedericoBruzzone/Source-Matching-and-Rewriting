#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# karpathy/llama2.c Benchmark Script (SMR / ClangIR Evaluation)
#
# Purpose:
#   Automates cloning karpathy/llama2.c, fetching a TinyStories checkpoint, and
#   benchmarking LLaMA-2 C inference ('run.c') under two configurable phases:
#     1. WITHOUT_PAT (default): base clang with -O3 (outside smr-cc).
#     2. WITH_PAT    (default): smr-cc without -O3 (FLAGS="" and SMR_CC_FLAGS="").
#   Reports compilation time, binary size, throughput (tok/s), wall-clock time,
#   and memory usage differences (via perf).
#
# Usage:
#   ./benchmark_llama2.sh [path/to/pat.pat_or_directory]
#
# Optional Environment Variables:
#   CC_WITHOUT_PAT            - Compiler for WITHOUT_PAT (default: clang)
#   CC_WITH_PAT               - Compiler for WITH_PAT (default: $SMR_CC or smr-cc)
#   FLAGS_WITHOUT_PAT         - Compiler flags for WITHOUT_PAT (default: -O3)
#   FLAGS_WITH_PAT            - Compiler flags for WITH_PAT (default: "")
#   SMR_CC_FLAGS_WITHOUT_PAT  - SMR_CC_FLAGS for WITHOUT_PAT (default: "")
#   SMR_CC_FLAGS_WITH_PAT     - SMR_CC_FLAGS for WITH_PAT (default: "")
#   EXTRA_LDFLAGS             - Extra linker flags (default: "")
#   PAT_FILE                  - Fallback path to .pat file or directory (default: ./pat.pat)
#   MODEL_FILE                - Path to checkpoint .bin (default: <script_dir>/stories15M.bin)
#   MODEL_URL                 - Download URL if MODEL_FILE does not exist yet
#   STEPS                     - Tokens to generate per run (default: 256)
#   PROMPT                    - Input prompt string (default: "Once upon a time")
#   TEMP                      - Sampling temperature; 0.0 = deterministic greedy (default: 0.0)
#   SEED                      - RNG seed (default: 42)
#   NUM_RUNS                  - Number of benchmark iterations per phase (default: 10)
#   PERF_EVENTS               - perf stat events for memory metrics
# ==============================================================================

# ------------------------------------------------------------------------------
# 1. Configuration & Prerequisite Validation
# ------------------------------------------------------------------------------
CC_WITHOUT_PAT="${CC_WITHOUT_PAT:-clang}"
CC_WITH_PAT="${CC_WITH_PAT:-${SMR_CC:-smr-cc}}"

# Use ${VAR-default} (without colon) so explicitly empty values are preserved.
FLAGS_WITHOUT_PAT="${FLAGS_WITHOUT_PAT--O3}"
FLAGS_WITH_PAT="${FLAGS_WITH_PAT-}"
SMR_CC_FLAGS_WITHOUT_PAT="${SMR_CC_FLAGS_WITHOUT_PAT-}"
SMR_CC_FLAGS_WITH_PAT="${SMR_CC_FLAGS_WITH_PAT-}"
EXTRA_LDFLAGS="${EXTRA_LDFLAGS-}"

PAT_INPUT="${1:-${PAT_FILE:-./pat.pat}}"
NUM_RUNS="${NUM_RUNS:-10}"
STEPS="${STEPS:-256}"
PROMPT="${PROMPT:-Once upon a time}"
TEMP="${TEMP:-0.0}"
SEED="${SEED:-42}"
PERF_EVENTS="${PERF_EVENTS:-page-faults,minor-faults,major-faults,cache-references,cache-misses}"

ROOT_DIR="$(pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODEL_FILE="${MODEL_FILE:-$SCRIPT_DIR/stories15M.bin}"
MODEL_URL="${MODEL_URL:-https://huggingface.co/karpathy/tinyllamas/resolve/main/stories15M.bin}"
REPO_URL="https://github.com/karpathy/llama2.c.git"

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

if [ ! -e "$PAT_INPUT" ]; then
  echo "Error: pattern path not found at '$PAT_INPUT'." >&2
  exit 1
fi

# Resolve absolute paths before changing directories
CC_WITHOUT_PAT="$(resolve_cmd "$CC_WITHOUT_PAT")"
CC_WITH_PAT="$(resolve_cmd "$CC_WITH_PAT")"
PAT_INPUT="$(realpath "$PAT_INPUT")"
if [[ "$MODEL_FILE" != /* ]]; then
  MODEL_FILE="$ROOT_DIR/$MODEL_FILE"
fi
TMP_MODEL_FILE="${MODEL_FILE}.tmp.$$.bin"

# ------------------------------------------------------------------------------
# 2. Isolated Workspace & Automatic Cleanup
# ------------------------------------------------------------------------------
TMP_DIR="$(mktemp -d)"
CLONE_DIR="$TMP_DIR/llama2.c"

cleanup() {
  local exit_code=$?
  cd "$ROOT_DIR" 2>/dev/null || true
  if [ -n "${TMP_MODEL_FILE:-}" ] && [ -f "$TMP_MODEL_FILE" ]; then
    rm -f "$TMP_MODEL_FILE"
  fi
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    echo ""
    echo ">>> Cleaning up cloned llama2.c repository and temporary files..."
    rm -rf "$TMP_DIR"
  fi
  exit "$exit_code"
}
trap cleanup EXIT

# ------------------------------------------------------------------------------
# 3. Helper Functions (Patterns, Model Weights, BLAS, perf & Formatting)
# ------------------------------------------------------------------------------

resolve_pat_file() {
  local target="$1"
  local out_pat="$TMP_DIR/combined_patterns.pat"

  if [ -f "$target" ]; then
    echo "$target"
    return 0
  fi

  if [ -d "$target" ]; then
    local pat_list=()
    while IFS= read -r -d '' f; do
      pat_list+=("$f")
    done < <(find "$target" -type f -name '*.pat' -print0 | sort -z)

    if [ "${#pat_list[@]}" -eq 0 ]; then
      echo "Error: no .pat files found in directory '$target'." >&2
      exit 1
    fi

    : > "$out_pat"
    local pf
    for pf in "${pat_list[@]}"; do
      printf '/* === %s === */\n' "$(basename "$pf")" >> "$out_pat"
      cat "$pf" >> "$out_pat"
      printf '\n\n' >> "$out_pat"
    done
    echo "$out_pat"
    return 0
  fi

  echo "Error: invalid pattern path '$target'." >&2
  exit 1
}

prepare_model_file() {
  if [ -s "$MODEL_FILE" ]; then
    echo ">>> Reusing existing model checkpoint: $MODEL_FILE"
    return 0
  fi

  mkdir -p "$(dirname "$MODEL_FILE")"
  echo ">>> Downloading model checkpoint from $MODEL_URL..."
  if command -v wget >/dev/null 2>&1; then
    if ! wget -O "$TMP_MODEL_FILE" "$MODEL_URL"; then
      echo "Error: failed to download model from '$MODEL_URL'." >&2
      exit 1
    fi
  elif command -v curl >/dev/null 2>&1; then
    if ! curl -fL "$MODEL_URL" -o "$TMP_MODEL_FILE"; then
      echo "Error: failed to download model from '$MODEL_URL'." >&2
      exit 1
    fi
  else
    echo "Error: neither 'wget' nor 'curl' is available to download the model." >&2
    exit 1
  fi

  if [ ! -s "$TMP_MODEL_FILE" ]; then
    echo "Error: downloaded model file is empty." >&2
    exit 1
  fi

  mv -f "$TMP_MODEL_FILE" "$MODEL_FILE"
}

# Probes linker flags for OpenBLAS / CBLAS / BLAS so rewritten BLAS calls
# (e.g., cblas_sgemv / cblas_sdot) resolve cleanly during linking.
detect_blas_libs() {
  local probe_c="$TMP_DIR/blas_probe.c"
  local probe_bin="$TMP_DIR/blas_probe"
  echo "int main(void) { return 0; }" > "$probe_c"
  local lib
  for lib in "-lopenblas" "-lcblas -lblas" "-lblas"; do
    if "$CC_WITHOUT_PAT" "$probe_c" $lib -o "$probe_bin" >/dev/null 2>&1; then
      echo "$lib"
      return 0
    fi
  done
  echo ""
}

# Appends common OpenBLAS/local header directories to CPATH so smr-cc can
# locate <cblas.h> if patterns introduce CBLAS calls.
setup_cpath() {
  local extra=""
  local d
  for d in "/usr/include/openblas" "/usr/local/include"; do
    if [ -d "$d" ]; then
      extra="${extra:+${extra}:}${d}"
    fi
  done
  if [ -n "$extra" ]; then
    export CPATH="${extra}${CPATH:+:${CPATH}}"
  fi
}

extract_tok_per_sec() {
  LC_ALL=C awk '/achieved tok\/s:/ {
    for (i = 1; i <= NF; i++) {
      if ($i ~ /tok\/s:/ && (i + 1) <= NF) {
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
      printf "    Translation unit log: %d compiled via SMR (%d rewrites), %d skipped, %d fallbacks\n", ok + 0, rewrites + 0, skip + 0, fb + 0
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

PAT_FILE="$(resolve_pat_file "$PAT_INPUT")"
setup_cpath
EXTRA_BLAS_LIBS="$(detect_blas_libs)"

echo "=== Starting karpathy/llama2.c Benchmark ==="
echo "Date                     : $(LC_ALL=C date)"
echo "WITHOUT_PAT CC           : $CC_WITHOUT_PAT"
echo "WITHOUT_PAT FLAGS        : ${FLAGS_WITHOUT_PAT:-<none>}"
echo "WITHOUT_PAT SMR_CC_FLAGS : ${SMR_CC_FLAGS_WITHOUT_PAT:-<none>}"
echo "WITH_PAT CC              : $CC_WITH_PAT"
echo "WITH_PAT FLAGS           : ${FLAGS_WITH_PAT:-<none>}"
echo "WITH_PAT SMR_CC_FLAGS    : ${SMR_CC_FLAGS_WITH_PAT:-<none>}"
echo "Detected BLAS libs       : ${EXTRA_BLAS_LIBS:-<none>}"
echo "Pattern File             : $PAT_FILE"
echo "Model File               : $MODEL_FILE"
echo "Generation Params        : steps=$STEPS, temp=$TEMP, seed=$SEED, prompt='$PROMPT'"
echo "Runs / Phase             : $NUM_RUNS"
echo "Perf Events              : $PERF_EVENTS"
echo "Workspace                : $CLONE_DIR"
echo ""

# ------------------------------------------------------------------------------
# 4. Clone Repository & Ensure Model Weights
# ------------------------------------------------------------------------------
echo ">>> Cloning karpathy/llama2.c repository..."
git clone --depth 1 "$REPO_URL" "$CLONE_DIR" >/dev/null 2>&1

cd "$CLONE_DIR"
prepare_model_file

# ------------------------------------------------------------------------------
# 5. Experiment Runner (Compile -> Link -> Benchmark with perf)
# ------------------------------------------------------------------------------
run_experiment() {
  local label="$1"
  local cc="$2"
  local flags_str="$3"
  local smr_cc_flags="$4"
  local pats="$5"
  local cc_log="$TMP_DIR/cc_${label}.log"
  local build_out="$TMP_DIR/build_${label}.log"
  local run_out="$TMP_DIR/run_${label}.log"
  local perf_out="$TMP_DIR/perf_${label}.csv"

  : > "$cc_log"

  local use_smr_mode=0
  if [[ "$(basename "$cc")" == *smr* ]] || [ -n "$pats" ]; then
    use_smr_mode=1
  fi

  local cflags=()
  if [ -n "$flags_str" ]; then
    read -r -a cflags <<< "$flags_str"
  fi

  local ldflags=("-lm")
  if [ -n "$EXTRA_BLAS_LIBS" ]; then
    local blas_arr=()
    read -r -a blas_arr <<< "$EXTRA_BLAS_LIBS"
    ldflags+=("${blas_arr[@]}")
  fi
  if [ -n "$EXTRA_LDFLAGS" ]; then
    local extra_ld_arr=()
    read -r -a extra_ld_arr <<< "$EXTRA_LDFLAGS"
    ldflags+=("${extra_ld_arr[@]}")
  fi

  echo ""
  echo "=========================================="
  echo ">>> Phase: $label"
  echo "    CC=$cc | FLAGS='${flags_str}' | SMR_CC_FLAGS='${smr_cc_flags}' | SMR_PATS='${pats}'"
  echo "=========================================="

  rm -f ./run ./run.o

  # Compile with -c first so smr-cc triggers its CIR/SMR pipeline on run.c,
  # then link run.o into ./run.
  echo ">>> Building llama2.c ($label)..."
  local build_start build_end build_time bin_size
  build_start=$(LC_ALL=C date +%s.%N)

  if [ "$use_smr_mode" -eq 1 ]; then
    if ! SMR_PATS="$pats" \
         SMR_CC_FLAGS="$smr_cc_flags" \
         SMR_CC_LOG="$cc_log" \
         CCC_OVERRIDE_OPTIONS="+-fno-builtin +-Wframe-larger-than=4294967295 +-fno-omit-frame-pointer" \
         "$cc" "${cflags[@]}" -c run.c -o run.o >"$build_out" 2>&1; then
      echo "Error: compilation of run.c failed ($label):" >&2
      cat "$build_out" >&2
      if [ -s "$cc_log" ]; then
        echo "--- smr-cc log ($label) ---" >&2
        cat "$cc_log" >&2
      fi
      exit 1
    fi
  else
    if ! "$cc" "${cflags[@]}" -c run.c -o run.o >"$build_out" 2>&1; then
      echo "Error: compilation of run.c failed ($label):" >&2
      cat "$build_out" >&2
      exit 1
    fi
  fi

  if ! "$cc" run.o -o run "${ldflags[@]}" >>"$build_out" 2>&1; then
    echo "Error: linking ./run failed ($label):" >&2
    cat "$build_out" >&2
    exit 1
  fi

  build_end=$(LC_ALL=C date +%s.%N)
  build_time=$(LC_ALL=C awk -v s="$build_start" -v e="$build_end" 'BEGIN { printf "%.6f", e - s }')
  bin_size=$(stat -c%s ./run)

  if [ -s "$cc_log" ]; then
    summarize_cc_log "$cc_log"
  fi
  echo "    Compilation time : ${build_time} s"
  echo "    Binary size      : $(format_bytes "$bin_size")"

  echo ">>> Running inference $NUM_RUNS times with perf ($label)..."
  local sum_toks="0"
  local sum_wall="0"
  local sum_pf="0" cnt_pf=0
  local sum_minf="0" cnt_minf=0
  local sum_majf="0" cnt_majf=0
  local sum_cref="0" cnt_cref=0
  local sum_cmiss="0" cnt_cmiss=0
  local run start_t end_t wall_t toks_t pf minf majf cref cmiss
  local avg_toks avg_wall avg_pf avg_minf avg_majf avg_cref avg_cmiss

  for run in $(seq 1 "$NUM_RUNS"); do
    start_t=$(LC_ALL=C date +%s.%N)
    if ! LC_ALL=C perf stat -x, -o "$perf_out" -e "$PERF_EVENTS" -- \
      ./run "$MODEL_FILE" -t "$TEMP" -s "$SEED" -n "$STEPS" -i "$PROMPT" >"$run_out" 2>&1; then
      echo "Error: llama2.c execution (or perf) failed ($label, run $run/$NUM_RUNS):" >&2
      cat "$run_out" >&2
      if [ -s "$perf_out" ]; then
        echo "--- perf output ---" >&2
        cat "$perf_out" >&2
      fi
      exit 1
    fi
    end_t=$(LC_ALL=C date +%s.%N)

    wall_t=$(LC_ALL=C awk -v s="$start_t" -v e="$end_t" 'BEGIN { printf "%.6f", e - s }')
    toks_t=$(extract_tok_per_sec "$run_out")

    if [ -z "$toks_t" ]; then
      echo "Error: Could not parse 'achieved tok/s' from llama2.c output ($label, run $run/$NUM_RUNS):" >&2
      cat "$run_out" >&2
      exit 1
    fi

    pf=$(extract_perf_event "$perf_out" "page-faults")
    minf=$(extract_perf_event "$perf_out" "minor-faults")
    majf=$(extract_perf_event "$perf_out" "major-faults")
    cref=$(extract_perf_event "$perf_out" "cache-references")
    cmiss=$(extract_perf_event "$perf_out" "cache-misses")

    echo "    Run ${run}/${NUM_RUNS}: throughput=${toks_t} tok/s, wall-clock=${wall_t} s, page-faults=${pf}, cache-misses=${cmiss}"

    sum_toks=$(LC_ALL=C awk -v a="$sum_toks" -v b="$toks_t" 'BEGIN { printf "%.9f", a + b }')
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

  avg_toks=$(LC_ALL=C awk -v s="$sum_toks" -v n="$NUM_RUNS" 'BEGIN { printf "%.6f", s / n }')
  avg_wall=$(LC_ALL=C awk -v s="$sum_wall" -v n="$NUM_RUNS" 'BEGIN { printf "%.6f", s / n }')
  avg_pf=$([ "$cnt_pf" -gt 0 ] && LC_ALL=C awk -v s="$sum_pf" -v n="$cnt_pf" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_minf=$([ "$cnt_minf" -gt 0 ] && LC_ALL=C awk -v s="$sum_minf" -v n="$cnt_minf" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_majf=$([ "$cnt_majf" -gt 0 ] && LC_ALL=C awk -v s="$sum_majf" -v n="$cnt_majf" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_cref=$([ "$cnt_cref" -gt 0 ] && LC_ALL=C awk -v s="$sum_cref" -v n="$cnt_cref" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_cmiss=$([ "$cnt_cmiss" -gt 0 ] && LC_ALL=C awk -v s="$sum_cmiss" -v n="$cnt_cmiss" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")

  echo "    Average (${NUM_RUNS} runs): throughput=${avg_toks} tok/s, wall-clock=${avg_wall} s, page-faults=${avg_pf}, cache-misses=${avg_cmiss}"

  eval "BUILD_TIME_${label}='$build_time'"
  eval "BIN_SIZE_${label}='$bin_size'"
  eval "AVG_WALL_${label}='$avg_wall'"
  eval "AVG_TOKS_${label}='$avg_toks'"
  eval "AVG_PF_${label}='$avg_pf'"
  eval "AVG_MINF_${label}='$avg_minf'"
  eval "AVG_MAJF_${label}='$avg_majf'"
  eval "AVG_CREF_${label}='$avg_cref'"
  eval "AVG_CMISS_${label}='$avg_cmiss'"
}

# ------------------------------------------------------------------------------
# 6. Execute Phases & Print Results Summary
# ------------------------------------------------------------------------------

# Phase 1: Baseline run (default: base clang with -O3, outside smr-cc)
run_experiment "WITHOUT_PAT" "$CC_WITHOUT_PAT" "$FLAGS_WITHOUT_PAT" "$SMR_CC_FLAGS_WITHOUT_PAT" ""

# Phase 2: Pattern run (default: smr-cc without -O3)
run_experiment "WITH_PAT" "$CC_WITH_PAT" "$FLAGS_WITH_PAT" "$SMR_CC_FLAGS_WITH_PAT" "$PAT_FILE"

# Compute speedups and differences (WITH_PAT - WITHOUT_PAT)
# Note: throughput (tok/s) is higher-is-better, so speedup = opt / base.
SPEEDUP_TOKS=$(LC_ALL=C awk -v base="$AVG_TOKS_WITHOUT_PAT" -v opt="$AVG_TOKS_WITH_PAT" 'BEGIN {
  if (base > 0) printf "%.4fx", opt / base; else print "N/A"
}')
# Wall-clock time is lower-is-better, so speedup = base / opt.
SPEEDUP_WALL=$(LC_ALL=C awk -v base="$AVG_WALL_WITHOUT_PAT" -v opt="$AVG_WALL_WITH_PAT" 'BEGIN {
  if (opt > 0) printf "%.4fx", base / opt; else print "N/A"
}')

DIFF_BUILD_TIME=$(format_diff "$BUILD_TIME_WITHOUT_PAT" "$BUILD_TIME_WITH_PAT" "s" 6)
DIFF_BIN_SIZE=$(format_diff "$BIN_SIZE_WITHOUT_PAT" "$BIN_SIZE_WITH_PAT" "bytes" 0)
DIFF_TOKS=$(format_diff "$AVG_TOKS_WITHOUT_PAT" "$AVG_TOKS_WITH_PAT" "tok/s" 6)
DIFF_WALL=$(format_diff "$AVG_WALL_WITHOUT_PAT" "$AVG_WALL_WITH_PAT" "s" 6)
DIFF_PF=$(format_diff "$AVG_PF_WITHOUT_PAT" "$AVG_PF_WITH_PAT" "faults" 1)
DIFF_MINF=$(format_diff "$AVG_MINF_WITHOUT_PAT" "$AVG_MINF_WITH_PAT" "faults" 1)
DIFF_MAJF=$(format_diff "$AVG_MAJF_WITHOUT_PAT" "$AVG_MAJF_WITH_PAT" "faults" 1)
DIFF_CREF=$(format_diff "$AVG_CREF_WITHOUT_PAT" "$AVG_CREF_WITH_PAT" "refs" 1)
DIFF_CMISS=$(format_diff "$AVG_CMISS_WITHOUT_PAT" "$AVG_CMISS_WITH_PAT" "misses" 1)

echo ""
echo "=========================================="
echo "=== LLAMA2.C BENCHMARK RESULTS (${NUM_RUNS} RUNS) ==="
echo "=========================================="
echo "WITHOUT_PAT : CC=${CC_WITHOUT_PAT} | FLAGS='${FLAGS_WITHOUT_PAT}' | SMR_CC_FLAGS='${SMR_CC_FLAGS_WITHOUT_PAT}'"
echo "WITH_PAT    : CC=${CC_WITH_PAT} | FLAGS='${FLAGS_WITH_PAT}' | SMR_CC_FLAGS='${SMR_CC_FLAGS_WITH_PAT}'"
echo "------------------------------------------"
echo "Compilation time WITHOUT pat.pat              : ${BUILD_TIME_WITHOUT_PAT} s"
echo "Compilation time WITH pat.pat                 : ${BUILD_TIME_WITH_PAT} s"
echo "Difference (WITH - WITHOUT)                   : ${DIFF_BUILD_TIME}"
echo "------------------------------------------"
echo "Binary size WITHOUT pat.pat                   : $(format_bytes "$BIN_SIZE_WITHOUT_PAT")"
echo "Binary size WITH pat.pat                      : $(format_bytes "$BIN_SIZE_WITH_PAT")"
echo "Difference (WITH - WITHOUT)                   : ${DIFF_BIN_SIZE}"
echo "------------------------------------------"
echo "Avg throughput (llama2.c) WITHOUT pat.pat     : ${AVG_TOKS_WITHOUT_PAT} tok/s"
echo "Avg throughput (llama2.c) WITH pat.pat        : ${AVG_TOKS_WITH_PAT} tok/s"
echo "Difference (WITH - WITHOUT)                   : ${DIFF_TOKS}"
echo "Speedup (avg tok/s)                           : ${SPEEDUP_TOKS}"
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