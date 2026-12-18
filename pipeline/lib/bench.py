#!/usr/bin/env python3
"""Benchmark sizing for run-benchmarks.sh: profile sizes + one measured rate -> job plan -> filled-in rules.

  bench.py plan --suite SUITE.json --files "a b c" [--set pricing|compare] [--repeats N] [job ...]
  bench.py render --job NAME --vars JSON < template > filled
  bench.py knee REPORT_DIR                       BENCH_CHAT_RATE from the stage reports of a gp-chat-sweep run
  bench.py                                       self-check
Inputs come from B_* environment variables (run-benchmarks.sh sets them).

Design: docs/superpowers/specs/2026-12-18-generic-benchmark-loads-design.md
"""
import ast, json, math, os, re, sys, zlib
from fractions import Fraction

REQUEST_TOKENS = 4256          # prefix-hit request: 4,000 in + 256 out = the cache one request displaces
MARGIN = 64                    # tokens kept free in a shape cell: BOS and re-tokenisation drift
# Load is sized from one measured number, the gp-chat rate at the knee (BENCH_CHAT_RATE), scaled to each job by
# request cost in input-token equivalents. The weights are the price list's current assumptions (token-pricing
# design: w = 4, c = 0.1); a wrong weight moves a job's knee inside the ladder, it does not break the run.
OUTPUT_WEIGHT = 4              # one output token costs this many uncached input tokens
CACHED_WEIGHT = 0.1            # one cached input token
CHAT_IN, CHAT_OUT = 1500, 300  # gp-chat's mean request: what BENCH_CHAT_RATE was measured with
RATE_LADDER = (0.5, 0.7, 0.85, 1.0, 1.15, 1.4)
USER_LADDER = (0.1, 0.25, 0.5, 0.75, 1.0, 1.25, 1.5)
SESSION_LADDER = (0.25, 0.5, 0.75, 1.0, 1.25)
RULE = re.compile(r"\$\{\{(.+?)\}\}")

# input -> (environment variable, what to do when it is missing; None = optional)
INPUTS = {
    "ctx": ("B_CTX", "no --max-model-len in the profile's modelserver.args: add it"),
    "pods": ("B_PODS", "no replica count: set modelserver.replicas in the profile"),
    "kv_tokens": ("B_KV_TOKENS", "no modelserver.kvCache.gpuTokens in the profile: deploy it, then copy the line "
                                 "'./deploy.sh <profile> --kv-cache' prints"),
    "kv_bytes": ("B_KV_BYTES", None),
    "cpu_bytes": ("B_CPU_BYTES", None),
    "workload_ctx": ("B_WORKLOAD_CTX", None),
    "chat_rate": ("B_CHAT_RATE", None),
    "chat_e2e": ("B_CHAT_E2E", None),
}


class Refuse(Exception):
    pass


def pow2_floor(x):
    return 1 << max(0, int(math.floor(math.log2(x)))) if x >= 1 else 1


def pow2_ceil(x):
    return 1 << max(0, int(math.ceil(math.log2(x)))) if x > 1 else 1


def sig3(x):
    return float(f"{x:.3g}")


# ---- inputs ---------------------------------------------------------------------------------------------------
def read_inputs(env):
    inp = {}
    for name, (var, fix) in INPUTS.items():
        v = env.get(var, "").strip()
        if not v:
            if fix:
                raise Refuse(fix)
            inp[name] = 0
            continue
        if not re.fullmatch(r"[0-9]+(\.[0-9]+)?", v) or float(v) <= 0:
            raise Refuse(f"{var}={v!r} is not a positive number")
        inp[name] = float(v) if "." in v else int(v)
    if inp["cpu_bytes"] and not inp["kv_bytes"]:
        raise Refuse("the deployment has a CPU KV tier but the profile has no modelserver.kvCache.bytesPerToken: "
                     "copy it from './deploy.sh <profile> --kv-cache'")
    inp["workload_ctx"] = inp["workload_ctx"] or inp["ctx"]
    inp["chat_e2e"] = inp["chat_e2e"] or 6             # seconds per gp-chat request at the knee, when not given
    return derive(inp)


def derive(inp):
    cap = dict(inp)
    cap["cpu_tokens"] = int(inp["cpu_bytes"] // inp["kv_bytes"]) if inp["cpu_bytes"] else 0
    cap["prefix_groups_hbm"] = inp["pods"] * pow2_floor(inp["kv_tokens"] / (8 * REQUEST_TOKENS))
    cap["prefix_groups_cpu"] = (inp["pods"] * pow2_floor((inp["kv_tokens"] + cap["cpu_tokens"] / 2) / REQUEST_TOKENS)
                                if cap["cpu_tokens"] else 0)
    cap["shared_prefix_len"] = min(6000, inp["ctx"] // 4)
    cap["shared_prefix_groups"] = pow2_ceil(1.5 * inp["kv_tokens"] / cap["shared_prefix_len"])
    return cap


def job_load(cap, ctx_in, new_in, out):
    """(req/s at the knee, seconds per request there), scaled from the measured gp-chat rate by request cost"""
    if not cap["chat_rate"]:
        raise Refuse("BENCH_CHAT_RATE is not set. Run the job gp-chat-sweep once on this deployment, read the highest "
                     "rate that met the latency limits from its report, and set BENCH_CHAT_RATE to it (req/s)")
    ratio = (new_in + CACHED_WEIGHT * (ctx_in - new_in) + OUTPUT_WEIGHT * out) / (CHAT_IN + OUTPUT_WEIGHT * CHAT_OUT)
    return cap["chat_rate"] / ratio, cap["chat_e2e"] * ratio


# ---- job plan -------------------------------------------------------------------------------------------------
def shape_cells(cap, pairs):
    """[[fraction, output], ...] -> [(job name, input, output)], cells that do not fit the context dropped"""
    cells = []
    for frac, out in pairs:
        i = int(cap["ctx"] * Fraction(str(frac)))
        if i < 16 or i + int(out) + MARGIN > cap["ctx"]:
            print(f"bench: shape cell {frac} x {out} does not fit a context of {cap['ctx']}: skipped", file=sys.stderr)
            continue
        cells.append((f"shape-{i}x{out}", i, int(out)))
    return cells


def shape_vars(job, i, o, repeat):
    return {"input": i, "output": o, "stage_duration": 300 if o >= 1024 else 180,
            "seed": zlib.crc32(f"{job}:{repeat}".encode()) % 2**31}


def plan(cap, suite, files, set_name, repeats, named):
    """-> [(job, template, repeat, cold, vars)]"""
    shape = suite.get("shape", {})
    fit, check = shape_cells(cap, shape.get("fit", [])), shape_cells(cap, shape.get("check", []))
    cold = suite.get("cold", [])
    need = suite.get("min_context", {})
    small = [f for f in files if any(cap["ctx"] < n and (f == k or f.startswith(k + "-")) for k, n in need.items())]
    if small:
        print(f"bench: left out, the context of {cap['ctx']} is too short for them: {' '.join(small)}", file=sys.stderr)
    usable = [f for f in files if f != "shape" and f not in small
              and not (f.endswith("-cpu") and f.startswith("prefix-hit") and not cap["cpu_tokens"])]

    def is_cold(job):
        return int(job in cold or any(job.startswith(g + "-") for g in cold))

    def expand(entry):
        if entry == "shape":
            return [(j, "shape", i, o) for j, i, o in fit + check]
        if entry in usable:
            return [(entry, entry, None, None)]
        group = [(f, f, None, None) for f in usable if f.startswith(entry + "-")]
        if not group and entry not in files:
            raise Refuse(f"suite.yaml names '{entry}', but there is no {entry}.yaml or {entry}-*.yaml in the folder")
        return group

    runs = []

    def add(job, tpl, i, o, rep):
        v = shape_vars(job, i, o, rep) if tpl == "shape" else {"seed": zlib.crc32(f"{job}:{rep}".encode()) % 2**31}
        runs.append((job, tpl, rep, is_cold(job), v))

    if named:
        for n in named:
            m = re.fullmatch(r"shape-(\d+)x(\d+)", n)
            if m and "shape" in files:
                i, o = int(m[1]), int(m[2])
                if i + o + MARGIN > cap["ctx"]:
                    raise Refuse(f"{n}: {i} + {o} tokens do not fit the context of {cap['ctx']}")
                jobs = [(n, "shape", i, o)]
            elif n in files and n != "shape":
                if n not in usable:
                    raise Refuse(f"{n} cannot run here: it needs a CPU KV tier or a longer context (suite.yaml min_context)")
                jobs = [(n, n, None, None)]
            else:
                raise Refuse(f"no job '{n}': not a file of the folder, and not shape-<input>x<output>")
            for rep in range(1, repeats + 1):
                for j in jobs:
                    add(*j, rep)
        return runs
    sets = suite.get("sets", {})
    if set_name not in sets:
        raise Refuse(f"no job set '{set_name}' in suite.yaml (it has: {', '.join(sets) or 'none'})")
    for entry in sets[set_name]:
        for j in expand(entry):
            add(*j, 1)
    rep_spec = suite.get("repeat", {})
    again = ([(j, "shape", i, o) for j, i, o in fit] if rep_spec.get("shape") == "fit" else []) + \
            [(j, j, None, None) for j in rep_spec.get("jobs", []) if j in usable]
    first = {r[0] for r in runs}
    for rep in range(2, repeats + 1):
        for j in again:
            if j[0] in first:
                add(*j, rep)
    return runs


# ---- rules ----------------------------------------------------------------------------------------------------
ALLOWED = (ast.Expression, ast.BinOp, ast.UnaryOp, ast.Call, ast.Name, ast.Load, ast.Constant, ast.keyword, ast.List,
           ast.Tuple, ast.IfExp, ast.Compare, ast.operator, ast.unaryop, ast.cmpop)
if sys.version_info < (3, 8):   # older Python parses a number as ast.Num, not ast.Constant
    ALLOWED += (ast.Num,)


def fmt(v):
    if isinstance(v, (list, tuple)):
        return "[" + ", ".join(fmt(x) for x in v) + "]"
    if isinstance(v, dict):
        return "{" + ", ".join(f"{k}: {fmt(x)}" for k, x in v.items()) + "}"
    if isinstance(v, float):
        return str(int(v)) if v == int(v) else f"{v:.6g}"
    return str(v)


def render(text, cap, job_vars, where="<template>"):
    biggest = {"requests": 0, "level": 0}

    def rate_stages(input, output, cached=0, duration=180):
        rate, _ = job_load(cap, input, input * (1 - cached), output)
        rates = []
        for f in RATE_LADDER:
            r = max(sig3(rate * f), 0.001)
            if r not in rates:
                rates.append(r)
        stages = [{"rate": sig3(min(0.2, rates[0] / 2)), "duration": 120}] + [{"rate": r, "duration": duration} for r in rates]
        biggest["requests"] = max(biggest["requests"], math.ceil(max(s["rate"] * s["duration"] for s in stages)))
        return stages

    def levels(ctx_in, new_in, output, think, ladder, base, fractions):
        rate, e2e = job_load(cap, ctx_in, new_in, output)
        users = rate * (e2e + think)
        out = list(base or [])
        for f in (fractions or ladder):
            n = max(1, round(users * f))
            if n not in out and (not base or n > max(base)):
                out.append(n)
        biggest["level"] = max(biggest["level"], max(out))
        return sorted(out)

    def user_stages(ctx_in, new_in, output, think, per_user, base=None, fractions=None):
        lv = levels(ctx_in, new_in, output, think, USER_LADDER, base, fractions)
        biggest["requests"] = max(biggest["requests"], per_user * max(lv))
        return [{"concurrency_level": n, "num_requests": per_user * n} for n in lv]

    def session_stages(ctx_in, new_in, output, think, duration=600):
        return [{"concurrent_sessions": n, "duration": duration}
                for n in levels(ctx_in, new_in, output, think, SESSION_LADDER, None, None)]

    names = dict(cap, **job_vars, rate_stages=rate_stages, user_stages=user_stages, session_stages=session_stages,
                 pow2_floor=pow2_floor, pow2_ceil=pow2_ceil, ceil=math.ceil, floor=math.floor, min=min, max=max, round=round)

    def evaluate(expr, line):
        try:
            tree = ast.parse(expr.strip(), mode="eval")
            for node in ast.walk(tree):
                if not isinstance(node, ALLOWED) or (isinstance(node, ast.Call) and not isinstance(node.func, ast.Name)):
                    raise Refuse(f"'{type(node).__name__}' is not allowed in a rule")
                if isinstance(node, ast.Name) and node.id not in names and node.id not in ("max_stage_requests", "max_level"):
                    raise Refuse(f"unknown name '{node.id}'")
            # eval is safe here: the tree was just checked against ALLOWED (arithmetic, names from `names`, calls
            # of those names; no attributes, subscripts, strings-as-code or builtins), and rules come from repo files.
            scope = dict(names, max_stage_requests=biggest["requests"], max_level=biggest["level"])
            return fmt(eval(compile(tree, where, "eval"), {"__builtins__": {}}, scope))
        except Refuse as e:
            raise Refuse(f"{where}:{line}: ${{{{{expr}}}}}: {e}")
        except Exception as e:                           # syntax error, wrong arguments, division by zero
            raise Refuse(f"{where}:{line}: ${{{{{expr}}}}}: {type(e).__name__}: {e}")

    lines = text.split("\n")
    # stage helpers first: they set max_stage_requests / max_level for the other rules of the file
    for stages_pass in (True, False):
        for n, line in enumerate(lines):
            if line.lstrip().startswith("#"):
                continue
            lines[n] = RULE.sub(lambda m: evaluate(m[1], n + 1) if ("_stages(" in m[1]) == stages_pass else m[0], line)
    return "\n".join(lines)


# ---- knee ---------------------------------------------------------------------------------------------------
def knee(folder, ttft_max=3.0, tpot_max=0.5):
    """Prints each stage of an inference-perf report folder against the Standard tier's limits (p90 TTFT <= 3 s,
    p90 TPOT <= 500 ms, failures <= 1%, the rate asked for reached), and the last stage that meets them."""
    import glob
    num = lambda f: int(re.findall(r"stage_(\d+)_", f)[-1])
    files = sorted(glob.glob(os.path.join(folder, "stage_*_lifecycle_metrics.json")), key=num)
    if not files:
        raise Refuse(f"no stage_*_lifecycle_metrics.json in {folder}: copy the report folder of the run there first")
    best = None
    print("%-6s %8s %8s %7s %9s %9s %8s" % ("stage", "asked", "got", "failed", "p90 TTFT", "p90 TPOT", "mean s"))
    for f in files:
        d = json.load(open(f))
        s, lat, ok, bad = d["load_summary"], d["successes"]["latency"], d["successes"]["count"], d["failures"]["count"]
        ttft, tpot, e2e = lat["time_to_first_token"]["p90"], lat["time_per_output_token"]["p90"], lat["request_latency"]["mean"]
        good = (ttft <= ttft_max and tpot <= tpot_max and bad <= 0.01 * (ok + bad)
                and s["achieved_rate"] >= 0.95 * s["requested_rate"])
        if good:
            best = (s["requested_rate"], e2e)
        print("%-6d %8.1f %8.1f %7d %9.2f %9.3f %8.1f  %s" % (num(f), s["requested_rate"], s["achieved_rate"], bad,
                                                            ttft, tpot, e2e, "ok" if good else "over"))
    print("BENCH_CHAT_RATE=%.3g\nBENCH_CHAT_E2E=%.2g" % best if best else "no stage met the limits")
    if best and best[0] == json.load(open(files[-1]))["load_summary"]["requested_rate"]:
        print("the last stage still meets the limits: the real knee is higher than this", file=sys.stderr)


# ---- command line ---------------------------------------------------------------------------------------------
def opts(argv, flags=()):
    o, rest, i = {}, [], 0
    while i < len(argv):
        a = argv[i]
        if a in flags:
            o[a[2:]] = True
        elif a.startswith("--"):
            o[a[2:]] = argv[i + 1]; i += 1
        else:
            rest.append(a)
        i += 1
    return o, rest


def main(argv):
    if not argv:
        return self_check()
    cmd, (o, rest) = argv[0], opts(argv[1:])
    try:
        if cmd == "knee":
            return knee(rest[0] if rest else ".")
        cap = read_inputs(os.environ)
        if cmd == "plan":
            runs = plan(cap, json.load(open(o["suite"])), o.get("files", "").split(),
                        o.get("set", "pricing"), int(o.get("repeats", 1)), rest)
            for job, tpl, rep, cold, v in runs:
                print("\t".join([job, tpl, str(rep), str(cold), json.dumps(v)]))
        elif cmd == "render":
            sys.stdout.write(render(sys.stdin.read(), cap, json.loads(o.get("vars", "{}")), o.get("job", "<template>")))
        else:
            raise Refuse(f"unknown command '{cmd}'")
    except Refuse as e:
        print(f"bench: {e}", file=sys.stderr)
        sys.exit(1)


# ---- self-check -----------------------------------------------------------------------------------------------
def self_check():
    near = lambda got, want, tol=0.01: abs(got - want) <= tol * want
    qwen_env = {"B_CTX": "65536", "B_PODS": "8", "B_KV_TOKENS": "841183", "B_KV_BYTES": "35511",
                "B_CPU_BYTES": "107374182400", "B_CHAT_RATE": "75"}
    qwen = read_inputs(qwen_env)
    assert (qwen["prefix_groups_hbm"], qwen["prefix_groups_cpu"], qwen["shared_prefix_groups"]) == (128, 4096, 256), qwen
    assert qwen["cpu_tokens"] == 3023687, qwen["cpu_tokens"]
    suite = {"shape": {"fit": [[f, o] for f in ("1/128", "1/16", "1/4", "3/4") for o in (128, 512, 2048)],
                       "check": [["1/32", 1024], ["1/8", 1536], ["3/8", 256]]},
             "sets": {"pricing": ["gp-chat", "gp-heavy-tail", "gp-multiturn", "gp-shared-prefix", "agentic-replay",
                                  "voicebot-replay", "prefix-hit", "shape"],
                      "compare": ["gp-chat", "gp-heavy-tail", "gp-multiturn", "gp-shared-prefix", "agentic-replay",
                                  "voicebot-replay"]},
             "cold": ["gp-multiturn", "gp-shared-prefix", "agentic-replay", "voicebot-replay", "prefix-hit"],
             "repeat": {"shape": "fit", "jobs": ["prefix-hit-0-none", "prefix-hit-50-cpu", "prefix-hit-90-cpu"]}}
    files = ["agentic-replay", "gp-chat", "gp-chat-sweep", "gp-heavy-tail", "gp-multiturn", "gp-shared-prefix",
             "prefix-hit-0-none", "prefix-hit-50-cpu", "prefix-hit-50-hbm", "prefix-hit-90-cpu", "prefix-hit-90-hbm",
             "shape", "voicebot-replay"]
    grid = [int(65536 * Fraction(f)) for f in ("1/128", "1/64", "1/32", "1/16", "1/8", "1/4", "3/8", "3/4")]
    assert grid == [512, 1024, 2048, 4096, 8192, 16384, 24576, 49152], grid

    # job plan: 26 runs, 9 of them cold, then 15 per repeat pass
    runs = plan(qwen, suite, files, "pricing", 3, [])
    first = [r for r in runs if r[2] == 1]
    assert len(first) == 26 and sum(r[3] for r in first) == 9, (len(first), sum(r[3] for r in first))
    assert len(runs) == 26 + 2 * 15, len(runs)
    assert [r[0] for r in first if r[1] == "shape"][:3] == ["shape-512x128", "shape-512x512", "shape-512x2048"]
    assert len(plan(qwen, suite, files, "compare", 1, [])) == 6
    assert "gp-chat-sweep" not in {r[0] for r in runs}
    seeds = {(r[0], r[2]): r[4]["seed"] for r in runs if r[1] == "shape"}
    assert len({seeds["shape-512x128", 1], seeds["shape-512x128", 2], seeds["shape-4096x128", 1], seeds["shape-4096x128", 2]}) == 4
    assert [r[0] for r in plan(qwen, suite, files, "pricing", 1, ["shape-1024x256", "gp-chat"])] == ["shape-1024x256", "gp-chat"]

    # load: gp-chat gets the measured rate back; other jobs scale by request cost; cached input is cheap
    assert near(job_load(qwen, 1500, 1500, 300)[0], 75) and near(job_load(qwen, 1500, 1500, 300)[1], 6)
    assert near(job_load(qwen, 49152, 49152, 128)[0], 75 * 2700 / (49152 + 4 * 128))
    assert job_load(qwen, 4000, 400, 256)[0] > 2 * job_load(qwen, 4000, 4000, 256)[0]
    stages = render("${{ rate_stages(1500, 300) }}", qwen, {})
    assert "{rate: 75, duration: 180}" in stages and "{rate: 37.5, " in stages and "{rate: 105, " in stages, stages
    users = [int(x) for x in re.findall(r"concurrency_level: (\d+)", render("${{ user_stages(ctx_in=4500, new_in=600, output=400, think=9, per_user=20) }}", qwen, {}))]
    assert users == sorted(users) and len(users) == 7 and near(users[4], 75 * 6 + 75 * 2700 / 2590 * 9, 0.02), users
    # no measured rate: sizes still fill in, a stage rule names what to do
    no_rate = read_inputs({k: v for k, v in qwen_env.items() if k != "B_CHAT_RATE"})
    assert render("a: ${{ min(8000, ctx // 2) }}", no_rate, {}) == "a: 8000"
    try:
        render("${{ rate_stages(1500, 300) }}", no_rate, {}); raise AssertionError("no rate")
    except Refuse as e:
        assert "gp-chat-sweep" in str(e), e

    # rules
    out = render("a: ${{ prefix_groups_cpu }}\nb: ${{ ceil(max_stage_requests / prefix_groups_cpu) }}\n"
                 "# c: ${{ nonsense }}\nstages: ${{ rate_stages(4000, 256, cached=0.5) }}\n", qwen, {})
    assert out.startswith("a: 4096\nb: ") and "# c: ${{ nonsense }}" in out and "stages: [{rate: " in out, out
    assert int(out.split("\n")[1][3:]) >= 1
    for bad in ("${{ nonsense + 1 }}", "${{ ctx.__class__ }}", "${{ ctx + }}", "${{ __import__('os') }}", "${{ ctx / 0 }}"):
        try:
            render("x: 1\ny: " + bad, qwen, {}, where="t.yaml"); raise AssertionError(bad)
        except Refuse as e:
            assert "t.yaml:2" in str(e), e
    # Review Focus 3: a slow deployment still gets positive, distinct rates
    slow = read_inputs(dict(qwen_env, B_CHAT_RATE="0.01"))
    rates = re.findall(r"rate: ([0-9.e-]+)", render("${{ rate_stages(49152, 2048) }}", slow, {}))
    assert len(rates) == len(set(rates)) and all(float(x) > 0 for x in rates), rates

    # Review Focus 1: no CPU tier -> no cpu prefix-hit jobs, no division by zero
    no_tier = read_inputs({k: v for k, v in qwen_env.items() if k not in ("B_CPU_BYTES", "B_KV_BYTES")})
    assert no_tier["cpu_tokens"] == 0 and no_tier["prefix_groups_cpu"] == 0
    p = plan(no_tier, suite, files, "pricing", 3, [])
    assert not [r for r in p if r[0].endswith("-cpu")] and len([r for r in p if r[2] == 1]) == 24
    # Review Focus 2: cells that do not fit the context are dropped
    tiny = read_inputs(dict(qwen_env, B_CTX="2048"))
    assert [c[0] for c in shape_cells(tiny, [["1/128", 128], ["3/4", 2048], ["3/4", 128]])] == ["shape-16x128", "shape-1536x128"]
    c8k = read_inputs(dict(qwen_env, B_CTX="8192"))
    assert "shape-6144x2048" not in [c[0] for c in shape_cells(c8k, suite["shape"]["fit"])]            # exact fit: no room for BOS
    p8k = {r[0] for r in plan(c8k, dict(suite, min_context={"voicebot-replay": 32768, "prefix-hit": 8192}), files, "pricing", 1, [])}
    assert "voicebot-replay" not in p8k and "prefix-hit-0-none" in p8k and "gp-chat" in p8k, p8k
    # missing inputs name the fix
    for var in ("B_CTX", "B_PODS", "B_KV_TOKENS"):
        try:
            read_inputs({k: v for k, v in qwen_env.items() if k != var}); raise AssertionError(var)
        except Refuse as e:
            assert "profile" in str(e), e
    print("bench.py self-check ok")


if __name__ == "__main__":
    main(sys.argv[1:])
