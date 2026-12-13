#!/usr/bin/env bash
exec "$(dirname "$0")/../polybench.sh" stencils/seidel-2d "$@"
