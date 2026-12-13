#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# FFmpeg 'arnndn' Filter Benchmark Script (SMR / ClangIR Evaluation)
#
# Purpose:
#   Automates building FFmpeg and benchmarking the RNNoise-based audio denoising
#   filter ('arnndn') under two configurable compilation phases:
#     1. WITHOUT_PAT (default): base clang with -O3 (outside smr-cc).
#     2. WITH_PAT    (default): smr-cc without -O3 (OPTS="" and SMR_CC_FLAGS="").
#   Reports compilation time, binary size, execution time, and memory usage
#   differences (via perf).
#
# Usage:
#   ./benchmark_ffmpeg.sh [path/to/pat.pat_or_directory]
#
# Optional Environment Variables:
#   CC_WITHOUT_PAT            - Compiler for WITHOUT_PAT (default: clang)
#   CC_WITH_PAT               - Compiler for WITH_PAT (default: $SMR_CC or smr-cc)
#   FLAGS_WITHOUT_PAT         - Compiler flags for WITHOUT_PAT (default: -O3)
#   FLAGS_WITH_PAT            - Compiler flags for WITH_PAT (default: -O3)
#   SMR_CC_FLAGS_WITHOUT_PAT  - SMR_CC_FLAGS for WITHOUT_PAT (default: "")
#   SMR_CC_FLAGS_WITH_PAT     - SMR_CC_FLAGS for WITH_PAT (default: "")
#   STD_CLANG                 - Base clang for configure/fallbacks (default: clang)
#   PAT_FILE                  - Fallback path to .pat file or directory (default: ./vectorize.pat)
#   NUM_RUNS                  - Number of benchmark iterations per phase (default: 10)
#   DURATION                  - Synthetic test media duration in seconds (default: 6180)
#   MODEL_FILE                - Optional path to a local RNNoise model file (std.rnnn)
#   INPUT_FILE                - Path to persistent benchmark input MP4
#   PERF_EVENTS               - perf stat events for memory metrics
# ==============================================================================

# ------------------------------------------------------------------------------
# 1. Configuration & Prerequisite Validation
# ------------------------------------------------------------------------------
CC_WITHOUT_PAT="${CC_WITHOUT_PAT:-clang}"
CC_WITH_PAT="${CC_WITH_PAT:-${SMR_CC:-smr-cc}}"
STD_CLANG="${STD_CLANG:-clang}"

# Use ${VAR-default} (without colon) so explicitly empty values are preserved.
FLAGS_WITHOUT_PAT="${FLAGS_WITHOUT_PAT--O3}"
FLAGS_WITH_PAT="${FLAGS_WITH_PAT--O3}"
SMR_CC_FLAGS_WITHOUT_PAT="${SMR_CC_FLAGS_WITHOUT_PAT-}"
SMR_CC_FLAGS_WITH_PAT="${SMR_CC_FLAGS_WITH_PAT-}"

PAT_INPUT="${1:-${PAT_FILE:-./vectorize.pat}}"
NUM_RUNS="${NUM_RUNS:-10}"
DURATION="${DURATION:-6180}"
USER_MODEL_FILE="${MODEL_FILE:-}"
PERF_EVENTS="${PERF_EVENTS:-page-faults,minor-faults,major-faults,cache-references,cache-misses}"

ROOT_DIR="$(pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INPUT_FILE="${INPUT_FILE:-$SCRIPT_DIR/input_benchmark.mp4}"
REPO_URL="https://github.com/ffmpeg/ffmpeg.git"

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

if ! command -v "$STD_CLANG" >/dev/null 2>&1; then
  echo "Error: standard compiler '$STD_CLANG' not found in PATH." >&2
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
STD_CLANG="$(resolve_cmd "$STD_CLANG")"
PAT_INPUT="$(realpath "$PAT_INPUT")"
if [[ "$INPUT_FILE" != /* ]]; then
  INPUT_FILE="$ROOT_DIR/$INPUT_FILE"
fi
TMP_INPUT_FILE="${INPUT_FILE}.tmp.$$.mp4"

# ------------------------------------------------------------------------------
# 2. Isolated Workspace & Automatic Cleanup
# ------------------------------------------------------------------------------
TMP_DIR="$(mktemp -d)"
CLONE_DIR="$TMP_DIR/ffmpeg"
MODEL_FILE="$CLONE_DIR/std.rnnn"

cleanup() {
  local exit_code=$?
  cd "$ROOT_DIR" 2>/dev/null || true
  if [ -n "${TMP_INPUT_FILE:-}" ] && [ -f "$TMP_INPUT_FILE" ]; then
    rm -f "$TMP_INPUT_FILE"
  fi
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    echo ""
    echo ">>> Cleaning up cloned FFmpeg repository and temporary files..."
    rm -rf "$TMP_DIR"
  fi
  exit "$exit_code"
}
trap cleanup EXIT

# ------------------------------------------------------------------------------
# 3. Helper Functions (Patterns, RNNoise Model, BLAS, perf & Formatting)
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

prepare_rnnn_model() {
  if [ -n "$USER_MODEL_FILE" ] && [ -f "$USER_MODEL_FILE" ]; then
    cp "$USER_MODEL_FILE" "$MODEL_FILE"
    echo ">>> Using user-provided RNNoise model: $USER_MODEL_FILE"
    return 0
  fi

  echo ">>> Fetching RNNoise model file (std.rnnn)..."
  local urls=(
    "https://raw.githubusercontent.com/richardpl/arnndn-models/master/std.rnnn"
    "https://raw.githubusercontent.com/richardpl/arnndn-models/master/bd.rnnn"
  )
  local u
  for u in "${urls[@]}"; do
    if command -v curl >/dev/null 2>&1 && curl -fsSL "$u" -o "$MODEL_FILE" 2>/dev/null; then
      if head -n 1 "$MODEL_FILE" | grep -q "rnnoise-nu model file version 1"; then
        echo "    Downloaded model from $u -> std.rnnn"
        return 0
      fi
    elif command -v wget >/dev/null 2>&1 && wget -qO "$MODEL_FILE" "$u" 2>/dev/null; then
      if head -n 1 "$MODEL_FILE" | grep -q "rnnoise-nu model file version 1"; then
        echo "    Downloaded model from $u -> std.rnnn"
        return 0
      fi
    fi
  done

  echo "    Offline fallback: generating valid synthetic 'rnnoise-nu model file version 1' weights..."
  LC_ALL=C awk 'BEGIN {
    print "rnnoise-nu model file version 1"
    for (i = 1; i <= 87525; i++) {
      printf "%d%s", ((i * 17) % 127) - 63, (i % 20 == 0 ? "\n" : " ")
    }
  }' > "$MODEL_FILE"
}

detect_blas_libs() {
  local probe_c="$TMP_DIR/blas_probe.c"
  local probe_bin="$TMP_DIR/blas_probe"
  echo "int main(void) { return 0; }" > "$probe_c"
  local lib
  for lib in "-lopenblas" "-lcblas -lblas" "-lblas"; do
    if "$STD_CLANG" "$probe_c" $lib -o "$probe_bin" >/dev/null 2>&1; then
      echo "$lib"
      return 0
    fi
  done
  echo ""
}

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

echo "=== Starting FFmpeg 'arnndn' Filter Benchmark ==="
echo "Date                     : $(LC_ALL=C date)"
echo "WITHOUT_PAT CC           : $CC_WITHOUT_PAT"
echo "WITHOUT_PAT FLAGS        : ${FLAGS_WITHOUT_PAT:-<none>}"
echo "WITHOUT_PAT SMR_CC_FLAGS : ${SMR_CC_FLAGS_WITHOUT_PAT:-<none>}"
echo "WITH_PAT CC              : $CC_WITH_PAT"
echo "WITH_PAT FLAGS           : ${FLAGS_WITH_PAT:-<none>}"
echo "WITH_PAT SMR_CC_FLAGS    : ${SMR_CC_FLAGS_WITH_PAT:-<none>}"
echo "Fallback CC              : $STD_CLANG"
echo "Pattern File             : $PAT_FILE"
echo "Input File               : $INPUT_FILE"
echo "Input Duration           : ${DURATION} s"
echo "Runs / Phase             : $NUM_RUNS"
echo "Perf Events              : $PERF_EVENTS"
echo "Workspace                : $CLONE_DIR"
echo ""

EXTRA_BLAS_LIBS="$(detect_blas_libs)"

# ------------------------------------------------------------------------------
# 4. Clone & Minimal Pure-C FFmpeg Configuration
# ------------------------------------------------------------------------------
echo ">>> Cloning FFmpeg repository..."
git clone --depth 1 "$REPO_URL" "$CLONE_DIR" >/dev/null 2>&1

cd "$CLONE_DIR"
prepare_rnnn_model

EXTRA_CFG_FLAGS=()
if [ -n "$EXTRA_BLAS_LIBS" ]; then
  EXTRA_CFG_FLAGS+=(--extra-libs="$EXTRA_BLAS_LIBS")
fi

echo ">>> Configuring FFmpeg..."
CFG_OUT="$TMP_DIR/configure.log"
if ! ./configure \
  --cc="$STD_CLANG" \
  --cxx="$STD_CLANG" \
  --disable-everything \
  --enable-ffmpeg \
  --disable-ffprobe \
  --enable-protocol=file,pipe \
  --enable-indev=lavfi \
  --enable-demuxer=mov,matroska,lavfi \
  --enable-muxer=mp4,null \
  --enable-decoder=aac,mpeg4,pcm_s16le,pcm_f32le,pcm_f64le,rawvideo,wrapped_avframe \
  --enable-encoder=aac,mpeg4,pcm_s16le \
  --enable-filter=arnndn,scale,format,aresample,aformat,anull,abuffer,abuffersink,sine,testsrc,color,buffer,buffersink,null \
  --disable-extra-warnings \
  --disable-x86asm \
  --disable-inline-asm \
  --disable-doc \
  --disable-debug \
  "${EXTRA_CFG_FLAGS[@]}" >"$CFG_OUT" 2>&1; then
  echo "Error: FFmpeg configure failed:" >&2
  cat "$CFG_OUT" >&2
  exit 1
fi

# ------------------------------------------------------------------------------
# 5. Initial Baseline Build (Generates Headers & Input Media Generator)
# ------------------------------------------------------------------------------
echo ">>> Building initial FFmpeg with standard clang (generated headers & media generator)..."
BASE_BUILD_OUT="$TMP_DIR/build_base.log"
if ! make -j"$(nproc)" >"$BASE_BUILD_OUT" 2>&1; then
  echo "Error: initial FFmpeg build failed:" >&2
  cat "$BASE_BUILD_OUT" >&2
  exit 1
fi

# ------------------------------------------------------------------------------
# 6. Parallel Compilation Phase Driver (Base Clang or smr-cc)
# ------------------------------------------------------------------------------
# Extracts all C compilation commands from FFmpeg's Makefile via a dry-run,
# strips FFmpeg's default -O* flags so per-phase FLAGS_* control optimization
# cleanly, rebuilds all C translation units in parallel, relinks ./ffmpeg, and
# records total compilation time and binary size.
compile_phase() {
  local label="$1"
  local cc="$2"
  local phase_flags="$3"
  local smr_cc_flags="$4"
  local pat_path="$5"
  local work_dir="$TMP_DIR/build_jobs_${label}"
  local dry_run_log="$TMP_DIR/make_dry_run_${label}.log"
  local worker_sh="$work_dir/run_one.sh"

  local use_smr_mode=0
  if [[ "$(basename "$cc")" == *smr* ]] || [ -n "$pat_path" ]; then
    use_smr_mode=1
  fi

  rm -rf "$work_dir"
  mkdir -p "$work_dir"

  # Query Makefile for exact compiler invocations without executing them
  make -B -n V=1 >"$dry_run_log" 2>&1

  # Parse 'obj_rel|src_rel|flags' tuples, stripping dependency flags (-MMD/-MF)
  # and hardcoded optimization flags (-O*) so phase_flags controls optimization.
  LC_ALL=C awk '
    / -c / && / -o / {
      n = split($0, tok, /[[:space:]]+/)
      src = ""
      obj = ""
      flags = ""
      for (i = 1; i <= n; i++) {
        t = tok[i]
        if (t == "") continue
        if (t == "-o" && i < n) {
          obj = tok[++i]
        } else if (t ~ /^-o.+/) {
          obj = substr(t, 3)
        } else if (t == "-c") {
          continue
        } else if (t == "-MMD" || t == "-MD") {
          continue
        } else if ((t == "-MF" || t == "-MT" || t == "-MQ") && i < n) {
          i++
          continue
        } else if (t ~ /^-O([0-3sSzg]|fast)?$/) {
          continue
        } else if (t ~ /\.c$/ && t !~ /^-/) {
          src = t
        } else if (i > 1 && t != "&&" && t != ";") {
          flags = (flags == "" ? t : flags "\t" t)
        }
      }
      if (src != "" && obj != "" && !seen[obj]++ && src !~ /^(ffbuild|doc|tests)\//) {
        print obj "|" src "|" flags
      }
    }
  ' "$dry_run_log" > "$work_dir/targets.txt"

  local total_targets
  total_targets=$(wc -l < "$work_dir/targets.txt" | tr -d ' ')
  echo ">>> Compiling $total_targets C translation units ($label)..."
  echo "    CC=$cc | FLAGS='${phase_flags}' | SMR_CC_FLAGS='${smr_cc_flags}' | SMR_PATS='${pat_path}'"

  # Clean prior objects, archives, and linked binaries before timing the build
  local obj_rel
  while IFS='|' read -r obj_rel _ _; do
    rm -f "$obj_rel"
  done < "$work_dir/targets.txt"
  rm -f ./ffmpeg ./ffmpeg_g lib*/*.a

  # Worker script executed per C translation unit
  cat > "$worker_sh" <<'EOF'
#!/usr/bin/env bash
set -u
idx="$1"
line="$2"
work_dir="$3"
cc="$4"
phase_flags_str="$5"
smr_cc_flags="$6"
pat_path="$7"
std_clang="$8"
use_smr_mode="$9"

IFS='|' read -r obj_rel src_rel flags_tsv <<< "$line"
flags=()
if [ -n "$flags_tsv" ]; then
  IFS=$'\t' read -r -a flags <<< "$flags_tsv"
fi

phase_flags=()
if [ -n "$phase_flags_str" ]; then
  read -r -a phase_flags <<< "$phase_flags_str"
fi

job_err="$work_dir/err_${idx}.log"

# Direct base-compiler mode (outside smr-cc)
if [ "$use_smr_mode" -eq 0 ]; then
  if "$cc" "${flags[@]}" "${phase_flags[@]}" -c "$src_rel" -o "$obj_rel" >"$job_err" 2>&1 && [ -s "$obj_rel" ]; then
    touch "$obj_rel"
    printf 'DIRECT_OK|%s\n' "$src_rel" > "$work_dir/status_${idx}.txt"
  else
    printf 'COMPILE_FAIL|%s|%s\n' "$src_rel" "$job_err" > "$work_dir/status_${idx}.txt"
  fi
  exit 0
fi

# Explicitly compile format-negotiation files with standard clang to avoid a
# known ClangIR codegen bug that triggers 'Duplicated pixel format' at runtime.
case "$src_rel" in
  *libavfilter/formats.c|*libavfilter/vf_format.c)
    if "$std_clang" "${flags[@]}" "${phase_flags[@]}" -c "$src_rel" -o "$obj_rel" >"$job_err" 2>&1 && [ -s "$obj_rel" ]; then
      touch "$obj_rel"
      printf 'FALLBACK_CLANG|%s\n' "$src_rel" > "$work_dir/status_${idx}.txt"
    else
      printf 'COMPILE_FAIL|%s|%s\n' "$src_rel" "$job_err" > "$work_dir/status_${idx}.txt"
    fi
    exit 0
    ;;
esac

tmp_obj="$work_dir/obj_${idx}.o"
job_log="$work_dir/job_${idx}.log"
: > "$job_log"

# Attempt compilation via smr-cc
if SMR_PATS="$pat_path" \
   SMR_CC_FLAGS="$smr_cc_flags" \
   SMR_CC_LOG="$job_log" \
   CCC_OVERRIDE_OPTIONS="+-fno-builtin +-Wframe-larger-than=4294967295 +-fno-omit-frame-pointer" \
   "$cc" -Dcold= "${flags[@]}" "${phase_flags[@]}" -c "$src_rel" -o "$tmp_obj" >/dev/null 2>&1 && [ -s "$tmp_obj" ]; then
  cp "$tmp_obj" "$obj_rel"
  touch "$obj_rel"

  rw=$(LC_ALL=C awk '/^OK / {
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^rewrites=/) {
        split($i, a, "=")
        print a[2] + 0
        exit
      }
    }
  }' "$job_log")

  one_line_log=$(tr '\n' ' ' < "$job_log" | sed 's/[[:space:]]*$//')
  if [ "${rw:-0}" -gt 0 ]; then
    printf 'SMR_REWRITTEN|%s|%s|%s|%s\n' "$src_rel" "$obj_rel" "$rw" "$one_line_log" > "$work_dir/status_${idx}.txt"
  elif grep -q '^SKIP ' "$job_log"; then
    printf 'SMR_SKIP|%s\n' "$src_rel" > "$work_dir/status_${idx}.txt"
  else
    printf 'SMR_OK|%s\n' "$src_rel" > "$work_dir/status_${idx}.txt"
  fi
else
  # Fall back to standard clang if smr-cc/ClangIR fails on this translation unit
  if "$std_clang" "${flags[@]}" "${phase_flags[@]}" -c "$src_rel" -o "$obj_rel" >"$job_err" 2>&1 && [ -s "$obj_rel" ]; then
    touch "$obj_rel"
    printf 'FALLBACK_CLANG|%s\n' "$src_rel" > "$work_dir/status_${idx}.txt"
  else
    printf 'COMPILE_FAIL|%s|%s\n' "$src_rel" "$job_err" > "$work_dir/status_${idx}.txt"
  fi
fi
EOF
  chmod +x "$worker_sh"

  local build_start build_end build_time bin_size
  build_start=$(LC_ALL=C date +%s.%N)

  # Dispatch compilation jobs across all available CPU cores
  local jobs
  jobs="$(nproc)"
  local idx=0
  local line
  while IFS= read -r line; do
    idx=$((idx + 1))
    "$worker_sh" "$idx" "$line" "$work_dir" "$cc" "$phase_flags" "$smr_cc_flags" "$pat_path" "$STD_CLANG" "$use_smr_mode" &
    while [ "$(jobs -rp | wc -l)" -ge "$jobs" ]; do
      wait -n 2>/dev/null || wait
    done
  done < "$work_dir/targets.txt"
  wait

  # Aggregate compilation statistics and check for hard compilation failures
  local direct_ok=0
  local smr_ok=0
  local smr_skip=0
  local smr_rw=0
  local fb_clang=0
  local total_rw=0
  local compile_fail=0
  local st_file kind src_rel col3 rw_cnt log_line

  if [ "$use_smr_mode" -eq 1 ] && [ -n "$pat_path" ]; then
    echo "    Files with SMR pattern rewrites:"
  fi

  for st_file in "$work_dir"/status_*.txt; do
    [ -f "$st_file" ] || continue
    IFS='|' read -r kind src_rel col3 rw_cnt log_line < "$st_file"
    case "$kind" in
      DIRECT_OK)
        direct_ok=$((direct_ok + 1))
        ;;
      SMR_REWRITTEN)
        smr_rw=$((smr_rw + 1))
        total_rw=$((total_rw + rw_cnt))
        if [ -n "$pat_path" ]; then
          echo "      - $src_rel -> $col3 (rewrites=$rw_cnt) [$log_line]"
        fi
        ;;
      SMR_OK)
        smr_ok=$((smr_ok + 1))
        ;;
      SMR_SKIP)
        smr_skip=$((smr_skip + 1))
        ;;
      FALLBACK_CLANG)
        fb_clang=$((fb_clang + 1))
        ;;
      COMPILE_FAIL)
        compile_fail=$((compile_fail + 1))
        echo "Error: compilation failed for $src_rel ($label):" >&2
        [ -f "$col3" ] && cat "$col3" >&2
        ;;
    esac
  done

  if [ "$compile_fail" -gt 0 ]; then
    echo "Error: $compile_fail translation unit(s) failed to compile in $label." >&2
    exit 1
  fi

  # Relink the FFmpeg executable using the newly compiled object files
  local link_out="$TMP_DIR/relink_${label}.log"
  if ! make -j"$jobs" >"$link_out" 2>&1; then
    echo "Error: FFmpeg relink for $label failed:" >&2
    cat "$link_out" >&2
    exit 1
  fi

  build_end=$(LC_ALL=C date +%s.%N)
  build_time=$(LC_ALL=C awk -v s="$build_start" -v e="$build_end" 'BEGIN { printf "%.6f", e - s }')
  bin_size=$(stat -c%s ./ffmpeg)

  if [ "$use_smr_mode" -eq 1 ]; then
    if [ -n "$pat_path" ] && [ "$smr_rw" -eq 0 ]; then
      echo "      (none)"
    fi
    echo "    Summary ($label): $smr_rw rewritten [$total_rw total], $smr_ok SMR-OK, $smr_skip skipped, $fb_clang clang fallback (out of $total_targets TUs)"
  else
    echo "    Summary ($label): $direct_ok/$total_targets TUs compiled directly via $cc"
  fi
  echo "    Compilation time : ${build_time} s"
  echo "    Binary size      : $(format_bytes "$bin_size")"

  eval "BUILD_TIME_${label}='$build_time'"
  eval "BIN_SIZE_${label}='$bin_size'"
}

# ------------------------------------------------------------------------------
# 7. Benchmark Media Generation & Execution Helpers
# ------------------------------------------------------------------------------

extract_rtime() {
  LC_ALL=C awk '/bench:.*rtime=/ {
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^rtime=/) {
        sub(/^rtime=/, "", $i)
        sub(/s$/, "", $i)
        print $i
        exit
      }
    }
  }' "$1"
}

generate_input() {
  if [ -s "$INPUT_FILE" ]; then
    echo ">>> Reusing existing input file: $INPUT_FILE"
    return 0
  fi

  local gen_out="$TMP_DIR/gen_input.log"
  mkdir -p "$(dirname "$INPUT_FILE")"
  echo ">>> Generating $INPUT_FILE (testsrc 1920x1080@30 + sine 1000Hz AAC 44100Hz stereo 127k, ${DURATION}s)..."
  if ! ./ffmpeg -y -nostdin -hide_banner \
    -f lavfi -i "testsrc=size=1920x1080:rate=30:duration=${DURATION}" \
    -f lavfi -i "sine=frequency=1000:sample_rate=44100:duration=${DURATION}" \
    -c:v mpeg4 -q:v 6 \
    -c:a aac -ac 2 -ar 44100 -b:a 127k \
    -f mp4 "$TMP_INPUT_FILE" >"$gen_out" 2>&1; then
    echo "Error: failed to generate $INPUT_FILE:" >&2
    cat "$gen_out" >&2
    exit 1
  fi

  mv -f "$TMP_INPUT_FILE" "$INPUT_FILE"
}

run_benchmark_phase() {
  local label="$1"
  local run_out="$TMP_DIR/run_${label}.log"
  local perf_out="$TMP_DIR/perf_${label}.csv"

  echo ">>> Running 'arnndn' filter benchmark $NUM_RUNS times with perf ($label)..."
  local sum_rtime="0"
  local sum_wall="0"
  local sum_pf="0" cnt_pf=0
  local sum_minf="0" cnt_minf=0
  local sum_majf="0" cnt_majf=0
  local sum_cref="0" cnt_cref=0
  local sum_cmiss="0" cnt_cmiss=0
  local run start_t end_t wall_t rtime_t pf minf majf cref cmiss
  local avg_rtime avg_wall avg_pf avg_minf avg_majf avg_cref avg_cmiss

  for run in $(seq 1 "$NUM_RUNS"); do
    start_t=$(LC_ALL=C date +%s.%N)
    if ! LC_ALL=C perf stat -x, -o "$perf_out" -e "$PERF_EVENTS" -- \
      ./ffmpeg -nostdin -hide_banner -benchmark \
      -i "$INPUT_FILE" \
      -vn -af arnndn=m=std.rnnn \
      -f null - >"$run_out" 2>&1; then
      echo "Error: FFmpeg 'arnndn' execution (or perf) failed ($label, run $run/$NUM_RUNS):" >&2
      cat "$run_out" >&2
      if [ -s "$perf_out" ]; then
        echo "--- perf output ---" >&2
        cat "$perf_out" >&2
      fi
      exit 1
    fi
    end_t=$(LC_ALL=C date +%s.%N)

    wall_t=$(LC_ALL=C awk -v s="$start_t" -v e="$end_t" 'BEGIN { printf "%.6f", e - s }')
    rtime_t=$(extract_rtime "$run_out")

    if [ -z "$rtime_t" ]; then
      echo "Error: Could not parse benchmark rtime from FFmpeg output ($label, run $run/$NUM_RUNS):" >&2
      cat "$run_out" >&2
      exit 1
    fi

    pf=$(extract_perf_event "$perf_out" "page-faults")
    minf=$(extract_perf_event "$perf_out" "minor-faults")
    majf=$(extract_perf_event "$perf_out" "major-faults")
    cref=$(extract_perf_event "$perf_out" "cache-references")
    cmiss=$(extract_perf_event "$perf_out" "cache-misses")

    echo "    Run ${run}/${NUM_RUNS}: rtime=${rtime_t} s, wall-clock=${wall_t} s, page-faults=${pf}, cache-misses=${cmiss}"

    sum_rtime=$(LC_ALL=C awk -v a="$sum_rtime" -v b="$rtime_t" 'BEGIN { printf "%.9f", a + b }')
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

  avg_rtime=$(LC_ALL=C awk -v s="$sum_rtime" -v n="$NUM_RUNS" 'BEGIN { printf "%.6f", s / n }')
  avg_wall=$(LC_ALL=C awk -v s="$sum_wall" -v n="$NUM_RUNS" 'BEGIN { printf "%.6f", s / n }')
  avg_pf=$([ "$cnt_pf" -gt 0 ] && LC_ALL=C awk -v s="$sum_pf" -v n="$cnt_pf" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_minf=$([ "$cnt_minf" -gt 0 ] && LC_ALL=C awk -v s="$sum_minf" -v n="$cnt_minf" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_majf=$([ "$cnt_majf" -gt 0 ] && LC_ALL=C awk -v s="$sum_majf" -v n="$cnt_majf" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_cref=$([ "$cnt_cref" -gt 0 ] && LC_ALL=C awk -v s="$sum_cref" -v n="$cnt_cref" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")
  avg_cmiss=$([ "$cnt_cmiss" -gt 0 ] && LC_ALL=C awk -v s="$sum_cmiss" -v n="$cnt_cmiss" 'BEGIN { printf "%.1f", s / n }' || echo "N/A")

  echo "    Average (${NUM_RUNS} runs): rtime=${avg_rtime} s, wall-clock=${avg_wall} s, page-faults=${avg_pf}, cache-misses=${avg_cmiss}"

  eval "AVG_WALL_${label}='$avg_wall'"
  eval "AVG_RTIME_${label}='$avg_rtime'"
  eval "AVG_PF_${label}='$avg_pf'"
  eval "AVG_MINF_${label}='$avg_minf'"
  eval "AVG_MAJF_${label}='$avg_majf'"
  eval "AVG_CREF_${label}='$avg_cref'"
  eval "AVG_CMISS_${label}='$avg_cmiss'"
}

# ------------------------------------------------------------------------------
# 8. Main Benchmark Execution & Results Summary
# ------------------------------------------------------------------------------

# Reuse existing persistent input file or generate it once using the initial build
generate_input

# Phase 1: Baseline run (default: base clang with -O3, outside smr-cc)
echo ""
echo "=========================================="
echo ">>> Phase 1: WITHOUT_PAT"
echo "=========================================="
compile_phase "WITHOUT_PAT" "$CC_WITHOUT_PAT" "$FLAGS_WITHOUT_PAT" "$SMR_CC_FLAGS_WITHOUT_PAT" ""
run_benchmark_phase "WITHOUT_PAT"

# Phase 2: Pattern run (default: smr-cc without -O3)
echo ""
echo "=========================================="
echo ">>> Phase 2: WITH_PAT"
echo "=========================================="
compile_phase "WITH_PAT" "$CC_WITH_PAT" "$FLAGS_WITH_PAT" "$SMR_CC_FLAGS_WITH_PAT" "$PAT_FILE"
run_benchmark_phase "WITH_PAT"

# Compute speedups and differences (WITH_PAT - WITHOUT_PAT)
SPEEDUP_RTIME_RATIO=$(LC_ALL=C awk -v base="$AVG_RTIME_WITHOUT_PAT" -v opt="$AVG_RTIME_WITH_PAT" 'BEGIN {
  if (opt > 0) printf "%.4fx", base / opt; else print "N/A"
}')
SPEEDUP_RTIME_PCT=$(LC_ALL=C awk -v base="$AVG_RTIME_WITHOUT_PAT" -v opt="$AVG_RTIME_WITH_PAT" 'BEGIN {
  if (base > 0) printf "%.2f%%", ((base - opt) / base) * 100.0; else print "N/A"
}')

SPEEDUP_WALL_RATIO=$(LC_ALL=C awk -v base="$AVG_WALL_WITHOUT_PAT" -v opt="$AVG_WALL_WITH_PAT" 'BEGIN {
  if (opt > 0) printf "%.4fx", base / opt; else print "N/A"
}')
SPEEDUP_WALL_PCT=$(LC_ALL=C awk -v base="$AVG_WALL_WITHOUT_PAT" -v opt="$AVG_WALL_WITH_PAT" 'BEGIN {
  if (base > 0) printf "%.2f%%", ((base - opt) / base) * 100.0; else print "N/A"
}')

DIFF_BUILD_TIME=$(format_diff "$BUILD_TIME_WITHOUT_PAT" "$BUILD_TIME_WITH_PAT" "s" 6)
DIFF_BIN_SIZE=$(format_diff "$BIN_SIZE_WITHOUT_PAT" "$BIN_SIZE_WITH_PAT" "bytes" 0)
DIFF_RTIME=$(format_diff "$AVG_RTIME_WITHOUT_PAT" "$AVG_RTIME_WITH_PAT" "s" 6)
DIFF_WALL=$(format_diff "$AVG_WALL_WITHOUT_PAT" "$AVG_WALL_WITH_PAT" "s" 6)
DIFF_PF=$(format_diff "$AVG_PF_WITHOUT_PAT" "$AVG_PF_WITH_PAT" "faults" 1)
DIFF_MINF=$(format_diff "$AVG_MINF_WITHOUT_PAT" "$AVG_MINF_WITH_PAT" "faults" 1)
DIFF_MAJF=$(format_diff "$AVG_MAJF_WITHOUT_PAT" "$AVG_MAJF_WITH_PAT" "faults" 1)
DIFF_CREF=$(format_diff "$AVG_CREF_WITHOUT_PAT" "$AVG_CREF_WITH_PAT" "refs" 1)
DIFF_CMISS=$(format_diff "$AVG_CMISS_WITHOUT_PAT" "$AVG_CMISS_WITH_PAT" "misses" 1)

echo ""
echo "=========================================="
echo "=== ARNNDN BENCHMARK RESULTS (${NUM_RUNS} RUNS) ==="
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
echo "Avg rtime (FFmpeg -benchmark) WITHOUT pat.pat : ${AVG_RTIME_WITHOUT_PAT} s"
echo "Avg rtime (FFmpeg -benchmark) WITH pat.pat    : ${AVG_RTIME_WITH_PAT} s"
echo "Difference (WITH - WITHOUT)                   : ${DIFF_RTIME}"
echo "Speedup (avg rtime)                           : ${SPEEDUP_RTIME_RATIO} (${SPEEDUP_RTIME_PCT} improvement)"
echo "------------------------------------------"
echo "Avg wall-clock time WITHOUT pat.pat           : ${AVG_WALL_WITHOUT_PAT} s"
echo "Avg wall-clock time WITH pat.pat              : ${AVG_WALL_WITH_PAT} s"
echo "Difference (WITH - WITHOUT)                   : ${DIFF_WALL}"
echo "Speedup (avg wall-clock)                      : ${SPEEDUP_WALL_RATIO} (${SPEEDUP_WALL_PCT} improvement)"
echo "------------------------------------------"
echo "Memory usage via perf (avg over ${NUM_RUNS} runs):"
echo "  page-faults      WITHOUT / WITH / diff      : ${AVG_PF_WITHOUT_PAT} / ${AVG_PF_WITH_PAT} / ${DIFF_PF}"
echo "  minor-faults     WITHOUT / WITH / diff      : ${AVG_MINF_WITHOUT_PAT} / ${AVG_MINF_WITH_PAT} / ${DIFF_MINF}"
echo "  major-faults     WITHOUT / WITH / diff      : ${AVG_MAJF_WITHOUT_PAT} / ${AVG_MAJF_WITH_PAT} / ${DIFF_MAJF}"
echo "  cache-references WITHOUT / WITH / diff      : ${AVG_CREF_WITHOUT_PAT} / ${AVG_CREF_WITH_PAT} / ${DIFF_CREF}"
echo "  cache-misses     WITHOUT / WITH / diff      : ${AVG_CMISS_WITHOUT_PAT} / ${AVG_CMISS_WITH_PAT} / ${DIFF_CMISS}"
echo "=========================================="