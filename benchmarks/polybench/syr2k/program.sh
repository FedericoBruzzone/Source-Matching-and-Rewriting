#!/usr/bin/env bash
exec "$(dirname "$0")/../polybench.sh" linear-algebra/blas/syr2k "$@"
