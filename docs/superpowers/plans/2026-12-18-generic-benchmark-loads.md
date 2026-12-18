# Generic Benchmark Loads Implementation Plan

> **Partly superseded (2026-12-18):** the capacity model, the decode probe and the capacity file in this plan were
> replaced by one measured rate (`BENCH_CHAT_RATE`). See "Changed after the first cluster run" in the spec and
> `pipeline/docs/benchmarking.md`.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One folder of inference-perf workloads (`benchmarks/generic/`) whose sizes are rules, filled in per deployment by `pipeline/run-benchmarks.sh`, so a new model needs only a profile.

**Architecture:** `pipeline/lib/bench.py` (stdlib Python) turns profile inputs into a capacity file, expands `suite.yaml` into a job plan, and evaluates `${{ ... }}` rules in workload files. `run-benchmarks.sh` gathers the inputs, calls it, and keeps doing the cluster work (reset, apply, wait, logs).

**Tech Stack:** bash, python3 stdlib, `yq` (already bundled in `pipeline/yq/`), `kubectl`, inference-perf v0.7.1.

**Spec:** `docs/superpowers/specs/2026-12-18-generic-benchmark-loads-design.md`

## Global Constraints

- No new tools or Python packages. `bench.py` reads `suite.yaml` through `yq -o=json`, handed in by the runner.
- inference-perf v0.7.1 schema: no unknown keys in a rendered config.
- A missing input stops the run and names the fix; no defaults for `ctx`, `kv_tokens`, `max_seqs`, `prefill_tps`.
- `benchmarks/manual/` must render exactly as before (no `suite.yaml`, no rules: every file, reset before every job).
- Results path: `inference-perf/<model>/<plan>/<run date>/<job>/{timestamp}`.
- No commits unless the owner asks (owner's standing rule; overrides this skill's commit steps).

## Review Focus

1. A profile without a CPU tier: `cpu_tokens` is 0, the `prefix-hit-*-cpu` jobs are dropped from the plan, nothing divides by zero. Test in Task 1.
2. A shape cell that does not fit (`input + output > ctx`) or a grid input that rounds to 0 on a tiny context: dropped with a log line, never rendered. Test in Task 1.
3. A computed rate below what inference-perf can run (long input, slow model): stages stay > 0 and distinct. Test in Task 1.
4. A profile change after `capacity.json` exists: refused with the differing inputs and `--recalc` named. Test in Task 1.
5. A rule with an unknown name or a syntax error: refused with file and line, never passed through as text. Test in Task 1.

---

### Task 1: `pipeline/lib/bench.py`

**Files:** Create `pipeline/lib/bench.py`.

**Interfaces (produced):**

- `python3 lib/bench.py capacity --out FILE [--recalc]`: inputs from the environment (`B_CTX`, `B_PODS`, `B_KV_TOKENS`, `B_KV_BYTES`, `B_CPU_BYTES`, `B_MAX_SEQS`, `B_PREFILL_TPS`, `B_TPOT`, `B_TPOT_SOURCE`, `B_WORKLOAD_CTX`, `B_RATE_SCALE`). Writes `{inputs, sources, derived}`. If FILE exists: same inputs → keep (exit 0); different → exit 1 listing each difference and naming `--recalc`. `B_TPOT` empty and FILE exists → reuse the file's `tpot`. `B_TPOT` empty and no FILE → exit 3 (the runner probes, then calls again).
- `python3 lib/bench.py plan --capacity FILE --suite SUITE.json [--set pricing|compare] [--repeats N] [job ...]`: one line per run, tab-separated: `job`, `template`, `repeat` (1-based), `cold` (0/1), `vars` (JSON: `input`, `output`, `seed` for shape jobs, else `{}`). Order: the set's order, pass 1 complete, then repeat passes.
- `python3 lib/bench.py render --capacity FILE --job NAME --repeat N --vars JSON < template > filled`: evaluates every `${{ ... }}`; exit 1 with `file:line` on an unknown name or bad expression.
- `python3 lib/bench.py` with no arguments: self-check, prints `bench.py self-check ok`.

Names available to rules: the inputs (`ctx`, `pods`, `kv_tokens`, `cpu_tokens`, `max_seqs`, `prefill_tps`, `tpot`, `workload_ctx`), per-file helpers `rate_stages`, `user_stages`, `session_stages`, `max_stage_requests`, the prefix counts `prefix_groups_hbm`, `prefix_groups_cpu`, `shared_prefix_len`, `shared_prefix_groups`, job variables `input`, `output`, `seed`, `stage_duration`, and `pow2_floor`, `pow2_ceil`, `ceil`, `floor`, `min`, `max`, `round`.

- [ ] **Step 1: Self-check first** (in `__main__`, fails until the functions exist):
  - Qwen tiered inputs (`ctx` 65536, `pods` 8, `kv_tokens` 841183, `kv_bytes` 35511, `cpu_bytes` 107374182400, `max_seqs` 64, `prefill_tps` 35000, `tpot` 0.02): `prefix_groups_hbm == 128`, `prefix_groups_cpu == 4096`, `shared_prefix_groups == 256`, grid inputs `[512, 1024, 2048, 4096, 8192, 16384, 24576, 49152]`, 15 default cells, 12 fit cells.
  - Qwen `shape-49152x128`: `rate` within 5% of `8 * 35000 / 49152`.
  - The three Gemma rows of the 2026-11-30 design within 30% (R 6, K 300000, P 5287, S 56; fixed 10k/2k T 0.09 → c_max ≈ 150, rate ≈ 0.88; shared-prefix 12.5k/1,024 T 0.10 → ≈ 1.2; ShareGPT 400/200 T 0.07 → ≈ 24).
  - Review Focus 1–5 as assertions.
  - Two shape cells and two repeats of one cell get four different seeds.
  - `plan` for the pricing set: 26 runs in pass 1, 15 more per repeat pass, `cold` set on 9 of the 26.
- [ ] **Step 2: Run** `python3 pipeline/lib/bench.py`. Expected: fails (nothing implemented).
- [ ] **Step 3: Implement.** Capacity model exactly as the spec's block, including `rate = min(c_max / e2e, pods * prefill_tps / new_in)`. `rate_stages` fractions `{0.5, 0.7, 0.85, 1.0, 1.15, 1.4}` after one 0.2 req/s, 120 s stage; rates rounded to 3 significant digits and de-duplicated. Rules evaluated with `eval(expr, {"__builtins__": {}}, names)` after rejecting `__`, attribute access and anything but names, numbers, operators, calls, keywords, lists (walk the `ast`). `max_stage_requests` is filled from the largest stage a helper produced for that file, so helpers are evaluated before other rules of the same file. Seed: `zlib.crc32(f"{job}:{repeat}".encode()) % 2**31`.
- [ ] **Step 4: Run** `python3 pipeline/lib/bench.py`. Expected: `bench.py self-check ok`.

### Task 2: `benchmarks/generic/`

**Files:** Create the 12 workload files, `shape.yaml`, `suite.yaml`, `README.md` under `benchmarks/generic/`, from the `benchmarks/qwen/` files; delete `benchmarks/qwen/`.

- [ ] **Step 1:** Copy the six workloads, five prefix-hit files and `gp-chat-sweep.yaml` from `benchmarks/qwen/`; replace every per-model number with its rule from the spec's "Workload rules" table; headers describe the rule, not Qwen's value. Model name and tokenizer path stay as placeholders the runner already rewrites (`<MODEL>`, `<MODEL_GCS_URI>`).
- [ ] **Step 2:** `shape.yaml` from `shape-4096x256.yaml` with `${{ input }}`, `${{ output }}`, `${{ seed }}`, `stages: ${{ rate_stages(input, output, duration=stage_duration) }}`; the job name stays a placeholder (`<JOB>`) the runner fills.
- [ ] **Step 3:** `suite.yaml` exactly as in the spec (shape inputs, outputs, default cells, `sets`, `cold`, `repeat`).
- [ ] **Step 4:** Delete `benchmarks/qwen/` (untracked, superseded) once Task 3's dry run reproduces its numbers.

### Task 3: `pipeline/run-benchmarks.sh`

**Files:** Modify `pipeline/run-benchmarks.sh`, `pipeline/lib/env.sh`, `pipeline/envs/example.env`.

**Interfaces (consumed):** Task 1's three commands.

- [ ] **Step 1:** Arguments: `<profile> <plan> <jobs dir> [--set pricing|compare] [--recalc] [--dry-run] [job ...]`; `<plan>` matches `^[a-z0-9-]+$`.
- [ ] **Step 2:** Inputs from `./deploy.sh <profile> --env` and `--dry-run` (render): `ctx`, `max_seqs` from `MS_ARGS_JSON`; `pods` from `MS_REPLICAS` or the render; `KV_GPU_TOKENS`, `KV_BYTES_PER_TOKEN`; `cpu_bytes_to_use` and `peakPrefillThroughput` grepped from the render. Refuse P/D and wide-EP (a LeaderWorkerSet or `llm-d.ai/role` label in the render) and each missing input, naming the fix.
- [ ] **Step 3:** Capacity: call `bench.py capacity`; on exit 3 run the `tpot` probe (two `max_tokens` values, three calls each, median, `× BENCH_TPOT_FACTOR` default 1.8) and call again. `--dry-run` without `BENCH_TPOT` or a capacity file: refuse.
- [ ] **Step 4:** Folders with `suite.yaml`: job list from `bench.py plan`; each run rendered by `bench.py render`, then the existing placeholder substitutions. Folders without: today's behaviour, unchanged.
- [ ] **Step 5:** Reset per run: `BENCH_RESET` `redeploy` (default) / `pods` / `none` / `always`; only before `cold` runs unless `always`; never before the first run when the deployment is freshly deployed by this script.
- [ ] **Step 6:** Record: copy `<job>.r<n>.yaml`, `<job>.r<n>.log` and `capacity.json` to `gs://$BENCH_BUCKET/inference-perf/<model>/<plan>/<run date>/_run/` when `gcloud` exists; else warn once.
- [ ] **Step 7:** New settings in `ENV_SETTINGS` and `envs/example.env`: `BENCH_TPOT`, `BENCH_TPOT_FACTOR`, `BENCH_RATE_SCALE`, `BENCH_RESET`, `BENCH_REPEATS`, `BENCH_WORKLOAD_CONTEXT`, `BENCH_CAPACITY_FILE`; drop `BENCH_REDEPLOY`.
- [ ] **Step 8: Verify.** `BENCH_TPOT=0.02 ./run-benchmarks.sh profiles/qwen3.6-35b-a3b-tiered-g4-384-gke.yaml tiered ../benchmarks/generic --dry-run`: 56 rendered runs (26 + 2 × 15), no `${{` or `<...>` left outside comments, YAML parses, prefix counts 128 / 4096, shape inputs as in Task 1. Stub-`kubectl` loop run as before: done, failed, resume, resets only before cold jobs.

### Task 4: tests and docs

**Files:** Modify `pipeline/test.sh`, `pipeline/README.md`, `benchmarks/manual/gp-test-plan.md`, `docs/superpowers/specs/2026-11-30-benchmark-suite-design.md`, `docs/superpowers/plans/2026-11-30-benchmark-suite.md`, `docs/superpowers/specs/2026-12-15-token-pricing-design.md`; create `pipeline/docs/benchmarking.md`.

- [ ] **Step 1:** `test.sh`: run `python3 lib/bench.py`; dry-run `benchmarks/generic` for the Qwen and Gemma tiered profiles (`BENCH_TPOT` set) and assert the counts of Task 3 Step 8, `--set compare` = 6, a named non-default cell renders, `benchmarks/manual` renders 20 files with no rule left.
- [ ] **Step 2:** `pipeline/docs/benchmarking.md`: strategy (what is measured and why, how sizes follow from the profile, the two kinds of run), how to run (settings, pricing run, comparison run, resume, dry run), what to check in a result, time budget.
- [ ] **Step 3:** README rows; "superseded by" line on the 2026-11-30 spec and plan; the pricing spec's grid paragraph; one line in `gp-test-plan.md`.
- [ ] **Step 4: Verify.** `./test.sh` ends with `all checks passed`; `docs/check-guide.sh` still passes.
