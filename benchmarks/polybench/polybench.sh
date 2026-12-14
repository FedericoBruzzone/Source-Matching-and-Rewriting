#!/usr/bin/env bash
# One PolyBench/C 4.2.1 kernel, LARGE dataset. The program.sh of each kernel
# calls this with the path of the kernel in PolyBench and the arguments of
# ../measure.py. The time is the one PolyBench measures around the kernel.
# The checks are the number of output values and two sums over them.
set -euo pipefail

COMMIT=3e872547cef7e5c9909422ef1e6af03cf4e56072
kernel=$1
action=$2
cache=$3
# Every kernel shares one copy of PolyBench.
src=$cache/../polybench-src
name=$(basename "$kernel")
flags=(-DLARGE_DATASET -DPOLYBENCH_TIME -DPOLYBENCH_DUMP_ARRAYS
  -I "$src/utilities" -I "$src/$kernel")

case "$action" in
  prepare)
    if [ ! -d "$src" ]; then
      git clone -q https://github.com/MatthiasJReisinger/PolyBenchC-4.2.1.git \
        "$src.tmp.$$"
      git -C "$src.tmp.$$" checkout -q "$COMMIT"
      mv "$src.tmp.$$" "$src" 2>/dev/null || rm -rf "$src.tmp.$$"
    fi
    ;;
  build)
    out=$4
    # The kernel through $CC, the timing utilities through plain clang.
    "$CC" "${OPT:--O3}" "${flags[@]}" -c "$src/$kernel/$name.c" -o "$out/$name.o"
    clang -O3 "${flags[@]}" -c "$src/utilities/polybench.c" -o "$out/polybench.o"
    clang "$out/$name.o" "$out/polybench.o" -lm -o "$out/$name"
    ;;
  run)
    out=$4
    cd "$out"
    "./$name" >time.txt 2>dump.txt
    echo "time=$(tr -d ' \n' < time.txt)"
    python3 - <<'PY'
import re
values = [float(v) for v in re.findall(r"-?\d+\.\d+(?:e[-+]?\d+)?",
                                       open("dump.txt").read())]
print(f"check_values={len(values)}")
print(f"check_sum={sum(values):.12g}")
print(f"check_magnitude={sum(abs(v) for v in values):.12g}")
PY
    ;;
esac
