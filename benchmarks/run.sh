#!/usr/bin/env bash
#
# Build SMR and run every benchmark (micro cases and programs) in the
# development image, in one command, so that runs on different machines can
# be compared.
#
# Usage: benchmarks/run.sh [options of measure.py...]
#
# The results go to build/bench/<machine>-<date>/, with report.md to read.
# Compare two runs with:
#
#   benchmarks/run.sh --compare build/bench/<run a> build/bench/<run b>
#
# Environment:
#   SMR_IMAGE   Docker image (default: smr-dev-upstream, see docker/DockerfileUpstream)
#   BUILD_DIR   Build directory relative to the repo (default: build)
#   BENCH_CPU   CPU to pin the runs to (default: 2)

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
SMR_IMAGE=${SMR_IMAGE:-smr-dev-upstream}
BUILD_DIR=${BUILD_DIR:-build}
BENCH_CPU=${BENCH_CPU:-2}
MOUNT=/root/smr

in_image() {
  docker run --rm -v "$ROOT:$MOUNT" -w "$MOUNT" \
    -e "PATH=$MOUNT/$BUILD_DIR/smr:$MOUNT/scripts:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    "$SMR_IMAGE" "$@"
}

if [ "${1:-}" = "--compare" ] || [ "${1:-}" = "--report" ]; then
  in_image python3 benchmarks/measure.py "$@"
  exit
fi

# The CPU of the host, which a virtual machine hides from the benchmarks.
case "$(uname -s)" in
  Darwin)
    cpu=$(sysctl -n machdep.cpu.brand_string)
    memory=$(( $(sysctl -n hw.memsize) / 1073741824 ))
    note="$cpu ($memory GB), macOS host, benchmarks in the Docker VM"
    ;;
  Linux)
    cpu=$(LC_ALL=C lscpu | sed -n 's/^Model name: *//p' | head -1)
    note="$cpu, Linux host"
    ;;
  *)
    cpu=unknown
    note="$(uname -s) host"
    ;;
esac
machine=$(echo "$(uname -m)-$cpu" | tr -cs 'A-Za-z0-9.' '-' | sed 's/-*$//')
out="$BUILD_DIR/bench/$machine-$(date +%Y%m%d-%H%M%S)"

"$ROOT/scripts/docker-build.sh" all
in_image python3 benchmarks/measure.py --cpu "$BENCH_CPU" --cachegrind \
  --note "$note" --out "$out" "$@"
echo "Read $out/report.md"
