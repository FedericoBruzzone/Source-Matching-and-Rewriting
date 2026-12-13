#!/usr/bin/env python3
"""Generate one benchmark directory per PolyBench kernel.

For each kernel this writes benchmarks/polybench/<kernel>/ with:

  program.sh   calls ../polybench.sh with the path of the kernel
  <name>.pat   one per pipeline in PIPELINES: one pattern per loop nest of the
               kernel function, the nest copied from the preprocessed source,
               so a pattern is the code of the kernel and nothing chosen by
               hand
  units        the file of the kernel, the only one that goes through SMR
  runs, rtol   the number of timed runs and the tolerance of the checks

A pattern matches one loop nest (the matcher takes the first operation with
regions of a pattern), so a kernel with several nests gets several patterns,
each with all the parameters and local variables of the kernel.

Run it in the development image, from the repository root, after
`benchmarks/polybench/polybench.sh` has prepared the sources once:

  python3 benchmarks/polybench/generate.py build/bench-cache/polybench-src
"""

import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
PIPELINES = {
    "vectorize": "vectorize",
    "tiling": "tiling(32)",
    "tiling-vectorize": "tiling(32), vectorize",
    "fast_math": "fast_math",
}
RUNS = 3
RTOL = "1e-6"


def preprocess(src, kernel):
    name = Path(kernel).name
    return subprocess.run(
        ["clang", "-E", "-P", "-DLARGE_DATASET", "-DPOLYBENCH_TIME",
         "-I", f"{src}/utilities", "-I", f"{src}/{kernel}",
         f"{src}/{kernel}/{name}.c"],
        check=True, capture_output=True, text=True).stdout


def balanced(text, pos, open_char, close_char):
    """The index after the bracket that closes the one at pos."""
    depth = 0
    for i in range(pos, len(text)):
        if text[i] == open_char:
            depth += 1
        elif text[i] == close_char:
            depth -= 1
            if depth == 0:
                return i + 1
    raise ValueError(f"unbalanced {open_char} at {pos}")


def skip_space(text, pos):
    while pos < len(text) and text[pos].isspace():
        pos += 1
    return pos


def statement(text, pos):
    """The end of the C statement that starts at pos."""
    pos = skip_space(text, pos)
    if text.startswith("{", pos):
        return balanced(text, pos, "{", "}")
    keyword = re.match(r"(for|while|if)\b", text[pos:])
    if keyword:
        header = text.index("(", pos)
        end = statement(text, balanced(text, header, "(", ")"))
        if keyword.group(1) == "if":
            after = skip_space(text, end)
            if re.match(r"else\b", text[after:]):
                end = statement(text, after + 4)
        return end
    return text.index(";", pos) + 1


def kernel_function(code, name):
    match = re.search(r"void\s+kernel_" + re.escape(name.replace("-", "_")) +
                      r"\s*\(", code)
    if match is None:
        raise ValueError(f"no kernel function for {name}")
    params_start = code.index("(", match.start())
    params_end = balanced(code, params_start, "(", ")")
    body_start = code.index("{", params_end)
    body_end = balanced(code, body_start, "{", "}")
    return (code[params_start:params_end],
            code[body_start + 1:body_end - 1])


def shape(nest):
    """A nest with its names numbered in order and no layout."""
    names = {}
    tokens = re.findall(r"[A-Za-z_]\w*|[^\s{}]", nest)
    return tuple(names.setdefault(t, f"v{len(names)}")
                 if re.match(r"[A-Za-z_]", t) and t != "for" else t
                 for t in tokens)


def split_body(body):
    """The local declarations and the top level loop nests of a body."""
    decls, nests, pos = [], [], 0
    while True:
        pos = skip_space(body, pos)
        if pos >= len(body):
            return decls, nests
        if body.startswith("#", pos):
            pos = body.index("\n", pos)
            continue
        end = statement(body, pos)
        text = body[pos:end].strip()
        # A pattern matches every copy of its nest up to the names, and two
        # patterns that match the same code make SMR abort (deriche repeats
        # one nest with another coefficient).
        if re.match(r"for\b", text) and shape(text) not in map(shape, nests):
            nests.append(text)
        elif re.match(r"(int|double|float|long|unsigned|char)\b", text):
            decls.append(text)
        pos = end


def main():
    src = Path(sys.argv[1]).resolve()
    kernels = [line.strip().lstrip("./").rsplit("/", 1)[0]
               for line in (src / "utilities" / "benchmark_list").read_text()
               .splitlines() if line.strip()]
    for kernel in kernels:
        name = Path(kernel).name
        params, body = kernel_function(preprocess(src, kernel), name)
        decls, nests = split_body(body)
        out = HERE / name
        out.mkdir(exist_ok=True)
        for file, pipeline in PIPELINES.items():
            patterns = []
            for i, nest in enumerate(nests):
                patterns.append(
                    f"c {{\nvoid nest_{i}{params}\n{{\n" +
                    "".join(f"  {d}\n" for d in decls) +
                    f"  {nest}\n}}\n}} [{pipeline}]\n")
            (out / f"{file}.pat").write_text("\n".join(patterns))
        (out / "program.sh").write_text(
            "#!/usr/bin/env bash\n"
            f"exec \"$(dirname \"$0\")/../polybench.sh\" {kernel} \"$@\"\n")
        (out / "program.sh").chmod(0o755)
        (out / "units").write_text(f"*{name}.c\n")
        (out / "runs").write_text(f"{RUNS}\n")
        (out / "rtol").write_text(f"{RTOL}\n")
        print(f"{name}: {len(nests)} loop nests")


if __name__ == "__main__":
    main()
