#!/usr/bin/env bash
exec "$(dirname "$0")/../polybench.sh" stencils/jacobi-2d "$@"
