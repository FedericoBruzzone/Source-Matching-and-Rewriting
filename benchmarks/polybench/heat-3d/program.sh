#!/usr/bin/env bash
exec "$(dirname "$0")/../polybench.sh" stencils/heat-3d "$@"
