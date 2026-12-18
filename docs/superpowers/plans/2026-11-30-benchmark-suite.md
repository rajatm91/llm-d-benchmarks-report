# Benchmark Suite Implementation Plan

> **Superseded, never built.** Replaced by `2026-12-18-generic-benchmark-loads.md`.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `benchmarks/generate.sh` turns a pipeline profile into capacity-sized inference-perf v0.7.1 ConfigMap+Job files, and `benchmarks/run.sh` runs them back to back against running deployments, with results in GCS.

**Architecture:** Bash collects inputs (it reuses `pipeline/deploy.sh --env/--dry-run/--kv-cache` and `pipeline/lib/env.sh` unchanged, plus live kubectl reads). It hands one JSON document to `capacity.py` (Python stdlib), which does all the math and returns a plan JSON. Then yq fills per-run templates into `benchmarks/suites/<name>/`. `run.sh` only applies, waits, resets and cleans up.

**Tech Stack:** bash, yq v4 (mikefarah), python3 stdlib, kubectl, gcloud. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-11-30-benchmark-suite-design.md`. Read it first; this plan only adds the decisions the spec leaves open.

## Global Constraints

- inference-perf **v0.7.1** config field names: `conversation_replay`, `max_stage_duration`, `shared_prefix.max_model_len`, `server.wait_for`, `load.sweep`, `storage.google_cloud_storage`.
- Nothing under `pipeline/` changes. Profiles are never written.
- Python: stdlib only (`json`, `math`, `statistics`, `sys`, `hashlib`). No PyYAML.
- Benchmark settings live in `benchmarks/envs/<env>.env`, never in `pipeline/envs/` (`pipeline/lib/env.sh` rejects unknown names).
- Allowed benchmark settings: `INFERENCE_PERF_IMAGE BENCH_RESULTS_GCS_URI BENCH_DATASET_GCS_URI BENCH_TRACE_GCS_URI`.
- `base_seed` default 42, identical for both targets of a run.
- Default SLO 2,000 ms TTFT / 100 ms TPOT; voicebot presets 500 ms / 100 ms.
- `T = 1.8 × probe t` (`tpotSaturationFactor`, overridable). This is the only built-in hardware assumption, and it carries a `# ponytail:` comment.
- Refusals exit non-zero with a message that names the fix (flag or command), as in the spec's example.
- Shell scripts: `set -euo pipefail`; use `log`/`die` in the same style as `pipeline/deploy.sh`.
- Results path: `gs://<bucket>/<folder>/<epp|direct>/<deployment-name>/<loadtype>/<timestamp>/`.

## Review Focus

1. **Profile not deployed, or only partly Ready** (e.g. 5 of 6 pods): `run.sh` records `SKIPPED: not deployed` and moves on; it never hangs. Test in Task 6.
2. **Gateway timeout at the chart default (300 s) with the fixed 10k/2k shape:** stages above 1.0× are dropped, and the warning names the `timeoutSec` that would keep them. Test in Task 2.
3. **Tiny capacity** (R=1, small K): stage ladders stay ascending, deduplicated, integer ≥ 1 and rate ≥ 0.01, never `[0, 0, 1]`. Test in Task 1.
4. **`--results` written differently** (`gs://b`, `gs://b/`, `gs://b/f/`, `gs://b/f/g`): it parses to the right bucket and folder, without `//` in paths. A missing `gs://` prefix stops with an error. Test in Task 6.
5. **Ctrl-C during a run:** the Job in flight (and the `-direct` Service if this run created it) is deleted before exit, and the summary records it as `INTERRUPTED`. Test in Task 6.

---

### Task 1: Capacity formulas and stage ladders

**Files:**
- Create: `benchmarks/capacity.py`

**Interfaces:**
- Produces:
  - `class Refuse(Exception)`
  - `ceilings(R: int, K: int, S: int, P: float, T: float, I: float, O: float, Rp: int | None = None) -> dict` with keys `cmax`, `e2e`, `lam`.
    - `cmax = R*min(K/(I+O), S)`
    - `e2e = I/P + O*T`
    - `lam = cmax/e2e`, or `min(lam, Rp*P/I)` when `Rp` is set (P/D).
  - `ladder(mults: list[float], ceiling: float, integer: bool) -> list`: ascending and deduplicated. Integers use `max(1, round(m*c))`; rates use `max(0.01, round(m*c, 2))`.
  - `calls_ceiling(cmax: float, e2e: float, think: float) -> float` returns `cmax*(e2e+think)/e2e`.
  - Running `python3 benchmarks/capacity.py` with no arguments runs `selfcheck()`, prints `capacity self-check: ok` and exits 0. Any failed assert exits non-zero.

- [ ] **Step 1: Write the failing self-check.** Create `capacity.py` containing only `selfcheck()`, with these asserts, and a `__main__` that calls it.

```python
def selfcheck():
    near = lambda a, b: abs(a - b) / b <= 0.30
    # g4-96 fixtures (spec "Capacity model"): R=6, K=300_000, P=5287
    c = ceilings(6, 300_000, 256, 5287, 0.083, 10_000, 2_000)
    assert near(c["cmax"], 150) and near(c["lam"], 0.88), c          # fixed 10k/2k
    c = ceilings(6, 300_000, 256, 5287, 0.10, 12_500, 1_024)
    assert near(c["lam"], 1.2), c                                     # shared-prefix
    c = ceilings(6, 300_000, 56, 5287, 0.07, 400, 200)
    assert c["cmax"] == 6 * 56 and near(c["lam"], 24), c              # ShareGPT is S-limited
    # P/D: prefill limit caps lam
    assert ceilings(4, 10**6, 256, 1000, 0.01, 10_000, 100, Rp=1)["lam"] == 0.1
    # ladders (Review Focus 3)
    assert ladder([0.1, 0.25, 0.5, 1.0, 1.2], 3, True) == [1, 2, 3, 4]
    assert ladder([0.25, 0.5, 1.0], 0.02, False) == [0.01, 0.02]
    assert ladder([0.1, 0.25, 0.5, 0.75, 1.0, 1.2], 150, True) == [15, 38, 75, 112, 150, 180]
    assert calls_ceiling(336, 3.2, 5) == 336 * 8.2 / 3.2
```

- [ ] **Step 2: Run it and confirm it fails.** Run: `python3 benchmarks/capacity.py`. Expected: `NameError: name 'ceilings' is not defined`.
- [ ] **Step 3: Implement `Refuse`, `ceilings`, `ladder` and `calls_ceiling`** with the signatures above. In `ladder`, round each value, then `sorted(set(...))`. `round` uses Python's banker's rounding: 112.5 → 112. Keep that; the fixture pins it.
- [ ] **Step 4: Run it and confirm it passes.** Run: `python3 benchmarks/capacity.py`. Expected: `capacity self-check: ok`.
- [ ] **Step 5: Commit.** `git add benchmarks/capacity.py && git commit -m "feat(benchmarks): capacity formulas and stage ladders"`

### Task 2: Run plans, presets and guards (`capacity.py plan`)

**Files:**
- Modify: `benchmarks/capacity.py`

**Interfaces:**
- Consumes: Task 1 functions.
- Produces:
  - The CLI `python3 capacity.py plan < inputs.json > plan.json`. It exits 2 on `Refuse` and prints `REFUSE: <msg>` to stderr.
  - `PRESETS: dict[str, dict]`: the four presets from the spec's table, with the exact numbers.
  - `plan(inputs: dict) -> dict`.
  - **Input JSON:**
    - `{"name", "model", "R", "Rp"|null, "K", "S", "P", "T", "L", "gatewayTimeout", "pd": bool, "seed": 42, "sources": {..}, "runs": [...], "presets": [...], "targets": [...], "traces": str|null, "overrides": {..}}`.
    - `runs` ⊆ `fixed poisson sweep shared-prefix replay`; `targets` ⊆ `epp direct`.
  - **Output JSON:**
    - `{"capacity": {<all inputs>, "sources", "warnings": []}, "loads": {<loadtype>: Load}}`.
    - `<loadtype>` is `fixed`, `poisson`, `sweep`, `shared-prefix`, `replay-<preset>-sat`, `replay-<preset>-prod` (voicebot presets only), `replay-agentic` (no `-prod` variant), or `replay-traces` (when `traces` is set, replacing the synthetic loads).
  - **`Load` object:**
    - Fields: `{"loadType", "dataType", "shape": {...}, "stages": [...], "requestTimeout": int, "client": {"num_workers": int, "worker_max_concurrency": int}, "slo": {"ttftMs": int, "tpotMs": int}, "plannedSeconds": int, "perRequest": bool, "warnings": [str]}`.
    - Stage objects use the inference-perf key names directly: `{"concurrency_level", "num_requests"}`, `{"rate", "duration"}`, or `{"concurrent_sessions", "duration", "max_stage_duration"}`. Sweep has `"stages": []` plus `"sweep": {...}`.
  - `pd: true` drops `direct` from `targets` and adds a warning.

Decisions this task fixes (the spec leaves them open):
- **Overrides:** a shallow merge. `overrides.runs.<type>` replaces keys in that run's default shape. Top-level `tpot`, `prefillTps`, `replicas`, `slo`, `seed` and `tpotSaturationFactor` are applied by the caller, before the inputs are built.
- **`client_sizing(peak_inflight)`:** `num_workers = 8` and `worker_max_concurrency = max(16, ceil(1.5*peak_inflight/8))`. Peak in flight is the top concurrency, or the top rate × `e2e` for rate-based runs.
- **`requestTimeout`** = `gatewayTimeout − 60`.
- **Timeout guard:** if `2*e2e > requestTimeout`, drop stages whose multiplier is > 1.0. The warning is exactly `stages above 1.0x dropped: 2xE2E=<n>s exceeds request timeout <t>s; gateway.timeoutSec >= <n+60> keeps them`.
- **`plannedSeconds`:**
  - fixed: `Σ 5*e2e`
  - poisson and shared-prefix: `Σ duration + requestTimeout`
  - sweep: `60 + 8*120 + requestTimeout`
  - synthetic replay: `Σ (num_requests/concurrency_level)*(e2e+think)`
  - traces: `Σ max_stage_duration`
- **Shared-prefix:** `num_groups = 6*R`, `system_prompt_len = min(10_000, floor(0.2*R*K/num_groups))`.
- The shared-prefix and synthetic-replay `shape` objects both include `max_model_len: L`.
- `overrides.sessionHeader` → `Load.sessionHeader` on replay loads; `overrides.replayContextTokens` → the I used for `replay-traces`.
- **Replay worst-case context:** largest system prompt + largest turn count × (largest user turn + largest reply).

- [ ] **Step 1: Add failing asserts to `selfcheck()`.**

```python
    base = dict(name="x", model="m", R=6, Rp=None, K=300_000, S=256, P=5287, T=0.083, L=32_768,
                gatewayTimeout=900, pd=False, seed=42, sources={}, runs=["fixed", "poisson",
                "sweep", "shared-prefix", "replay"], presets=["voicebot-standard", "agentic"],
                targets=["epp", "direct"], traces=None, overrides={})
    p = plan(base)
    assert set(p["loads"]) == {"fixed", "poisson", "sweep", "shared-prefix",
        "replay-voicebot-standard-sat", "replay-voicebot-standard-prod", "replay-agentic"}
    f = p["loads"]["fixed"]
    assert [s["concurrency_level"] for s in f["stages"]] == [15, 38, 75, 112, 150, 180]
    assert all(s["num_requests"] == 5 * s["concurrency_level"] for s in f["stages"])
    assert f["requestTimeout"] == 840 and f["slo"] == {"ttftMs": 2000, "tpotMs": 100}
    sp = p["loads"]["shared-prefix"]["shape"]
    assert sp["num_groups"] == 36 and sp["system_prompt_len"] == 10_000 and sp["max_model_len"] == 32_768
    sat, prod = p["loads"]["replay-voicebot-standard-sat"], p["loads"]["replay-voicebot-standard-prod"]
    assert prod["stages"][-1]["concurrency_level"] > sat["stages"][-1]["concurrency_level"]  # think time adds calls
    assert prod["perRequest"] and prod["slo"] == {"ttftMs": 500, "tpotMs": 100}
    top = max(s["num_requests"] for s in prod["stages"])
    assert prod["shape"]["num_conversations"] >= max(prod["stages"][-1]["concurrency_level"], top / 15)
    # Review Focus 2: chart-default gateway timeout drops the overload stage
    q = plan({**base, "gatewayTimeout": 300, "runs": ["fixed"]})["loads"]["fixed"]
    assert max(s["concurrency_level"] for s in q["stages"]) == 150
    assert "gateway.timeoutSec >= " in q["warnings"][0]
    # refusals
    for bad in ({"L": 8_192, "runs": ["fixed"]},):
        try: plan({**base, **bad}); assert False, bad
        except Refuse as e: assert "max-model-len" in str(e)
    assert plan({**base, "pd": True, "runs": ["fixed"]})["capacity"]["targets"] == ["epp"]
    t = plan({**base, "runs": ["replay"], "traces": "gs://b/t"})["loads"]
    assert list(t) == ["replay-traces"] and t["replay-traces"]["stages"][0]["max_stage_duration"] == 600
```

- [ ] **Step 2: Run it and confirm it fails.** Run: `python3 benchmarks/capacity.py`. Expected: `NameError: name 'plan' is not defined`.
- [ ] **Step 3: Implement `PRESETS`, `client_sizing`, `timeout_guard` and `plan`, plus the `plan` CLI branch** with the decisions above.
  - Shapes, multipliers, stage durations and sweep settings are copied from the spec's "Run types" and "Replay presets" tables.
  - The refusal for `I+O > L` reads `<loadtype>: worst-case context <n> exceeds --max-model-len <L>; shrink the shape in overrides/<name>.yaml or pick a profile with a longer context`.
  - The poisson math uses I=400 and O=200; the sweep uses the same for client sizing.
- [ ] **Step 4: Run it and confirm it passes.** Run: `python3 benchmarks/capacity.py && echo '{"name":"x","model":"m","R":6,"Rp":null,"K":300000,"S":56,"P":5287,"T":0.07,"L":32768,"gatewayTimeout":900,"pd":false,"seed":42,"sources":{},"runs":["poisson"],"presets":[],"targets":["epp"],"traces":null,"overrides":{}}' | python3 benchmarks/capacity.py plan | python3 -c 'import json,sys; print(json.load(sys.stdin)["loads"]["poisson"]["stages"][-1])'`. Expected: `capacity self-check: ok`, then a stage with `rate` near 26 (1.1 × ~24).
- [ ] **Step 5: Commit.** `git commit -am "feat(benchmarks): per-run plans, voicebot presets and guards"`

### Task 3: Probe and inputs hash helpers (`capacity.py probe|hash`)

**Files:**
- Modify: `benchmarks/capacity.py`

**Interfaces:**
- Produces:
  - `probe_tpot(lines: list[str]) -> float`. The input is lines of `"<max_tokens> <seconds>"`, three each for max_tokens 1 and 201. It returns `(median(t201) - median(t1)) / 200`. Fewer than three of either raises `Refuse("probe: ...")`.
  - The CLI `python3 capacity.py probe < lines` prints `t` with 4 decimals.
  - `inputs_hash(paths: list[str]) -> str`: sha256 of the files' bytes in the given order, first 16 hex characters. Missing files hash as empty.
  - The CLI `python3 capacity.py hash <file>...` prints the hash.

- [ ] **Step 1: Add failing asserts.**

```python
    assert probe_tpot(["1 0.20", "1 0.22", "1 0.21", "201 9.4", "201 9.41", "201 9.6"]) == (9.41 - 0.21) / 200
    try: probe_tpot(["1 0.2", "201 9.4"]); assert False
    except Refuse as e: assert "probe" in str(e)
```

- [ ] **Step 2: Run it and confirm it fails.** Run: `python3 benchmarks/capacity.py`. Expected: `NameError: name 'probe_tpot' is not defined`.
- [ ] **Step 3: Implement `probe_tpot`, `inputs_hash` and both CLI branches.**
- [ ] **Step 4: Run it and confirm it passes.** Run: `python3 benchmarks/capacity.py && printf '1 0.2\n1 0.2\n1 0.2\n201 10.2\n201 10.2\n201 10.2\n' | python3 benchmarks/capacity.py probe`. Expected: `capacity self-check: ok`, then `0.0500`.
- [ ] **Step 5: Commit.** `git commit -am "feat(benchmarks): T probe parsing and inputs hash"`

### Task 4: Offline generation — inputs from the pipeline, templates, `test.sh`

**Files:**
- Create:
  - `benchmarks/lib/common.sh`
  - `benchmarks/lib/inputs.sh`
  - `benchmarks/lib/render.sh`
  - `benchmarks/generate.sh`
  - `benchmarks/templates/{fixed,poisson,sweep,shared-prefix,replay,replay-traces}.yaml`
  - `benchmarks/templates/job.yaml`
  - `benchmarks/envs/example.env`
  - `benchmarks/test.sh`
  - `benchmarks/testdata/bin/kubectl` (stub; Task 5 grows it)

**Interfaces:**
- Consumes: `capacity.py plan` and `capacity.py hash`.
- Produces:
  - **`lib/common.sh`:**
    - `log`, `die`, `ROOT`, `PIPE=$ROOT/../pipeline`, `BENCH_SETTINGS`.
    - `load_envs <env>`: sources `$PIPE/lib/env.sh`, calls `env_args -e <env>`, then sources `benchmarks/envs/<env>.env` (or a path) with `set -a`. Any `NAME=` in that file that isn't in `BENCH_SETTINGS` dies with a "did you mean" hint, using the same `difflib` approach as `pipeline/lib/env.sh`.
    - `profile_env <profile>`: evaluates `$PIPE/deploy.sh <profile> --env` into the shell.
    - `bench_hash <profile> <env>`: `capacity.py hash <profile> <pipeline env file> <bench env file>`.
  - **`lib/inputs.sh`:** `collect_inputs <profile>` writes `$WORK/inputs.json`. It fills R, Rp, P, L, pd, gatewayTimeout and model from the env plus the dry-run render (`$PIPE/.build/$NAME/{modelserver,router}.yaml`), and K, S and T from flags or overrides. Each input also records its source.
  - **`lib/render.sh`:** `render_suite <plan.json> <outdir>` writes `<outdir>/capacity.json` and `<outdir>/<loadtype>-<target>.yaml` for every load × target.
  - **`generate.sh`:** the spec's CLI. Exit codes: 0 when written, 2 on refusal, 1 on a usage error.

Decisions this task fixes:
- **R from the render:**
  - `Deployment`: `.spec.replicas`.
  - `LeaderWorkerSet`: `.spec.replicas × (DP_SIZE_LOCAL env × .spec.leaderWorkerTemplate.size)` when `DP_SIZE_LOCAL` is present.
  - `DisaggregatedSet`: per role, the same rules applied to each role's template. `pd = true`, `R` = decode replicas, `Rp` = prefill replicas.
  - Profiles with a `DaemonSet` (an evictor, for example) ignore it.
- **P:** the last `peakPrefillThroughput: <n>` match in `router.yaml` (the rendered values are plain text). If there's no match, use 15928 and add the warning `peakPrefillThroughput not set in router values; using plugin default 15928 (measured on H100) — rate stages may be ~3x high`.
- **L:** from `MS_ARGS_JSON`, `--max-model-len=<n>` or `--max-model-len <n>`. If absent, die with a hint to add it to the profile args. There's no reliable default, because vLLM's default is the model's full context.
- **gatewayTimeout:** `GATEWAY_TIMEOUT`, or 300 if unset (the chart default).
- **Templates:**
  - Each `templates/<run>.yaml` is a full inference-perf config with every fixed field set: api, server (`type: vllm`, `ignore_eos`, `wait_for: ready`), tokenizer `/data/tokenizer`, report, and `storage.google_cloud_storage`.
  - `render.sh` sets the planned fields with `yq` reading `strenv`/`env` values (load stages, client, data shape, SLO headers, `base_seed`, `model_name`, `base_url`, results bucket and path with `{timestamp}`). It adds the `metrics.prometheus` block only when `MONITORING=gmp`.
  - `job.yaml` holds three documents: ConfigMap, Job, and the direct Service. `render.sh` drops the Service for `epp`, embeds the config and `capacity.json` as ConfigMap data strings, and sets the init container's rsync sources.
- **Init container:**
  - Image: the `fetch-model` initContainer image from the render.
  - Command: `gcloud storage rsync -r --exclude='.*\.(safetensors|bin|pt|gguf)$' <model gs uri> /data/tokenizer`, plus `gcloud storage cp <dataset> /data/sharegpt.json` (poisson, sweep) or `rsync -r <traces> /data/traces` (`replay-traces`).
  - The model GCS URI is the second field of the `MODELS` env value in the render.
- **Endpoints (offline path, needs `--endpoint`):** epp uses `--endpoint`. direct uses `http://<name>-direct:8000`. Task 5 adds live discovery.
- **`capacity.json`** is the plan's `capacity` object plus `inputsHash`, `generatedAt`, `env`, and
  `loads: {<loadtype>: {"plannedSeconds", "stages"}}`. `run.sh` reads its deadlines from it.
- **Overrides:** `collect_inputs` converts `benchmarks/overrides/$NAME.yaml`, if present, to JSON with `yq -o=json`.
  It applies the top-level keys (`kvTokens maxSeqs tpot tpotSaturationFactor prefillTps replicas seed slo`) itself
  and passes the whole object as `inputs.overrides`.
- **Run filters:** `--run` and `--preset` (repeatable; `--preset all` = all four) become `inputs.runs` and `inputs.presets`.
  `--target` becomes `inputs.targets`. `--traces` (or `BENCH_TRACE_GCS_URI` when replay is requested) becomes `inputs.traces`.
- **`sessionHeader`** on a load → `api.session_token_header_key` in its config.
- **T** is recorded rounded to 4 decimals.

- [ ] **Step 1: Write the failing `test.sh`.**
  - It runs `python3 capacity.py`. Then for every `pipeline/profiles/*.yaml` it runs `generate.sh -e test <p> --kv-tokens 100000 --max-seqs 64 --tpot 0.05 --endpoint http://test`, with `benchmarks/testdata/envs/test.env` and `pipeline` env `MODEL_BUCKET=gs://llm-d-test-models` exported, the same way `pipeline/test.sh` does.
  - Create `benchmarks/testdata/envs/test.env` with all four settings and dummy `gs://` values.
  - It asserts, failing with `FAIL [<name>]: <what>`:
    - Every file under `suites/<name>/` parses with `yq`, and there are 3 documents in a `*-direct.yaml` and 2 in a `*-epp.yaml`.
    - Every `metadata.name` is a DNS label ≤ 63 characters.
    - Every embedded config parses, has a non-empty stage list (or `load.sweep` for sweep), and its stages ascend.
    - `base_seed` and stages are identical between the `-epp` and `-direct` configs of the same load.
    - `load.request_timeout < GATEWAY_TIMEOUT` (or `< 300`).
    - P/D profiles produced no `-direct` files.
    - `capacity.json` has `inputsHash` and `sources.K == "flag"`.
  - Profile with no `--max-model-len` in its args: assert that `generate.sh` exits non-zero and the message contains `--max-model-len`. Skip the profile only if the render has it.
  - Run `generate.sh` with no `--kv-tokens` (and the stub `kubectl` on `PATH` returning nothing) and assert exit 2 with `--kv-tokens` in stderr.
  - `test.sh` writes suites into a temp directory (`BENCH_SUITES` env, defaulting to `benchmarks/suites`), so the tests never touch the committed suites.
- [ ] **Step 2: Run it and confirm it fails.** Run: `benchmarks/test.sh`. Expected: `generate.sh: No such file or directory` (or a FAIL).
- [ ] **Step 3: Implement `common.sh`, `inputs.sh` (offline sources only), `render.sh`, the templates, `envs/example.env` and `generate.sh`.** Each `envs/example.env` line documents one setting, in the style of `pipeline/envs/example.env`.
- [ ] **Step 4: Run it and confirm it passes.** Run: `benchmarks/test.sh`. Expected: last line `benchmarks: all checks passed`, after about 10–20 s.
- [ ] **Step 5: Commit.** `git add benchmarks && git commit -m "feat(benchmarks): generate.sh renders capacity-sized suites offline"`

### Task 5: Live inputs — K, S, T and endpoint from the cluster

**Files:**
- Modify: `benchmarks/lib/inputs.sh`, `benchmarks/testdata/bin/kubectl`, `benchmarks/test.sh`

**Interfaces:**
- Consumes: `collect_inputs` (Task 4) and `capacity.py probe` (Task 3).
- Produces:
  - `live_kv <name>`
  - `live_max_seqs <name>`
  - `live_tpot <name> <url>`
  - `live_endpoint`

  Each prints its value on stdout, or nothing when the cluster is unreachable or has no answer. `collect_inputs` slots them into the spec's lookup order: flag → overrides → live → profile → refuse. Sources are recorded as `"live <UTC ISO ts>"`, or `"probe t=<t> x<factor>"` for T.

Decisions this task fixes:
- **Cluster reachable** means `kubectl get pods -n $NAMESPACE -l llm-d.ai/deployment=$NAME -o name` succeeds and returns at least one pod.
- **K:** run `$PIPE/deploy.sh <profile> --kv-cache` and keep its `<pod>: kvCache: {gpuTokens: N, ...}` lines. For P/D, keep only pods listed by `kubectl get pods -l llm-d.ai/deployment=$NAME,llm-d.ai/role=decode -o name`. Take the smallest N.
- **S:**
  - `--max-num-seqs` in `MS_ARGS_JSON` comes first.
  - Otherwise, the smallest `max_num_seqs[=:] *(\d+)` match in `kubectl logs` of the (decode) pods with `--all-containers`.
  - No match → refuse: `no max running sequences for <name>: pass --max-seqs N (vLLM logs it as max_num_seqs at startup)`.
- **T:**
  - `kubectl run bench-probe-<random> --rm -i --restart=Never -n $NAMESPACE --image $SMOKE_IMAGE --command -- sh -c '<loop>'`, then `T = t × tpotSaturationFactor` (default 1.8).
  - The loop runs 3 × each of `max_tokens` 1 and 201. Each request is `curl -s -o /dev/null -w '<mt> %{time_total}\n' <url>/v1/completions` with JSON `{"model": "<MODEL>", "prompt": "Hello", "max_tokens": <mt>, "ignore_eos": true}`. stdout is piped to `capacity.py probe`.
  - URL: the epp endpoint when `epp` is a target, else `http://<name>-direct:8000`. The probe applies the direct Service first if it's missing, then deletes it afterwards only if it created it.
- **Endpoint:**
  - `ROUTER_MODE == gateway`: `kubectl get gateway $GATEWAY_NAME -n $GATEWAY_NAMESPACE -o jsonpath='{.status.addresses[0].value}'` → `http://<addr>`.
  - Otherwise: `http://$NAME-epp.$NAMESPACE:80`.
  - Empty → refuse: `no endpoint for <name>: pass --endpoint URL`.
- **Stub `kubectl`:** behaviour is driven by env vars `STUB_PODS`, `STUB_LOG` and `STUB_PROBE` (a file of probe lines) and `STUB_GATEWAY`. Every call is logged to `$STUB_CALLS`.

- [ ] **Step 1: Write failing tests in `test.sh`**, using one profile (`gemma-4-31b-g4-384-gke.yaml`) and the stub:
  - With `STUB_PODS` set, `STUB_LOG` holding `GPU KV cache size: 123,456 tokens` and `max_num_seqs=48`, a probe file giving t = 0.05, and `STUB_GATEWAY=10.0.0.5`: `generate.sh -e test <p>` with no pins succeeds. `capacity.json` has `K == 123456`, `S == 48`, `T == 0.09`, a `sources.K` starting `live`, `sources.T == "probe t=0.0500 x1.8"`, and the epp `base_url == "http://10.0.0.5"`.
  - Same setup plus `--kv-tokens 99` → `K == 99`, `sources.K == "flag"`.
  - `STUB_LOG` with no `max_num_seqs` → exit 2, and stderr contains `--max-seqs`.
- [ ] **Step 2: Run it and confirm it fails.** Run: `benchmarks/test.sh`. Expected: a FAIL on the live case.
- [ ] **Step 3: Implement the four `live_*` functions, wire them into `collect_inputs`, and grow the stub.**
- [ ] **Step 4: Run it and confirm it passes.** Run: `benchmarks/test.sh`. Expected: `benchmarks: all checks passed`.
- [ ] **Step 5: Commit.** `git commit -am "feat(benchmarks): read K, S, T and the endpoint from the running deployment"`

### Task 6: `run.sh` — back-to-back runs into GCS

**Files:**
- Create: `benchmarks/run.sh`
- Modify: `benchmarks/test.sh`, `benchmarks/testdata/bin/kubectl`
- Create: `benchmarks/testdata/bin/gcloud` (stub; logs calls)

**Interfaces:**
- Consumes: `load_envs`, `profile_env` and `bench_hash` (Task 4), and the suite files plus `capacity.json`.
- Produces: the spec's `run.sh` CLI, plus `--dry-run`. It writes `summary-<ts>.json`, a list of `{"profile", "name", "load", "target", "status", "seconds", "results"}`. `status` ∈ `PASSED FAILED TIMEOUT INTERRUPTED SKIPPED: not deployed | SKIPPED: suite missing/stale | SKIPPED: reset failed`.

Decisions this task fixes:
- **`--results` parsing (Review Focus 4):** strip `gs://` (missing prefix → die), and split on the first `/` into bucket and folder. Collapse repeated slashes and trim leading and trailing ones. An empty folder is allowed, in which case the path starts at `<epp|direct>/`.
- **Run order:** profiles in argument order; inside each, loads sorted by name, `direct` before `epp`. This is fixed so batches are repeatable.
- **Timestamp:** one per run, `date -u +%Y%m%dT%H%M%SZ`, written into the ConfigMap's config `storage.google_cloud_storage.path`.
- **Deadline:** `ceil(loads.<loadtype>.plannedSeconds × 1.3)` from `capacity.json`.
- **Direct Service:** applied with a profile's first direct run (it's in the file). Deleted after that profile's last direct run, so the epp runs that follow don't see it.
- **Stub knobs** added here: `STUB_READY` (how many of `STUB_PODS` report Ready) and `STUB_JOB` (`succeeded`, `failed` or `hang`).
- **Waiting:** poll every 15 s with `kubectl get job <n> -o jsonpath='{.status.succeeded}{.status.failed}'`. Use a poll, not `kubectl wait`, so complete-or-fail is a single check.
- **Reset:** `kubectl delete pod -l llm-d.ai/deployment=<name> --wait=false`. Then poll until the pod count with Ready=True equals the count before the delete and every pod's `creationTimestamp` is newer than the delete. Deadline 1,800 s.
- **Ctrl-C (Review Focus 5):** a `trap` on INT and TERM deletes the current Job and ConfigMap (and the direct Service when this batch applied it), records `INTERRUPTED`, writes the summary, and exits 130.
- **Uploads:** after each run, `gcloud storage cp` the pod log (`kubectl logs job/<n> --all-containers`) and the `capacity.json` extracted from the ConfigMap into the results folder. A failed upload is a warning, not a failed run.
- **`--dry-run`:** prints one line per run, `<name> <load> <target> -> gs://<bucket>/<path> (deadline <s>s)`. It runs no kubectl or gcloud write commands; read-only checks are skipped too.

- [ ] **Step 1: Write failing tests in `test.sh`** (stubs on `PATH`, suites generated by the Task 4 step):
  - `run.sh -e test --results gs://b/f/ --dry-run <p1> <p2>` prints `gs://b/f/direct/<name>/fixed/` before `gs://b/f/epp/<name>/fixed/` and contains no `//` after `gs://`.
  - `--results gs://b` gives paths starting `gs://b/direct/`. `--results b/f` exits non-zero with `gs://` in stderr.
  - With `STUB_PODS="p1 p2"` and `STUB_READY=1` (only one Ready), a real run records `SKIPPED: not deployed` for every load of that profile and exits non-zero. No `kubectl apply` appears in `$STUB_CALLS`.
  - With all Ready and `STUB_JOB=succeeded`: every load is `PASSED`; `$STUB_CALLS` shows `delete pod -l llm-d.ai/deployment=` before each `apply`; there's a `gcloud storage cp` per run, and `summary-*.json` is written.
  - `--no-reset`: no `delete pod` calls.
  - A tampered `capacity.json` `inputsHash` → `SKIPPED: suite missing/stale`.
  - With `STUB_JOB=hang`, start `run.sh` in the background, send `kill -INT` after the first `apply` appears in `$STUB_CALLS`, then wait. Exit 130; the summary has `INTERRUPTED`; `$STUB_CALLS` has `delete job`.
- [ ] **Step 2: Run it and confirm it fails.** Run: `benchmarks/test.sh`. Expected: FAIL, because `run.sh` is missing.
- [ ] **Step 3: Implement `run.sh` and grow the stubs.**
- [ ] **Step 4: Run it and confirm it passes.** Run: `benchmarks/test.sh`. Expected: `benchmarks: all checks passed`.
- [ ] **Step 5: Commit.** `git add benchmarks && git commit -m "feat(benchmarks): run.sh runs suites back to back into GCS"`

### Task 7: README and pointers

**Files:**
- Create: `benchmarks/README.md`
- Modify: `README.md` (repo root; one line pointing at `benchmarks/`)

**Interfaces:**
- Consumes: everything above; documents it and adds no code.

- [ ] **Step 1: Write `benchmarks/README.md`.** Sections, in order:
  1. What it does: two lines plus the headline voicebot sizing question.
  2. One-time setup:
     - Mirror `inference-perf:v0.7.1`.
     - `benchmarks/envs/<env>.env` from `example.env`.
     - IAM: the `SERVICE_ACCOUNT` needs read on the model, dataset and trace buckets, and write on the results bucket.
     - ShareGPT JSON into GCS.
     - Optional: export Exgentic traces from HF into GCS.
  3. Generate: the commands, the lookup order for K/S/T/P, the refusal messages and how to fix each, and the `overrides/<name>.yaml` keys (`kvTokens maxSeqs tpot tpotSaturationFactor prefillTps replicas seed slo.ttftMs slo.tpotMs sessionHeader replayContextTokens runs.<type>.*`).
  4. Run: `run.sh` examples, the results layout, statuses, and cold cache and `--no-reset`.
  5. Compare: the `inference-perf --analyze` command from the spec.
  6. Router comparison matrix: a link to the spec section.
  7. Tests: `benchmarks/test.sh`.
- [ ] **Step 2: Check every command in the README actually runs.** Run: `benchmarks/generate.sh --help && benchmarks/run.sh --help`. Expected: both print usage and exit 0. `--help` prints the script's header comment, as `pipeline/deploy.sh` does; add it if missing.
- [ ] **Step 3: Run the full check.** Run: `benchmarks/test.sh && pipeline/test.sh`. Expected: both pass, which proves `pipeline/` is untouched in behaviour.
- [ ] **Step 4: Commit.** `git add README.md benchmarks/README.md && git commit -m "docs(benchmarks): README for generating and running suites"`
