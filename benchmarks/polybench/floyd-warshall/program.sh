#!/usr/bin/env bash
exec "$(dirname "$0")/../polybench.sh" medley/floyd-warshall "$@"
