#!/usr/bin/env bash
exec "$(dirname "$0")/../polybench.sh" linear-algebra/kernels/doitgen "$@"
