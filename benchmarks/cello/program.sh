#!/usr/bin/env bash
# Matrix multiplication from Attractive Chaos's programming language
# benchmarks, one translation unit. See ../measure.py for the protocol.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)

case "$1" in
  prepare) ;;
  build)
    "$CC" "${OPT:--O3}" -c "$here/matmul.c" -o "$3/matmul.o"
    clang "$3/matmul.o" -o "$3/matmul"
    ;;
  run)
    exec "$3/matmul" 1000
    ;;
esac
