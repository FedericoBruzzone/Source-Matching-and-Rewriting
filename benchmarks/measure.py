#!/usr/bin/env python3
"""Measure SMR micro benchmarks under several compiler configurations.

A benchmark is a directory with:

  kernel.c   the code the patterns target, compiled by smr-cc once per
             configuration
  main.c     the driver, compiled once by clang and linked with each kernel.
             It prints `key=value` lines: `check=` is compared across
             configurations, every other numeric value is a metric (the
             driver times the kernel itself and prints `time=`)
  *.pat      one configuration per file, named after the file
  *.flags    one configuration per file: plain clang with these extra flags,
             the global alternative to a pattern (-ffast-math for example).
             A wrong check= here is reported but is not an error, it may be
             the point of the comparison
  args       optional, the arguments of the driver on one line
  rtol       optional, the relative tolerance of the check= values (--rtol)

Every benchmark also gets two baselines:

  clang      smr-cc with no pattern, that is plain clang
  cir        the CIR path of smr-cc with no pattern (SMR_CC_ALL)

so a pattern can be compared both with what users get today and with the
same pipeline without the directive.

Runs are interleaved in a random (seeded) order so that drift in the machine
does not favour one configuration. The summary reports the median of each
metric with a bootstrap 95% confidence interval, and the ratio of medians
against each baseline (above 1 means smaller than the baseline, a speedup for
times) with its own interval.
"""

import argparse
import datetime
import json
import os
import platform
import random
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SMR_CC = REPO / "scripts" / "smr-cc"
MICRO = REPO / "benchmarks" / "micro"
BASELINES = ("clang", "cir")
BASELINE_WHAT = {"clang": "plain clang, no pattern",
                 "cir": "the CIR path of smr-cc, no pattern"}
PERF_EVENTS = ("cycles", "instructions", "cache-references", "cache-misses",
               "branch-misses", "L1-dcache-load-misses")
# The caches Cachegrind simulates, as size,associativity,line size. On x86
# Cachegrind reads those of the CPU. Elsewhere it cannot, and the default is a
# performance core of an Apple M series chip.
APPLE_CACHES = "I1=196608,6,64 D1=131072,8,64 LL=16777216,16,128"
CACHES = "" if platform.machine() in ("x86_64", "AMD64") else APPLE_CACHES


class BenchError(Exception):
    pass


def sh(cmd, env=None, cwd=None):
    proc = subprocess.run(cmd, env=env, cwd=cwd, capture_output=True,
                          text=True)
    if proc.returncode != 0:
        raise BenchError(f"command failed: {shlex.join(map(str, cmd))}\n"
                         f"{proc.stdout}{proc.stderr}")
    return proc.stdout


def sh_timed(cmd, env=None, cwd=None):
    """Run cmd, failing like sh, and return its wall time and the CPU time
    of it and every process it waited for (a parallel build)."""
    start = time.perf_counter()
    proc = subprocess.Popen(cmd, env=env, cwd=cwd, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT)
    out = proc.stdout.read().decode(errors="replace")
    _, status, usage = os.wait4(proc.pid, 0)
    wall = time.perf_counter() - start
    if os.waitstatus_to_exitcode(status) != 0:
        raise BenchError(f"command failed: {shlex.join(map(str, cmd))}\n"
                         f"{out}")
    return wall, usage.ru_utime + usage.ru_stime


def parse_output(text):
    values = {}
    for line in text.splitlines():
        match = re.fullmatch(r"\s*([A-Za-z_][\w.-]*)=(\S+)\s*", line)
        if match:
            values[match.group(1)] = match.group(2)
    return values


def run_once(cmd, cwd):
    """Run cmd and return its stdout and the rusage of that process only."""
    # Files instead of pipes: wait4 is what gives the rusage of this child,
    # and a full pipe would block it before it exits.
    out_path, err_path = Path(cwd) / "stdout", Path(cwd) / "stderr"
    with open(out_path, "w") as out_file, open(err_path, "w") as err_file:
        start = time.perf_counter()
        proc = subprocess.Popen(cmd, cwd=cwd, stdout=out_file,
                                stderr=err_file)
        _, status, usage = os.wait4(proc.pid, 0)
        wall = time.perf_counter() - start
    proc.returncode = os.waitstatus_to_exitcode(status)
    out = out_path.read_text()
    if proc.returncode != 0:
        raise BenchError(f"{shlex.join(map(str, cmd))} exited with "
                         f"{proc.returncode}\n{out}{err_path.read_text()}")
    return out, {"wall": wall, "user": usage.ru_utime,
                 "sys": usage.ru_stime, "maxrss_kb": usage.ru_maxrss,
                 "minor_faults": usage.ru_minflt,
                 "major_faults": usage.ru_majflt,
                 "voluntary_switches": usage.ru_nvcsw,
                 "involuntary_switches": usage.ru_nivcsw}


class Bench:
    """A micro benchmark: a kernel built once per configuration and linked
    with a driver. Program below changes how it is built and run."""

    def __init__(self, path, args):
        self.path = Path(path).resolve()
        self.name = self.path.name
        self.opts = args
        self.check_files()
        pats = sorted(self.path.glob("*.pat"))
        flags = sorted(self.path.glob("*.flags"))
        self.pats = {p.stem: p for p in pats}
        self.flags = {f.stem: shlex.split(f.read_text()) for f in flags}
        names = list(BASELINES) + list(self.flags) + list(self.pats)
        if len(set(names)) != len(names):
            raise BenchError(f"{self.path}: two configurations share a name "
                             f"({', '.join(names)})")
        # Every configuration at every level. -O3 keeps the plain name, so
        # clang is always clang -O3, the reference of every ratio.
        self.base, self.level = {}, {}
        for level in args.levels:
            for name in names:
                config = name if level == "O3" else f"{name}-{level}"
                self.base[config], self.level[config] = name, level
        self.configs = list(self.base)
        # Several benchmarks share one --configs: each keeps the ones it has.
        if args.configs:
            wanted = args.configs.split(",")
            self.configs = [c for c in self.configs
                            if c in wanted or self.base[c] in wanted]
            if not self.configs:
                raise BenchError(f"{self.name}: none of the configurations "
                                 f"{args.configs} (it has "
                                 f"{', '.join(names)})")
        rtol_file = self.path / "rtol"
        self.rtol = (float(rtol_file.read_text()) if rtol_file.is_file()
                     else args.rtol)
        args_file = self.path / "args"
        self.run_args = (shlex.split(args_file.read_text())
                         if args_file.is_file() else [])
        self.work = args.out / self.name
        self.work.mkdir(parents=True, exist_ok=True)
        self.binaries = {}
        self.runs, self.warmup = args.runs, args.warmup

    def check_files(self):
        for name in ("kernel.c", "main.c"):
            if not (self.path / name).is_file():
                raise BenchError(f"{self.path} has no {name}")

    def describe(self):
        """What each configuration is, for the report."""
        configs = {}
        for config in self.configs:
            base = self.base[config]
            level = f"-{self.level[config]}"
            if base in self.flags:
                configs[config] = {"kind": "flags", "level": level,
                                   "what": " ".join(self.flags[base])}
            elif base in self.pats:
                text = self.pats[base].read_text()
                pipelines = re.findall(r"\}\s*\[([^\]]*)\]", text)
                defined = dict(re.findall(r"(\$\w+)\s*=\s*\[([^\]]*)\]",
                                          text))
                pipelines = [defined.get(p.strip(), p.strip())
                             for p in pipelines]
                unique = list(dict.fromkeys(pipelines))
                what = "; ".join(f"[{p}]" for p in unique)
                replaced = len(re.findall(r"\}\s*=\s*\{", text))
                total = len(pipelines) + replaced
                if replaced:
                    what = (f"{replaced} replaced by hand" +
                            (f"; {what}" if what else ""))
                if total > 1:
                    what = f"{total} patterns: {what}"
                configs[config] = {"kind": "pattern", "level": level,
                                   "what": what}
            else:
                configs[config] = {"kind": ("baseline" if config in BASELINES
                                            else "level"),
                                   "level": level,
                                   "what": BASELINE_WHAT[base]}
        return configs

    def env(self, config):
        env = dict(os.environ)
        env.pop("SMR_PATS", None)
        env.pop("SMR_CC_ALL", None)
        base = self.base[config]
        if base == "cir":
            env["SMR_CC_ALL"] = "1"
        elif base in self.pats:
            env["SMR_PATS"] = str(self.pats[base])
        env["OPT"] = f"-{self.level[config]}"
        return env

    def build(self, rows):
        cflags = shlex.split(self.opts.cflags)
        main_obj = self.work / "main.o"
        sh([self.opts.cc, *cflags, "-I", str(MICRO), "-c",
            str(self.path / "main.c"), "-o", str(main_obj)])
        for config in self.configs:
            base = self.base[config]
            obj = self.work / f"kernel.{config}.o"
            log = self.work / f"smr-cc.{config}.log"
            # The level of the configuration replaces the one of --cflags,
            # and its flags come last so that they win over the common ones
            # (-ffast-math after -ffp-contract=off would otherwise lose its
            # contraction).
            kernel_flags = [f for f in cflags if not re.fullmatch(r"-O.*", f)]
            kernel_flags.append(f"-{self.level[config]}")
            if base in self.flags:
                compiler = [self.opts.cc, *kernel_flags, *self.flags[base]]
            else:
                compiler = [str(SMR_CC), *kernel_flags]
            for run in range(self.opts.compile_runs):
                log.write_text("")
                env = self.env(config)
                env["SMR_CC_LOG"] = str(log)
                wall, cpu = sh_timed([*compiler, "-c",
                                      str(self.path / "kernel.c"), "-o",
                                      str(obj)], env=env)
                rows.append((self.name, config, "compile", run, "compile",
                             wall))
                rows.append((self.name, config, "compile", run,
                             "compile_cpu", cpu))
            if base not in self.flags:
                self.check_log(config, log.read_text())
            rows.append((self.name, config, "build", 0, "text_bytes",
                         self.text_size(obj)))
            binary = self.work / f"bench.{config}"
            sh([self.opts.cc, str(main_obj), str(obj), "-lm", "-o",
                str(binary)])
            self.binaries[config] = binary

    def check_log(self, config, log):
        line = log.strip().splitlines()[-1] if log.strip() else ""
        base = self.base[config]
        if base == "clang":
            ok = line.startswith("SKIP")
        else:
            ok = line.startswith("OK")
        if not ok:
            what = ("the pattern did not apply" if base in self.pats
                    else "the CIR path was not taken")
            raise BenchError(f"{self.name}/{config}: {what} "
                             f"(smr-cc log: {line or 'empty'})")

    @staticmethod
    def text_size(obj):
        out = sh(["size", "-A", str(obj)])
        total = 0
        for line in out.splitlines():
            fields = line.split()
            if len(fields) >= 2 and fields[0].startswith(".text"):
                total += int(fields[1])
        return total

    def command(self, config, perf_file=None):
        cmd = [str(self.binaries[config]), *self.run_args]
        if perf_file is not None:
            cmd = ["perf", "stat", "-x,", "-o", str(perf_file), "-e",
                   ",".join(PERF_EVENTS), "--", *cmd]
        if self.opts.cpu is not None:
            cmd = ["taskset", "-c", str(self.opts.cpu), *cmd]
        return cmd

    def record(self, rows, config, kind, run, out, usage, checks):
        values = parse_output(out)
        check = tuple(sorted((k, values.pop(k)) for k in list(values)
                             if k.startswith("check")))
        if not check:
            raise BenchError(f"{self.name}: the driver printed no check= line")
        checks.setdefault(config, set()).add(check)
        for metric, value in usage.items():
            rows.append((self.name, config, kind, run, metric, value))
        for metric, value in values.items():
            try:
                rows.append((self.name, config, kind, run, metric,
                             float(value)))
            except ValueError:
                pass

    def run(self, rows, rng):
        checks = {}
        for config in self.configs:
            for _ in range(self.warmup):
                run_once(self.command(config), self.work)
        for run in range(self.runs):
            order = list(self.configs)
            rng.shuffle(order)
            for config in order:
                out, usage = run_once(self.command(config), self.work)
                self.record(rows, config, "run", run, out, usage, checks)
        if self.opts.cachegrind and not isinstance(self, Program):
            for config in self.configs:
                for event, value in self.cachegrind(config):
                    rows.append((self.name, config, "cachegrind", 0, event,
                                 value))
        if self.opts.perf:
            for run in range(self.opts.perf_runs):
                for config in self.configs:
                    perf_file = self.work / f"perf.{config}.csv"
                    out, _ = run_once(self.command(config, perf_file),
                                      self.work)
                    for event, value in read_perf(perf_file):
                        rows.append((self.name, config, "perf", run, event,
                                     value))
        return self.verify(checks)

    def cachegrind(self, config):
        """Instructions and simulated cache misses in the kernel only."""
        out_file = self.work / f"cachegrind.{config}.out"
        caches = [f"--{c}" for c in self.opts.caches.split()]
        run_once(["valgrind", "--tool=cachegrind", "--cache-sim=yes",
                  *caches, f"--cachegrind-out-file={out_file}",
                  str(self.binaries[config]), *self.run_args], self.work)
        kernel = set(sh(["nm", "--defined-only", "--format=just-symbols",
                         str(self.work / f"kernel.{config}.o")]).split())
        events, totals, counting = [], {}, False
        for line in out_file.read_text().splitlines():
            if line.startswith("events:"):
                events = line.split()[1:]
            elif line.startswith("fn="):
                counting = line[3:] in kernel
            elif counting and line[:1].isdigit():
                counts = line.split()[1:]
                for event, count in zip(events, counts):
                    totals[event] = totals.get(event, 0) + int(count)
        if not totals:
            raise BenchError(f"{self.name}/{config}: Cachegrind saw no "
                             "kernel code")
        return totals.items()

    def verify(self, checks):
        status = {}
        reference = checks.get("clang") or checks.get(self.configs[0])
        for config, seen in checks.items():
            if len(seen) != 1:
                status[config] = "UNSTABLE"
            elif not same_check(next(iter(seen)), next(iter(reference)),
                                self.rtol):
                status[config] = "WRONG"
            else:
                status[config] = "ok"
        return status


class Program(Bench):
    """A real program, built by its own build system with smr-cc as CC.

    Its directory has program.sh, which the benchmark calls as:

      program.sh prepare CACHE      download what the program needs, once
                                    (CACHE survives between runs)
      program.sh build CACHE OUT    build it into OUT with $CC
      program.sh run CACHE OUT      run it once, printing check<...>= lines
                                    and time= if the program times its own
                                    work (otherwise wall is the time)

    plus the .pat files of its configurations and optionally `runs`, the
    number of timed runs (default 10, or --program-runs).
    """

    def __init__(self, path, args):
        super().__init__(path, args)
        if self.flags:
            raise BenchError(f"{self.name}: a program takes no .flags")
        runs_file = self.path / "runs"
        self.runs = (args.program_runs or
                     (int(runs_file.read_text()) if runs_file.is_file()
                      else 10))
        self.warmup = 1
        self.cache = REPO / "build" / "bench-cache" / self.name
        self.outs = {}
        self.dropped = {}
        units_file = self.path / "units"
        self.units = (units_file.read_text().split()
                      if units_file.is_file() and not args.all_units else [])

    def check_files(self):
        if not (self.path / "program.sh").is_file():
            raise BenchError(f"{self.path} has no program.sh")

    def script(self, *args):
        return [str(self.path / "program.sh"), *map(str, args)]

    def build(self, rows):
        self.cache.mkdir(parents=True, exist_ok=True)
        print(f"  preparing {self.name} in {self.cache}", file=sys.stderr)
        sh(self.script("prepare", self.cache), cwd=self.cache)
        for config in self.configs:
            out = self.work / config
            shutil.rmtree(out, ignore_errors=True)
            out.mkdir(parents=True)
            log = self.work / f"smr-cc.{config}.log"
            log.write_text("")
            env = self.env(config)
            env["CC"] = str(SMR_CC)
            env["SMR_CC_LOG"] = str(log)
            # Patterns go only through the files the program lists as hot;
            # the cir baseline still takes the CIR path everywhere.
            if self.units and self.base[config] in self.pats:
                env["SMR_CC_ONLY"] = " ".join(self.units)
            print(f"  building {self.name}/{config}", file=sys.stderr)
            wall, cpu = sh_timed(self.script("build", self.cache, out),
                                 env=env, cwd=out)
            rows.append((self.name, config, "compile", 0, "compile", wall))
            rows.append((self.name, config, "compile", 0, "compile_cpu",
                         cpu))
            units = {"OK": 0, "SKIP": 0, "FALLBACK": 0}
            rewrites = 0
            for line in log.read_text().splitlines():
                word = line.split(" ", 1)[0]
                units[word] = units.get(word, 0) + 1
                match = re.search(r"rewrites=(\d+)", line)
                rewrites += int(match.group(1)) if match else 0
            for metric, value in (("units_smr", units["OK"]),
                                  ("units_clang", units["SKIP"]),
                                  ("units_fallback", units["FALLBACK"]),
                                  ("rewrites", rewrites)):
                rows.append((self.name, config, "build", 0, metric, value))
            base = self.base[config]
            if base in self.pats and units["OK"] == 0:
                # One pipeline that SMR cannot apply here is a result about
                # that pipeline, not a reason to lose the others.
                self.dropped[config] = (f"the patterns applied nowhere "
                                        f"(see {log})")
                rows[:] = [r for r in rows
                           if (r[0], r[1]) != (self.name, config)]
                print(f"  dropped {self.name}/{config}: "
                      f"{self.dropped[config]}", file=sys.stderr)
                continue
            if base != "clang" and units["OK"] == 0:
                raise BenchError(f"{self.name}/{config}: no unit took the "
                                 f"CIR path (see {log})")
            self.outs[config] = out
        self.configs = [c for c in self.configs if c not in self.dropped]

    def command(self, config, perf_file=None):
        cmd = self.script("run", self.cache, self.outs[config])
        if perf_file is not None:
            cmd = ["perf", "stat", "-x,", "-o", str(perf_file), "-e",
                   ",".join(PERF_EVENTS), "--", *cmd]
        if self.opts.cpu is not None:
            cmd = ["taskset", "-c", str(self.opts.cpu), *cmd]
        return cmd


def same_check(a, b, rtol):
    if [k for k, _ in a] != [k for k, _ in b]:
        return False
    for (_, x), (_, y) in zip(a, b):
        if x == y:
            continue
        try:
            x, y = float(x), float(y)
        except ValueError:
            return False
        if abs(x - y) > rtol * max(abs(x), abs(y)):
            return False
    return True


def read_perf(path):
    for line in path.read_text().splitlines():
        fields = line.split(",")
        if len(fields) < 3 or line.startswith("#"):
            continue
        try:
            value = float(fields[0])
        except ValueError:
            continue  # <not supported> or <not counted>
        yield fields[2].split(":")[0], value


def check_perf():
    if shutil.which("perf") is None:
        raise BenchError("--perf: perf is not installed")
    proc = subprocess.run(["perf", "stat", "-x,", "-e", "cycles", "true"],
                          capture_output=True, text=True)
    if proc.returncode != 0 or "<not supported>" in proc.stderr:
        last = proc.stderr.strip().splitlines()[-1:]
        raise BenchError("--perf: hardware counters are not available "
                         f"here ({last})")


def ratio(base, other):
    """base / other, where two zeros (no cache miss at all) are equal."""
    if other == 0:
        return 1.0 if base == 0 else float("inf")
    return base / other


def bootstrap(samples, stat, rng, rounds):
    values = sorted(stat([rng.choice(s) for _ in s] for s in samples)
                    for _ in range(rounds))
    return values[int(0.025 * rounds)], values[int(0.975 * rounds) - 1]


def summarize(rows, status, rng, rounds):
    samples = {}
    for bench, config, kind, _, metric, value in rows:
        if kind != "build":
            samples.setdefault((bench, metric), {}).setdefault(
                config, []).append(value)
    built = {(b, c, m): v for b, c, k, _, m, v in rows if k == "build"}

    def median_of(resampled):
        return statistics.median(next(iter(resampled)))

    def ratio_of(resampled):
        base, other = resampled
        return ratio(statistics.median(base), statistics.median(other))

    summary = []
    for (bench, metric), by_config in sorted(samples.items()):
        for config, values in by_config.items():
            row = {"bench": bench, "config": config, "metric": metric,
                   "n": len(values), "median": statistics.median(values)}
            row["lo"], row["hi"] = bootstrap([values], median_of, rng, rounds)
            for base in BASELINES:
                base_values = by_config.get(base)
                if base_values is None or base == config:
                    continue
                row["vs_" + base] = ratio(statistics.median(base_values),
                                          statistics.median(values))
                row[f"vs_{base}_lo"], row[f"vs_{base}_hi"] = bootstrap(
                    [base_values, values], ratio_of, rng, rounds)
            row["status"] = status[bench].get(config, "")
            summary.append(row)
    for (bench, config, metric), value in sorted(built.items()):
        summary.append({"bench": bench, "config": config, "metric": metric,
                        "n": 1, "median": value,
                        "status": status[bench].get(config, "")})
    return summary


def print_table(summary, metrics):
    for bench in sorted({r["bench"] for r in summary}):
        print(f"\n== {bench}")
        # The driver may time several kernels: time_dot, time_kahan, ...
        timers = sorted({r["metric"] for r in summary if r["bench"] == bench
                         and r["metric"].startswith("time_")})
        for metric in [*metrics[:1], *timers, *metrics[1:]]:
            rows = [r for r in summary
                    if r["bench"] == bench and r["metric"] == metric]
            if not rows:
                continue
            print(f"  {metric}")
            for r in rows:
                line = f"    {r['config']:<16} {r['median']:12.6g}"
                if "lo" in r:
                    line += f"  [{r['lo']:.6g}, {r['hi']:.6g}]"
                for base in BASELINES:
                    if "vs_" + base in r:
                        line += (f"  vs {base} {r['vs_' + base]:.3f}x "
                                 f"[{r[f'vs_{base}_lo']:.3f}, "
                                 f"{r[f'vs_{base}_hi']:.3f}]")
                if r["status"] not in ("", "ok"):
                    line += "  " + r["status"]
                print(line)


def write_csv(path, header, rows):
    with open(path, "w") as f:
        f.write(",".join(header) + "\n")
        for row in rows:
            f.write(",".join("" if v is None else str(v) for v in row) + "\n")


def environment(args, configs, failures):
    def first_line(cmd):
        try:
            return subprocess.run(cmd, capture_output=True, text=True,
                                  cwd=REPO).stdout.strip().splitlines()[0]
        except (OSError, IndexError):
            return ""

    cpu = ""
    cpuinfo = Path("/proc/cpuinfo")
    if cpuinfo.exists():
        for line in cpuinfo.read_text().splitlines():
            if line.split(":")[0].strip() == "model name":
                cpu = line.split(":", 1)[1].strip()
                break
    return {"date": datetime.datetime.now().isoformat(timespec="seconds"),
            "machine": platform.machine(), "kernel": platform.release(),
            "cpu": cpu, "cpus": os.cpu_count(),
            "clang": first_line([args.cc, "--version"]),
            "smr_commit": first_line(["git", "rev-parse", "HEAD"]),
            "smr_dirty": bool(first_line(["git", "status", "--porcelain",
                                          "--untracked-files=no"])),
            "options": {k: str(v) for k, v in vars(args).items()},
            "configs": configs,
            "failures": failures}


# The metrics of the report, in this order. Timers of parts (time_<part>)
# come right after time.
REPORT_METRICS = (
    "time", "wall", "user", "sys", "maxrss_kb", "minor_faults",
    "major_faults", "voluntary_switches", "involuntary_switches", "compile", "compile_cpu",
    "text_bytes", "units_smr", "units_clang", "units_fallback", "rewrites", "Ir", "Dr", "Dw", "D1mr", "D1mw", "DLmr", "DLmw", "I1mr",
    "ILmr", "cycles", "instructions", "cache-references", "cache-misses",
    "branch-misses", "L1-dcache-load-misses")
COUNTERS = ("Ir", "D1mr", "DLmr")


def read_summary(path):
    with open(path) as f:
        header = f.readline().strip().split(",")
        rows = []
        for line in f:
            row = dict(zip(header, line.rstrip("\n").split(",")))
            for key, value in row.items():
                if key not in ("bench", "config", "metric", "status"):
                    row[key] = float(value) if value else None
            rows.append(row)
    return rows


def fmt(value):
    if value is None:
        return ""
    if value == 0 or 1e-3 <= abs(value) < 1e6:
        return f"{value:.4g}"
    return f"{value:.3e}"


def fmt_ratio(row, base):
    value = row.get(f"vs_{base}")
    if value is None:
        return ""
    lo, hi = row.get(f"vs_{base}_lo"), row.get(f"vs_{base}_hi")
    if lo is None or lo == hi:
        return f"{value:.2f}x"
    return f"{value:.2f}x [{lo:.2f}, {hi:.2f}]"


def verdict(row, base="clang"):
    """Faster or slower when the whole interval is on one side of 1."""
    lo, hi = row.get(f"vs_{base}_lo"), row.get(f"vs_{base}_hi")
    if lo is None:
        return ""
    if lo > 1:
        return "faster"
    if hi < 1:
        return "slower"
    return "no difference"


def write_report(out):
    """A Markdown report of the run in out, from summary.csv and env.json."""
    env = json.loads((out / "env.json").read_text())
    rows = read_summary(out / "summary.csv")
    configs = env.get("configs", {})
    options = env.get("options", {})
    by = {(r["bench"], r["config"], r["metric"]): r for r in rows}
    benches = sorted({r["bench"] for r in rows})

    def configs_of(bench):
        known = list(configs.get(bench, {}))
        seen = sorted({r["config"] for r in rows if r["bench"] == bench})
        return known + [c for c in seen if c not in known]

    def kind(bench, config):
        default = "baseline" if config in BASELINES else ""
        return configs.get(bench, {}).get(config, {}).get("kind", default)

    def what(bench, config):
        return configs.get(bench, {}).get(config, {}).get("what", "")

    def level(bench, config):
        return configs.get(bench, {}).get(config, {}).get("level", "")

    has_counters = any(r["metric"] in COUNTERS for r in rows)

    def main_metric(bench):
        """The program's own timer when it has one, its wall time if not."""
        return "time" if any(b == bench and m == "time"
                             for b, _, m in by) else "wall"
    out_lines = []
    w = out_lines.append

    w("# SMR benchmark report")
    w("")
    w(f"- Date: {env.get('date', '')}")
    if options.get("note"):
        w(f"- Note: {options['note']}")
    w(f"- Machine: {env.get('machine', '')}, {env.get('cpus', '')} CPUs, "
      f"{env.get('cpu', '') or 'unknown CPU'}, kernel {env.get('kernel', '')}")
    w(f"- Compiler: {env.get('clang', '')}")
    dirty = " (with uncommitted changes)" if env.get("smr_dirty") else ""
    w(f"- SMR commit: `{env.get('smr_commit', '')}`{dirty}")
    w(f"- Runs: {options.get('runs', '')} per configuration after "
      f"{options.get('warmup', '')} warm up runs, interleaved in random "
      f"order (seed {options.get('seed', '')}), pinned to CPU "
      f"{options.get('cpu', 'none')}")
    w(f"- Flags: `{options.get('cflags', '')}`")
    if has_counters:
        caches = options.get("caches", "") or "those of the CPU"
        w(f"- Cachegrind caches: `{caches}`")
    w("")
    w("Speedups are the median time of the baseline over the median time of "
      "the configuration, with a bootstrap 95% confidence interval. A "
      "verdict is given only when the whole interval is above or below 1.")
    w("")

    # Warnings first: they change how the rest reads.
    warnings = [f"- `{bench}` failed and has no results: {error}"
                for bench, error in sorted(env.get("failures", {}).items())]
    for bench in benches:
        for config in configs_of(bench):
            # wall always exists: a broken run may not print its own time.
            row = (by.get((bench, config, main_metric(bench))) or
                   by.get((bench, config, "wall")))
            if row is None:
                continue
            fallback = by.get((bench, config, "units_fallback"))
            if fallback and fallback["median"]:
                warnings.append(f"- `{bench}/{config}`: "
                                f"{int(fallback['median'])} translation units "
                                "failed in SMR or CIR and were compiled by "
                                "clang instead.")
            state = row.get("status", "")
            if state not in ("", "ok"):
                who = {"flags": "a global flag", "pattern": "a pattern",
                       "baseline": "a baseline"}.get(kind(bench, config),
                                                     "a configuration")
                warnings.append(f"- `{bench}/{config}` ({who}, "
                                f"`{what(bench, config)}`) computes a "
                                f"different result: {state}.")
        # Below 3% the cost of the CIR path is not worth a warning.
        cir = by.get((bench, "cir", main_metric(bench)))
        if (cir is not None and verdict(cir) == "slower"
                and cir["vs_clang"] < 0.97):
            warnings.append(f"- `{bench}`: the CIR path alone is slower than "
                            f"clang ({fmt_ratio(cir, 'clang')}).")
    if warnings:
        w("## Warnings")
        w("")
        out_lines.extend(warnings)
        w("")

    w("## Summary")
    w("")
    header = ["Case", "Configuration", "Level", "Pipeline or flags",
              "Time (s)", "vs clang", "vs cir", "Verdict", "Result",
              "Compile vs clang"]
    if has_counters:
        header += [f"{c} vs clang" for c in COUNTERS]
    w("| " + " | ".join(header) + " |")
    w("|" + "---|" * len(header))
    for bench in benches:
        for config in configs_of(bench):
            if kind(bench, config) == "baseline":
                continue
            row = by.get((bench, config, main_metric(bench)))
            if row is None:
                continue
            state = row.get("status", "") or "ok"
            compile_row = (by.get((bench, config, "compile_cpu")) or
                           by.get((bench, config, "compile")))
            cells = [bench, config, f"`{level(bench, config)}`",
                     f"`{what(bench, config)}`",
                     fmt(row["median"]), fmt_ratio(row, "clang"),
                     fmt_ratio(row, "cir"), verdict(row),
                     "ok" if state == "ok" else f"**{state}**",
                     fmt_ratio(compile_row, "clang") if compile_row else ""]
            if has_counters:
                for counter in COUNTERS:
                    crow = by.get((bench, config, counter))
                    cells.append(fmt_ratio(crow, "clang") if crow else "")
            w("| " + " | ".join(cells) + " |")
    w("")
    w("Time is what the benchmark times itself (the kernel, or the work of "
      "a program that reports it), or else the wall time of the process. "
      "clang and cir are at -O3, every ratio is against them. Compile vs "
      "clang is the CPU time of the build (the kernel, or the whole "
      "program) of clang -O3 over that of the configuration: above 1 means "
      "a cheaper build. A counter ratio above 1 means fewer instructions or "
      "misses than clang.")
    w("")

    w("## Cases")
    for bench in benches:
        names = configs_of(bench)
        w("")
        w(f"### {bench}")
        w("")
        for config in names:
            w(f"- `{config}`: {kind(bench, config)}, `{what(bench, config)}`")
        w("")
        metrics = [m for m in REPORT_METRICS
                   if any((bench, c, m) in by for c in names)]
        timers = sorted({r["metric"] for r in rows if r["bench"] == bench
                         and r["metric"].startswith("time_")})
        metrics = metrics[:1] + timers + metrics[1:]
        w("| Metric | " + " | ".join(names) + " |")
        w("|---|" + "---|" * len(names))
        for metric in metrics:
            cells = []
            for config in names:
                row = by.get((bench, config, metric))
                if row is None:
                    cells.append("")
                    continue
                cell = fmt(row["median"])
                if config != "clang" and row.get("vs_clang") is not None:
                    cell += f" ({row['vs_clang']:.2f}x)"
                cells.append(cell)
            w(f"| {metric} | " + " | ".join(cells) + " |")
        w("")
        w("Medians, with the ratio to clang in parentheses.")

    (out / "report.md").write_text("\n".join(out_lines) + "\n")


def write_comparison(dirs, out):
    """Speedups of several runs side by side, for runs on other machines."""
    runs = []
    for d in dirs:
        env = json.loads((d / "env.json").read_text())
        rows = read_summary(d / "summary.csv")
        by = {(r["bench"], r["config"], r["metric"]): r for r in rows}
        runs.append((d, env, by))

    lines = []
    w = lines.append
    w("# SMR benchmark comparison")
    w("")
    w("| Run | Machine | Compiler | SMR commit |")
    w("|---|---|---|---|")
    for i, (d, env, _) in enumerate(runs, 1):
        machine = env.get("options", {}).get("note") or env.get("machine")
        dirty = " (dirty)" if env.get("smr_dirty") else ""
        w(f"| {i}: `{d.name}` | {machine} | {env.get('clang', '')} | "
          f"`{env.get('smr_commit', '')[:12]}`{dirty} |")
    w("")
    commits = {env.get("smr_commit") for _, env, _ in runs}
    compilers = {env.get("clang") for _, env, _ in runs}
    if len(commits) > 1 or any(env.get("smr_dirty") for _, env, _ in runs):
        w("**Warning:** the runs do not come from the same committed SMR, "
          "so a difference may come from the code and not the machine.")
        w("")
    if len(compilers) > 1:
        w("**Warning:** the runs use different compilers, so a difference "
          "may come from LLVM and not the machine.")
        w("")

    keys = sorted({(bench, config) for _, _, by in runs
                   for bench, config, metric in by
                   if metric == "wall" and config not in BASELINES})

    def pipeline(bench, config):
        for _, env, _ in runs:
            info = env.get("configs", {}).get(bench, {}).get(config)
            if info:
                return info.get("what", "")
        return ""

    for metric, title in (("time", "Speedup over clang"),
                          ("Ir", "Instructions, clang over configuration"),
                          ("D1mr", "First level cache read misses, clang "
                                   "over configuration")):
        if not any((b, c, metric) in by for b, c in keys
                   for _, _, by in runs):
            continue
        w(f"## {title}")
        w("")
        w("| Case | Configuration | Pipeline or flags | " +
          " | ".join(f"Run {i}" for i in range(1, len(runs) + 1)) + " |")
        w("|---|---|---|" + "---|" * len(runs))
        for bench, config in keys:
            cells = []
            for _, _, by in runs:
                row = by.get((bench, config, metric))
                if row is None and metric == "time":
                    row = by.get((bench, config, "wall"))
                if row is None:
                    cells.append("")
                    continue
                cell = fmt_ratio(row, "clang")
                state = row.get("status", "") or "ok"
                if metric == "time" and verdict(row):
                    cell += f", {verdict(row)}"
                if state != "ok":
                    cell += f", **{state}**"
                cells.append(cell)
            w(f"| {bench} | {config} | `{pipeline(bench, config)}` | " +
              " | ".join(cells) + " |")
        w("")
    (out / "comparison.md").write_text("\n".join(lines) + "\n")


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    parser.add_argument("benches", nargs="*", type=Path,
                        help="benchmark directories (default: every case "
                             "of benchmarks/micro, then every program of "
                             "benchmarks)")
    parser.add_argument("--runs", type=int, default=30)
    parser.add_argument("--warmup", type=int, default=3)
    parser.add_argument("--compile-runs", type=int, default=5)
    parser.add_argument("--all-units", action="store_true",
                        help="send every unit of a program through SMR, not "
                             "only the hot files of its units file")
    parser.add_argument("--program-runs", type=int,
                        help="timed runs of each program (default: its runs "
                             "file, or 10)")
    parser.add_argument("--configs", help="comma separated subset to run")
    parser.add_argument("--levels", default="O3",
                        help="comma separated optimization levels to build "
                             "every configuration at, such as O0,O1,O3 "
                             "(default: O3). A configuration at a level "
                             "other than -O3 is named <name>-<level>")
    parser.add_argument("--cpu", type=int,
                        help="pin the runs to this CPU with taskset")
    parser.add_argument("--perf", action="store_true",
                        help="also collect hardware counters with perf stat")
    parser.add_argument("--perf-runs", type=int, default=5)
    parser.add_argument("--cachegrind", action="store_true",
                        help="also count the instructions and simulated "
                             "cache misses of the kernel with Cachegrind")
    parser.add_argument("--caches", default=CACHES,
                        help="caches for Cachegrind to simulate, empty for "
                             "those of the CPU (default here: "
                             f"{CACHES or 'those of the CPU'})")
    parser.add_argument("--compare", type=Path, nargs="+", metavar="DIR",
                        help="only compare earlier runs, side by side, into "
                             "OUT/comparison.md")
    parser.add_argument("--rtol", type=float, default=0.0,
                        help="relative tolerance when comparing check= "
                             "values (for fast_math and vectorize)")
    parser.add_argument("--cflags", default="-O3 -ffp-contract=off")
    parser.add_argument("--cc", default="clang")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--bootstrap", type=int, default=2000)
    parser.add_argument("--note", default="",
                        help="free text for the report, such as the host "
                             "machine of a virtual machine")
    parser.add_argument("--report", type=Path, metavar="DIR",
                        help="only write DIR/report.md again from the "
                             "summary.csv and env.json of an earlier run")
    parser.add_argument("--resume", action="store_true",
                        help="keep the benchmarks that an earlier run into "
                             "the same --out finished, run the others")
    parser.add_argument("--out", type=Path,
                        default=REPO / "build" / "bench" /
                        datetime.datetime.now().strftime("%Y%m%d-%H%M%S"))
    args = parser.parse_args()
    args.out = args.out.resolve()
    args.levels = args.levels.split(",")
    for level in args.levels:
        if not re.fullmatch(r"O[0-3sz]", level):
            parser.error(f"--levels: {level} is not O0, O1, O2, O3, Os or Oz")
    if args.compare:
        args.out.mkdir(parents=True, exist_ok=True)
        write_comparison([d.resolve() for d in args.compare], args.out)
        print(f"comparison in {args.out / 'comparison.md'}", file=sys.stderr)
        return 0
    if args.report:
        write_report(args.report.resolve())
        print(f"report in {args.report.resolve() / 'report.md'}",
              file=sys.stderr)
        return 0

    # smr-cc runs smr: take the one of the default build when none is set up.
    if shutil.which("smr") is None and (REPO / "build" / "smr" / "smr").exists():
        os.environ["PATH"] = f"{REPO / 'build' / 'smr'}:{os.environ['PATH']}"

    benches = args.benches or [
        *sorted(p for p in MICRO.iterdir() if (p / "kernel.c").is_file()),
        *sorted(p.parent for p in MICRO.parent.glob("*/program.sh")),
        *sorted(p.parent for p in MICRO.parent.glob("*/*/program.sh"))]
    rng = random.Random(args.seed)
    rows, status, flag_configs, configs = [], {}, {}, {}
    try:
        if args.perf:
            check_perf()
        if shutil.which("smr") is None:
            raise BenchError("smr is not in PATH and build/smr/smr does not "
                             "exist: build it with scripts/docker-build.sh")
        if args.cachegrind and shutil.which("valgrind") is None:
            raise BenchError("--cachegrind: valgrind is not installed")
        if args.cpu is not None and shutil.which("taskset") is None:
            raise BenchError("--cpu: taskset is not installed")
        args.out.mkdir(parents=True, exist_ok=True)
    except BenchError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1

    # A benchmark that fails is reported and the others still run: one
    # broken download should not cost the results of everything else.
    failures = {}
    for path in benches:
        path = Path(path).resolve()
        if not path.is_dir():
            continue
        # Each finished benchmark is kept on disk, so a run that dies (the
        # machine sleeps, the container stops) goes on where it stopped.
        saved = args.out / path.name / "result.json"
        if args.resume and saved.is_file():
            data = json.loads(saved.read_text())
            rows += [tuple(r) for r in data["rows"]]
            status[path.name] = data["status"]
            flag_configs[path.name] = set(data["flags"])
            configs[path.name] = data["configs"]
            for config, reason in data.get("dropped", {}).items():
                failures[f"{path.name}/{config}"] = reason
            print(f"kept {path.name} from {saved}", file=sys.stderr)
            continue
        try:
            bench = (Program(path, args) if (path / "program.sh").is_file()
                     else Bench(path, args))
            print(f"building {bench.name}: {', '.join(bench.configs)}",
                  file=sys.stderr)
            bench.build(rows)
            print(f"running {bench.name}", file=sys.stderr)
            status[bench.name] = bench.run(rows, rng)
            flag_configs[bench.name] = {c for c in bench.configs
                                        if bench.base[c] in bench.flags}
            configs[bench.name] = bench.describe()
            for config, reason in getattr(bench, "dropped", {}).items():
                failures[f"{bench.name}/{config}"] = reason
            saved.write_text(json.dumps({
                "rows": [r for r in rows if r[0] == bench.name],
                "dropped": getattr(bench, "dropped", {}),
                "status": status[bench.name],
                "flags": sorted(flag_configs[bench.name]),
                "configs": configs[bench.name]}) + "\n")
        except BenchError as error:
            print(f"error: {error}", file=sys.stderr)
            failures[path.name] = str(error).splitlines()[0]
            rows[:] = [r for r in rows if r[0] != path.name]

    summary = summarize(rows, status, rng, args.bootstrap)
    write_csv(args.out / "raw.csv",
              ("bench", "config", "kind", "run", "metric", "value"), rows)
    columns = ["bench", "config", "metric", "n", "median", "lo", "hi"]
    for base in BASELINES:
        columns += [f"vs_{base}", f"vs_{base}_lo", f"vs_{base}_hi"]
    columns.append("status")
    write_csv(args.out / "summary.csv", columns,
              ([r.get(c) for c in columns] for r in summary))
    (args.out / "env.json").write_text(
        json.dumps(environment(args, configs, failures), indent=2) + "\n")
    write_report(args.out)

    print_table(summary, ("time", "wall", "maxrss_kb", "compile",
                          "text_bytes", "Ir", "D1mr", "DLmr", "cycles",
                          "instructions", "cache-misses",
                          "L1-dcache-load-misses"))
    # A global flag that breaks the result is a finding, a pattern that does
    # is a bug.
    bad = False
    for bench, by_config in status.items():
        for config, state in by_config.items():
            if state == "ok":
                continue
            is_flag = config in flag_configs[bench]
            kind = "note" if is_flag else "error"
            print(f"{kind}: {bench}/{config}: check= is {state}",
                  file=sys.stderr)
            bad |= not is_flag
    print(f"\nreport in {args.out / 'report.md'}", file=sys.stderr)
    return 1 if bad or failures else 0


if __name__ == "__main__":
    sys.exit(main())
