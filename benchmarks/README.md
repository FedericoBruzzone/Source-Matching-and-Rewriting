# Benchmarks

Two kinds of benchmarks, measured the same way by `measure.py`:

- `micro/`: one directory per case, each showing what one directive, or one
  pipeline of directives, does to one loop.
- `cello/`, `darknet/`, `ffmpeg/`: real programs, built by their own build
  system with `smr-cc` as the C compiler, with and without their patterns.
- `polybench/`: the 30 kernels of PolyBench/C 4.2.1, each a program, with
  patterns generated from their own code.

## One command

Once the image exists (step 1 of the setup below), from the repository root:

```sh
benchmarks/run.sh
```

It builds SMR, then builds and runs every micro benchmark and every program
in the image, pinned to one core, with Cachegrind for the micro benchmarks,
and writes `build/bench/<machine>-<date>/report.md`. The first run downloads
the programs (about 400 MB, kept in `build/bench-cache`). The
CPU of the host is recorded in the report even when the benchmarks run in a
virtual machine. To compare runs made on different machines, copy their
directories next to each other and run:

```sh
benchmarks/run.sh --compare build/bench/<run a> build/bench/<run b> --out build/bench/comparison
```

which writes `comparison.md`: each speedup on each machine side by side,
with a warning when the runs do not come from the same committed SMR or the
same compiler. For runs to be comparable, both sides need the same image and
the same commit, with no uncommitted changes.

`SMR_IMAGE`, `BUILD_DIR` and `BENCH_CPU` change the image, the build
directory and the pinned core. Options after `run.sh` go to `measure.py`.

## Setup

Everything runs in the development image, so the only requirement on the
host is Docker. On macOS, give the Docker VM at least 8 CPUs, 16 GB of memory
and 100 GB of disk (for example `colima start --cpu 8 --memory 16 --disk 100`).

1. Build the image. This compiles LLVM with CIR: it takes hours and about
   30 GB.

   ```sh
   docker build -t smr-dev-upstream -f docker/DockerfileUpstream docker
   ```

2. Build SMR into `./build`.

   ```sh
   scripts/docker-build.sh all
   ```

3. Open a shell in the image with the repository mounted, and put `smr` and
   `smr-cc` in `PATH`. The commands in the rest of this file run in this
   shell, from the repository root.

   ```sh
   docker run --rm -it -v "$PWD:/root/smr" -w /root/smr smr-dev-upstream bash
   export PATH=/root/smr/build/smr:/root/smr/scripts:$PATH
   ```

The results are written under `build/`, which is mounted, so they stay on
the host after the container exits.

## Micro benchmarks

`measure.py` with no directory runs every micro benchmark and then every
program. To run the micro benchmarks only:

```sh
python3 benchmarks/measure.py benchmarks/micro/* --cpu 2 --cachegrind
```

With the defaults (30 timed runs per configuration) the timed part takes
about ten minutes. `--cachegrind` adds a run of each configuration under
Valgrind, 20 to 100 times slower, about 15 minutes more. To run one case, or
some configurations of it:

```sh
python3 benchmarks/measure.py benchmarks/micro/tiling --cpu 2
python3 benchmarks/measure.py benchmarks/micro/tiling --configs clang,t16 --cpu 2
```

For stable numbers, keep the machine otherwise idle, pin the runs with
`--cpu` to a core that nothing else uses, and on a laptop keep it plugged in.
`python3 benchmarks/measure.py --help` lists every option.

### Results

Each run writes `build/bench/<date>/` (or `--out`):

- `report.md`: the report to read. It starts with the machine, compiler,
  commit and options, then warnings (a configuration that computes a
  different result, a CIR pipeline slower than clang), then one row per case
  and configuration with its pipeline or flags, its time, its speedup over
  `clang` and over `cir` with their intervals, a verdict and, with
  `--cachegrind`, how many fewer instructions and cache misses it has. Then
  every metric of every case.
- `summary.csv`: for each case, configuration and metric, the median, its
  95% confidence interval, and the ratio to each baseline with its own
  interval. This is the file to make tables and plots from.
- `raw.csv`: one row per run and metric (`bench,config,kind,run,metric,value`),
  for any other statistic.
- `env.json`: date, machine, kernel, CPU, compiler, commit of SMR, whether the
  working tree had changes, and every option of the run, so that a number can
  be traced back to what produced it.
- `<case>/`: the objects, binaries and `smr-cc` logs of each configuration.

The same table is printed at the end of the run. `--report DIR` writes the
report of an earlier run again, without running anything. In a virtual
machine the CPU of the host is not visible: say what it is with `--note`,
which goes into `env.json` and at the top of the report.

```sh
python3 benchmarks/measure.py --cpu 2 --cachegrind \
  --note "Apple M4 Pro, Linux VM with 8 CPUs and 16 GB"
python3 benchmarks/measure.py --report build/bench/20261201-120000
```

### Method

- Every case is built in every configuration, then the runs are interleaved
  in a random order (fixed by `--seed`), so that drift in the machine (heat,
  frequency, other load) does not favour one configuration. Warm up runs
  (`--warmup`) come first and are not recorded.
- The summary reports medians, not means, with a bootstrap 95% confidence
  interval. A ratio is the median of the baseline over the median of the
  configuration: above 1 means smaller than the baseline (a speedup, for
  times). Its interval comes from resampling both sides, so a ratio whose
  interval contains 1 is no difference.
- Every run checks its result. A configuration with a pattern that does not
  apply, or that computes something else, is an error.

### Configurations

| Name | What it is |
|---|---|
| `clang` | `smr-cc` with no pattern, so plain `clang -O3`: what a user gets today |
| `cir` | the CIR path of `smr-cc` with no pattern: the same pipeline as a pattern, without the directive |
| `<name>.flags` | plain clang with extra flags: the global alternative to the pattern |
| `<name>.pat` | `smr-cc` with this pattern file |

All of them compile with `-O3 -ffp-contract=off` (`--cflags`), unless
`--levels` asks for other levels (see below). The flags of a
`.flags` file come after, so `-ffast-math -ffp-contract=fast` is a real
`-ffast-math`. A `.flags` configuration that changes the result is reported
but is not an error: showing that a global flag breaks other code can be the
point.

A `.pat` can apply a pipeline of directives, in order. `tiling/` has the same
two directives in both orders: `[tiling(16), vectorize]` and
`[vectorize, tiling(16)]`.

### Optimization levels

`--levels O0,O1,O3` builds every configuration at each level, named
`<name>-<level>` below -O3: `clang-O1`, `vectorize-O1`, and so on. The
level replaces the one of `--cflags` for the kernel (the driver stays at
-O3), and a program gets it in `OPT`. Ratios stay against `clang` and `cir`
at -O3, so the report answers whether a pattern at a lower level runs as
fast as plain -O3, and how much cheaper its build is (`Compile vs clang`,
from `compile_cpu`).

```sh
python3 benchmarks/measure.py --levels O0,O1,O3 --cpu 2
```

SMR always reads the code at -O0, the level only changes what the backend
does afterwards. A directive that produces its code itself (`vectorize`
emits vector operations, `tiling` restructures the loops) keeps its effect
at -O1. A directive that only gives the backend a permission (`fast_math`
lets the LLVM loop vectorizer reassociate, and that vectorizer does not run
at -O1) does not.

### Metrics

| Metric | Source | Notes |
|---|---|---|
| `time`, `time_<part>` | the driver, around the kernel only | the main result |
| `wall`, `user`, `sys` | the whole process | includes the setup of the driver |
| `maxrss_kb` | `wait4` | peak resident memory |
| `minor_faults`, `major_faults` | `wait4` | page faults |
| `voluntary_switches`, `involuntary_switches` | `wait4` | context switches, high values mean a noisy machine |
| `compile` | wall time of the build: `kernel.c`, or the whole program | over `--compile-runs` compilations for a micro benchmark |
| `compile_cpu` | CPU time (user and system) of the build, with every process it ran | the cost of a parallel build, which the wall time hides |
| `text_bytes` | `size` of the kernel object | code size |
| `Ir`, `Dr`, `Dw`, `D1mr`, `D1mw`, `DLmr`, `DLmw`, `I1mr`, `ILmr` | Cachegrind, with `--cachegrind` | instructions, data reads and writes, and misses in the simulated first and last level caches, in the functions of `kernel.c` only |
| `cycles`, `instructions`, `cache-misses`, ... | `perf stat`, with `--perf` | hardware counters, which virtual machines usually do not expose |

Cachegrind's instruction counts are exact. Its cache misses come from a
simulation: on x86 of the caches of the CPU, elsewhere (where Cachegrind
cannot read them) of a performance core of an Apple M series chip
(`--caches`, recorded in `env.json`). They explain a time, they do not
measure the hardware. Where `perf` works (Linux on bare metal), it gives the
real counters.

### Cases

| Case | Configurations | What the directive changes | Global alternative |
|---|---|---|---|
| `fast_math` | `fast_math` | reassociation vectorizes a dot product; a compensated sum in the same file stays exact | `-ffast-math`, which also destroys the compensated sum |
| `vectorize-dot` | `vectorize` | vector accumulators for a single precision dot product | `-ffast-math` |
| `vectorize-blend` | `vectorize` | an element-wise loop LLVM already vectorizes: the cost of the CIR vectorizer where LLVM does better | none needed |
| `tiling` | `t16`, `t32`, `t64`, `t16-vectorize`, `vectorize-t16` | cache tiling of a textbook matrix multiplication, three tile sizes, and the same pipeline in two orders | none in LLVM |
| `fusion` | `fusion`, `fusion-unroll` | two sweeps per time step fused, six memory streams become four | none in the default pipeline |
| `fission` | `fission` | a prefix sum split from independent floating point work, which then vectorizes | `-mllvm -enable-loop-distribute` |
| `prefetch` | `d8`, `d32` | software prefetch of a random gather, two distances | none in clang |

### Writing a case

A case is a directory in `micro/` with:

- `kernel.c`: the code the patterns target, compiled once per configuration.
- `main.c`: the driver. It is compiled once by clang and linked with each
  kernel, so the pattern never touches it and the kernel is not inlined into
  it. It times the kernel itself and prints `time=<seconds>` (or
  `time_<part>=` for several parts), plus one or more `check<...>=<value>`
  lines that must match across configurations.
- one `.pat` per configuration with patterns, and optionally `.flags` files.
- `args`, optional: the arguments of the driver, on one line.
- `rtol`, optional: relative tolerance for the checks, for cases that
  reassociate floating point arithmetic.

Allocate arrays with `bench_alloc` from `micro/bench.h`. Big allocations are
all page aligned, and arrays with the same low address bits make the core see
false dependences between them (4K aliasing), which can hide or invert the
effect of a directive.

## Programs

Each program has a `program.sh` that `measure.py` calls in three steps:

- `program.sh prepare CACHE`: download what the program needs into
  `build/bench-cache/<program>`, once. Sources are pinned to a commit or a
  release, so every machine builds the same code.
- `program.sh build CACHE OUT`: build the program into `OUT` with its own
  build system and `CC` set to `smr-cc`. `measure.py` sets `SMR_PATS` (a
  pattern configuration), `SMR_CC_ALL` (the `cir` baseline) or neither (the
  `clang` baseline), and reads the log of `smr-cc` to count the translation
  units that went through SMR, the rewrites, and the units that fell back to
  clang. A pattern configuration that rewrites nothing is an error.
- `program.sh run CACHE OUT`: run the program once and print its checks, and
  `time=` when the program times its own work (otherwise the wall time of the
  process is the time).

A program can list its hot files in `units` (shell patterns matched against
the source paths, taken from a profile). Its pattern configurations then send
only those files through SMR (`SMR_CC_ONLY` of `smr-cc`), and every other
file goes straight to clang: the way someone tuning a program would use SMR,
and what makes the build of a pattern configuration cost about the same as a
plain build. `--all-units` sends every file through SMR instead, which
measures what SMR costs when it has to look everywhere. The `cir` baseline
always takes the CIR path everywhere.

`smr-cc` compiles each `.pat` once into automata (`.opat`) and reuses them for
every file of the build, so the cost of a pattern file is paid once per
build, not once per file.

The configurations are the same as for the micro benchmarks: `clang`, `cir`
and one per `.pat`. A program runs fewer times (its `runs` file, or
`--program-runs`), after one warm up run, interleaved like the micro
benchmarks.

| Program | What runs | Time | Check | Patterns |
|---|---|---|---|---|
| `cello` | `matmul.c` from Attractive Chaos's benchmarks, n = 1000 | wall time | sum and middle element of the product | `vectorize.pat`: the dot product of the inner loop |
| `darknet` | YOLOv3 detection on `data/dog.jpg`, darknet at a fixed commit, with `-O3 -ffast-math` as its Makefile asks | the detection, as darknet reports it, without loading the weights | the objects found and their confidence | `gemm.pat`: the four `gemm` variants, `[tiling(64), vectorize]`; `blas.pat`: the same four replaced by `cblas_sgemm` from OpenBLAS (one thread, like the code it replaces) |
| `ffmpeg` | the `arnndn` (RNNoise) filter on five minutes of a tone mixed with pink noise, FFmpeg n8.0.3 built without assembly | the real time FFmpeg reports | number of samples, sum of magnitudes and energy of the output | `vectorize.pat`: the single precision dot product; `blas.pat`: the same and the `axpy`, `copy` and `scal` loops, all `[vectorize]` |

FFmpeg is built with `--disable-asm` on every architecture, so that its C
loops, the ones the patterns target, are the ones that run.

To run only the programs, or one of them:

```sh
python3 benchmarks/measure.py benchmarks/cello benchmarks/darknet benchmarks/ffmpeg --cpu 2
python3 benchmarks/measure.py benchmarks/darknet --cpu 2
```

## PolyBench

`polybench/` has one directory per kernel of PolyBench/C 4.2.1 (pinned to a
commit), LARGE dataset. The time is the one PolyBench measures around the
kernel (`POLYBENCH_TIME`), the checks are sums over the arrays the kernel
writes (`POLYBENCH_DUMP_ARRAYS`, printed with two decimals).

The patterns are generated, not written by hand: `polybench/generate.py`
preprocesses each kernel, takes every top level loop nest of its kernel
function, and writes it as a pattern with the parameters and local variables
of the function. Each `.pat` applies one pipeline to every nest of the
kernel: `vectorize`, `tiling` (`tiling(32)`), `tiling-vectorize`
(`tiling(32), vectorize`) and `fast_math`. To regenerate them, in the image:

```sh
benchmarks/polybench/gemm/program.sh prepare build/bench-cache/polybench
python3 benchmarks/polybench/generate.py build/bench-cache/polybench-src
```

To run PolyBench only, or one kernel:

```sh
python3 benchmarks/measure.py benchmarks/polybench/* --cpu 2
python3 benchmarks/measure.py benchmarks/polybench/gemm --cpu 2
```
