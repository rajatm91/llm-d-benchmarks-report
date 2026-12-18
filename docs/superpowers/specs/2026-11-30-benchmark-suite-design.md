# Benchmark suite generator — design

Date: 2026-11-30 · Status: superseded, never built. Replaced by `2026-12-18-generic-benchmark-loads-design.md`

## Intent

Benchmark any deployment from `pipeline/profiles/` with inference-perf **v0.7.1**, in five run types:
fixed concurrency, Poisson, sweep, shared-prefix (prefix cache), and conversation replay. The load
for each run is **calculated from the deployment's capacity**, not hand-picked, so a suite for 6 ×
RTX PRO 6000 and a suite for wide-EP GLM each test the range where that deployment's behaviour
changes.

**Headline question: how many concurrent voicebot calls does a deployment carry within the voice latency SLO?**
The voicebot (NEEV) is the production workload being sized. Calls per GPU within the SLO is the sizing number that
decides hardware (RTX PRO 6000, H200, smaller or larger). The other run types characterise the deployment around
that number: its saturation point, prefix-cache behaviour, and the effect of the router.

Why calculated loads: the first Gemma 4 31B runs (3 × g4-standard-96, 6 GPUs, with vs without EPP; reports in
`~/Downloads/LLM-D Benchmark Reports/`) put most stages far past capacity. Poisson 80/160 req/s,
shared-prefix 4–32 req/s and fixed 192/384 were pure overload (~70 % of runtime). The shared-prefix
pool (150 × 10k tokens) exceeded what the KV cache could hold next to in-flight work, so the prefix-cache
result (9 % hits vs a ~64 % ceiling) said little about prefix-aware routing. Loads derived from
capacity prevent both mistakes.

## Goals

- **Voicebot sizing:** the replay run's voicebot presets produce per-stage goodput against the voice SLO at
  stated concurrent-call counts, so "max calls within the SLO" can be read off for any profile on any hardware.
- `benchmarks/generate.sh` renders, from one profile + one env file, ready-to-apply
  `ConfigMap + Job` YAML per run type, plus a `capacity.json` that records every input and derived number.
- Stages bracket each run's capacity ceiling (roughly 0.1–1.2 ×), never mostly overload.
- With-EPP and direct-to-vLLM variants of the same run share seed and stages, so they compare cleanly.
- Runs are independent: any one file can be `kubectl apply`'d on its own, in any order.
- Works in the air gap: tokenizer, datasets and traces come from GCS; results go to GCS.

## Non-goals

- A comparison/report generator (a later, separate project). Until then: inference-perf's own
  `inference-perf --analyze <dir-epp> <dir-direct> -u <out> --analyze-labels EPP Direct --analyze-latency-stat p95`
  draws the comparison charts, and every stage also writes a BR0.2 partial (the llm-d standard report
  format) that the later project can build on.
- Deploying or deleting profiles. `run.sh` benchmarks deployments that are already running and skips those that aren't.
  The user runs `pipeline/deploy.sh` between batches (for example when profiles compete for the same GPUs).
- The `llmdbenchmark` CLI (needs `curl | bash`, `sudo`, a run-time clone: not air-gap friendly).
- Sweep results feeding other runs (runs stay independent).
- Changing anything under `pipeline/` or writing to a profile.

## Anti-goals (failure even if it "works")

- Silently guessed KV capacity: a wrong `K` scales every stage by the same factor and nothing flags it.
- Suites that mostly measure queueing (stages far above the ceiling).
- Client-side caps (workers × per-worker concurrency, timeouts) that limit the offered load, so "offered rate"
  labels lie (seen in the shared-prefix run: 1.4 req/s sent at "32 req/s").
- Variant pairs with different seeds or rate grids.

## Constraints

- inference-perf **v0.7.1** (released 2026-11-28). Templates use 0.7.1 field names: `conversation_replay`,
  `max_stage_duration`, `shared_prefix.max_model_len`, `server.wait_for`. They won't load on v0.7.0, which is what the
  user's registry has today, so v0.7.1 must be mirrored. The 0.7.1 accounting fixes matter for EPP analysis: a 200 with
  an error or empty payload counts as a failure (#744), and requests dropped or cancelled at stage teardown are reported (#859, #905).
- Model weights, tokenizer, datasets and trace files live in **GCS**. No Hugging Face access.
- `pipeline/lib/profile.sh` rejects unknown profile keys, so benchmark settings can't go in a profile.
- Tools available wherever `pipeline/` runs: bash, yq v4, python3 (stdlib only, like `pipeline/lib/helpers.py`),
  kubectl. No new dependencies.

## Approaches considered

| | Approach | Trade-off | Decision |
|---|---|---|---|
| Load numbers | **A. Calculated** from profile + measured capacity, with overrides | No hand math; trusts approximate ceilings (validated below) | **Chosen** |
| | B. Literal numbers per profile | Full control; hand math per profile, goes stale | Rejected |
| | C. Sweep first, others relative to it | Adapts to measured capacity; runs depend on each other | Rejected (independence) |
| Generator build | 1. bash + awk + yq | Pipeline-pure; float math and guards unreadable and untestable | Rejected |
| | **2. bash wrapper + Python stdlib (math) + yq (YAML)** | Readable, testable formulas; two languages (the pipeline already has both) | **Chosen** |
| | Python + PyYAML / Helm / kustomize / Go CLI | New air-gap dependency / no arithmetic / build step | Rejected |
| Harness wrapper | **Plain Job + ConfigMap** (upstream `guides/models/*/inference-perf.yaml` shape) | Fits the pipeline's render-and-apply style | **Chosen** |
| | `llmdbenchmark` CLI | Standard report format, Prism; not air-gap friendly | Rejected |
| Conversation replay | **0.7.1 `conversation_replay`** (synthetic, seeded) + optional OTel `--traces` for any real corpus | No corpus needed; context size known up front; real traces still possible | **Chosen** |
| | Convert ShareGPT multi-turn to OTel traces | Real text; needs a converter plus corpus stats; ShareGPT loader only uses turns 0–1 | Rejected |

## Layout (decided)

```
llm-d-benchmarks-report/
├── pipeline/                      # unchanged
└── benchmarks/
    ├── generate.sh                # profile + env → suites/<name>/
    ├── run.sh                     # runs suites back to back against running deployments
    ├── capacity.py                # inputs → ceilings → stages (stdlib only); self-check in __main__
    ├── templates/
    │   ├── fixed.yaml  poisson.yaml  sweep.yaml  shared-prefix.yaml  replay.yaml   # inference-perf config skeletons
    │   └── job.yaml               # ConfigMap + Job (+ direct Service) skeleton
    ├── envs/                      # <env>.env: benchmark settings (example.env committed)
    ├── overrides/                 # optional, hand-written: <deployment-name>.yaml
    └── suites/                    # GENERATED, committed to git, never hand-edited
        └── <deployment-name>/
            ├── capacity.json
            ├── fixed-epp.yaml   fixed-direct.yaml
            ├── poisson-epp.yaml poisson-direct.yaml
            └── ...                # one file per run × target
```

`suites/` is committed so a profile change shows up as a reviewable load diff, and an air-gapped jump host
needs only `kubectl`.

## CLI (decided)

```
benchmarks/generate.sh -e <env> <path/to/profile.yaml>
    [--run fixed|poisson|sweep|shared-prefix|replay]...   # default: all five
    [--target epp|direct]                                 # default: both
    [--kv-tokens N] [--max-seqs N] [--tpot SEC]           # pins; see "Inputs"
    [--endpoint URL]
    [--preset NAME|all]...                                # replay preset(s); default voicebot-standard
    [--traces gs://...]                                   # replay: use this OTel trace corpus instead of synthetic
```

Run one test by hand: `kubectl apply -f benchmarks/suites/<name>/poisson-epp.yaml`. For batches, use `run.sh`:

```
benchmarks/run.sh -e <env> --results gs://<bucket>/<folder> <profile.yaml>...
    [--run TYPE]... [--preset NAME|all]... [--target epp|direct] [--no-reset]
```

For each profile, run type (and preset) and target, strictly one after another:

1. **Preflight.** Skip the profile, logged as `SKIPPED: not deployed`, unless its model-server pods
   (`llm-d.ai/deployment=<name>`) are all Ready. Skip with `SKIPPED: suite missing/stale` if
   `suites/<name>/` doesn't exist or its `capacity.json` is from a different profile or env (the generator records
   a hash of both). `run.sh` never regenerates or deploys.
2. **Cold cache** (default; `--no-reset` skips it): `kubectl delete pod -l llm-d.ai/deployment=<name>` and wait
   until the same number of pods are Ready again. This works for every kind of workload; `rollout restart` doesn't support
   LeaderWorkerSet or DisaggregatedSet. Every run starts with an empty prefix cache. Without this, the second of two runs with the same seed
   (for example `epp` after `direct`) hits prompts cached by the first and looks better than it is. It costs a few
   minutes per run, since weights reload from the node-local cache. A failed restart marks the rest of that
   profile's runs `SKIPPED: reset failed`.
3. **Apply.** Patch the ConfigMap's `storage.google_cloud_storage` bucket and path with yq to the results layout below,
   then `kubectl apply`. Committed suite files keep `BENCH_RESULTS_GCS_URI` as their default destination.
4. **Wait.** `kubectl wait` for the Job to complete or fail. The deadline is the planned stage time from `capacity.json`
   plus 30 %; if it passes, the Job is deleted and the run recorded as `TIMEOUT`.
5. **Clean up.** Record the status, copy the Job's pod log and `capacity.json` next to the results (`gcloud storage cp`), and delete the Job and
   ConfigMap (and the `-direct` Service after a profile's last direct run). A failed run doesn't stop the batch.
6. At the end, print a summary table (profile, run, target, status, duration, results path) and write it as
   `gs://<bucket>/<folder>/summary-<timestamp>.json`. The exit code is non-zero if any run failed or timed out.

The Job writes the benchmark results to GCS directly; `run.sh` only sets where, and adds `capacity.json`, the pod
log and the batch summary.

## Inputs

Two sources, both produced by the pipeline itself, so names and defaults match the deploy exactly and
there is no second profile parser:

- `pipeline/deploy.sh -e <env> <profile> --env`: `NAME`, `NAMESPACE`, `MODEL`, `MS_ARGS_JSON`,
  `KV_GPU_TOKENS`, `GATEWAY_NAME/NAMESPACE`, `GATEWAY_TIMEOUT`, `SERVICE_ACCOUNT`, `MONITORING`.
- `pipeline/deploy.sh -e <env> <profile> --dry-run` → `.build/<name>/{modelserver,router}.yaml`. This is the only
  place where values that come from the llm-d guide overlay at `LLMD_REF` are resolved (8 of 12 profiles
  don't set `replicas`). It needs network access or `pipeline/.cache`, like `pipeline/test.sh`. From the render:
  replicas (Deployment `.spec.replicas`; LWS replicas × DP ranks), the model GCS URI (the `MODELS` env of the
  `fetch-model` init container), the downloader image (that init container's image, digest-pinned and already
  mirrored), and `peakPrefillThroughput` (router.yaml).

| Symbol | Meaning | Source, first hit wins |
|---|---|---|
| `R` | router endpoints (replicas; DP ranks on wide-EP) | overrides `replicas` → render |
| `K` | KV tokens per endpoint | `--kv-tokens` → `overrides/<name>.yaml: kvTokens` → live `deploy.sh --kv-cache` → profile `modelserver.kvCache.gpuTokens` → **refuse** |
| `S` | max running sequences per endpoint | `--max-seqs` → overrides `maxSeqs` → `--max-num-seqs` in profile args → live vLLM log → **refuse** |
| `P` | prefill tokens/s per endpoint | overrides `prefillTps` → `peakPrefillThroughput` in the rendered router.yaml → plugin default 15928 **with a warning** that λmax may be ~3× high (the guide default was measured on H100) |
| `L` | context limit | `--max-model-len` in profile args |
| `T` | decode s/token at saturation | `--tpot` → overrides `tpot` → **live probe** → **refuse** |

**P/D deployments.** Two pools, so the inputs come per pool: `R_d, K_d, S_d` from decode (it holds the in-flight
requests) and `R_p` from prefill, with `P` per prefill endpoint. `Cmax = R_d × min(K_d/(I+O), S_d)` and
`λmax = min(Cmax / E2E, R_p × P / I)`. `--kv-tokens`/`--max-seqs` pin the decode values; overrides can set
`prefill:`/`decode:` separately. Live reads use the pod role label.

**Live probe for `T`.** No hardware constant is built in, because `T` varies several-fold across hardware and models
(≈ 0.05 on dense Gemma 31B / RTX PRO 6000, far lower on H200 or MoE). A g4-96 default would put every
rate-based stage far below saturation on faster hardware. The generator runs `kubectl run --rm -i` with
`SMOKE_IMAGE` (curl, already mirrored) against the target endpoint. It sends two non-streaming completions with
`ignore_eos`, `max_tokens` 1 and 201, three times each, and takes the median of each. Low-load
`t = (t₂₀₁ − t₁) / 200`. The saturation value is `T = 1.8 × t`.
`# ponytail: 1.8 is from the g4-96 runs (46 → 84 ms/token from idle to saturation); override
tpotSaturationFactor if another stack measures differently.` This factor is the only hardware-derived
assumption left. `capacity.json` records `"tpotSource": "probe t=0.046 ×1.8"`.

Live reads (K, S, T) happen only if the env's cluster is reachable. Measured beats recorded, which is why live
comes before the profile: `gemma-4-31b-pd-tiered-g4-gke` holds `config.json` estimates
(`pipeline/docs/fine-tuning.md:88`), which badly understate Gemma's KV (sliding-window layers). P/D
deployments: K and S from the decode pods (label `llm-d.ai/role: decode`), since they hold the in-flight requests.
`deploy.sh --kv-cache` prints one line per pod, and the generator takes the smallest decode value. `capacity.json` records the source of every input
(`"kvSource": "flag" | "overrides" | "live <ts>" | "profile"`). The profile is never written.

Refusal message names the fix, e.g.:
```
no KV capacity for gemma-4-31b-it-g4-384-vllm: deploy it and rerun, or pass --kv-tokens N
(pipeline/deploy.sh -e dev profiles/gemma-4-31b-g4-384-gke.yaml --kv-cache prints it)
```

Benchmark settings live in their own file, `benchmarks/envs/<env>.env`. `pipeline/lib/env.sh` rejects any name in
`pipeline/envs/<env>.env` that isn't a pipeline setting, so they can't share a file. `-e <env>` loads both: the
pipeline file through `pipeline/lib/env.sh`'s `env_args` (sourced, unchanged), and then the benchmark file, which rejects
names other than these:

| Setting | Use |
|---|---|
| `INFERENCE_PERF_IMAGE` | e.g. `<registry>/inference-perf:v0.7.1` |
| `BENCH_RESULTS_GCS_URI` | results root, e.g. `gs://<bucket>/benchmarks` |
| `BENCH_DATASET_GCS_URI` | ShareGPT JSON (poisson, sweep) |
| `BENCH_TRACE_GCS_URI` | optional default OTel trace directory for replay; `--traces` wins |

## Capacity model

Per run, from its workload shape (mean input `I`, mean output `O`):

```
Cmax = R × min(K / (I + O), S)          # concurrent requests the deployment holds
E2E  = I / P + O × T                    # seconds per request at saturation
λmax = Cmax / E2E                       # req/s ceiling (Little's law)
```

Checked against the g4-96 runs (R = 6, K ≈ 300k from running × context ÷ KV occupancy, P = 5287):

| Run | Shape | Predicted | Measured |
|---|---|---|---|
| fixed | 10k / 2k random | Cmax ≈ 150; λmax ≈ 0.88 | knee between 96 and 192; 0.86 req/s at saturation |
| shared-prefix | 12.5k prompt / 1,024 out | λmax ≈ 1.2 (T ≈ 0.10) | ~1.0–1.1 req/s succeeded |
| poisson/sweep | ShareGPT ~400 / ~200 | λmax ≈ 24 with S ≈ 56 | knee 24 (direct) – 28 (EPP) |

ShareGPT is **S-limited**, not K-limited: running stopped at ~56/pod with KV at ~46 %. Without `S`, λmax
comes out ~5× too high. `T` rises with context (≈ 0.07 short, ≈ 0.08–0.10 at 10k+ on g4-96). The probe measures
a short context, so long-context shapes may be optimistic by about 20 %, which the 1.2× top stage covers.
`capacity.py`'s self-check asserts these three rows within ±30 %. The g4-96 values are **test fixtures for the
formulas**, not defaults: nothing in a generated suite comes from g4-96 except the 1.8 factor above.

## Run types

Defaults for each run type, all overridable in `overrides/<name>.yaml` under `runs.<type>`. Default shapes match the first Gemma runs, so
results stay comparable with them. Every stage list is deduplicated, integers are rounded to at least 1, and every
shape is checked against `L`.

| Run | inference-perf | Shape (default) | Stages |
|---|---|---|---|
| fixed | `load.type: concurrent`, `data.type: random` | I 10,000 / O 2,000 fixed | concurrency = {0.1, 0.25, 0.5, 0.75, 1.0, 1.2} × Cmax; `num_requests` = 5 × concurrency |
| poisson | `load.type: poisson`, `data.type: shareGPT` | dataset; I ≈ 400 / O ≈ 200 for the math | rate = {0.25, 0.5, 0.75, 0.9, 1.0, 1.1} × λmax, 180 s each |
| sweep | `load.type: constant` + `load.sweep` | ShareGPT | inference-perf picks rates: `type: linear`, `num_stages: 8`, `stage_duration: 120`, `timeout: 60`. Capacity sets only client sizing and timeout. For exploration, not for comparison. |
| shared-prefix | `load.type: poisson`, `data.type: shared_prefix` | `num_groups` = 6 × R; `system_prompt_len` such that groups × len ≤ 0.2 × R × K (cap 10,000); `question_len` 2,500; `num_prompts_per_group` 20; `output_len` 1,024 | rate = {0.25, 0.5, 0.75, 1.0, 1.25} × λmax, 180 s each |
| replay (synthetic) | `load.type: concurrent`, `data.type: conversation_replay`, `seed` = suite seed; shape from the preset (see [Replay presets](#replay-presets)) | per preset | `concurrency_level` (= active calls/conversations) = {0.25, 0.5, 0.75, 1.0, 1.2} × `Calls`, where I = mean context ≈ system + (mean turns / 2) × (in + out), O = output mean, and `Calls = Cmax × (E2E + think) / E2E` (think = mean `tool_call_latency_sec`; 0 for `-sat`). `num_requests` = 10 × concurrency per stage. `num_conversations` = max(largest stage concurrency, largest stage `num_requests` ÷ mean turns). 0.7.1 requires concurrency ≤ conversations, and a pool any smaller would reuse blueprints within a stage, which inflates prefix-cache hits |
| replay (`--traces`) | `load.type: trace_session_replay`, `data.type: otel_trace_replay`, **`api: chat`** | any OTel trace directory in GCS (e.g. Exgentic exported from HF), synced by the init container; `use_static_model: true` → served model | `concurrent_sessions` = {0.25, 0.5, 0.75, 1.0} × Cmax with I = overrides `replayContextTokens` (default 16,000); each stage `duration` 300 s plus `max_stage_duration` 600 s (0.7.1), so stages are bounded by time rather than by corpus size |

### Replay presets

A conversation in flight holds a slot during think time without using the GPU, so in-flight LLM requests
= calls × E2E / (E2E + think). That's why `Calls` above scales `Cmax` by the think-time factor. The `Calls`
ceiling is the hardware limit; the SLO limit comes earlier, and per-stage goodput shows where.

| Preset | System prompt (shared + per-call) | User turn (mean, range) | Reply (mean, range) | Turns | Think time (`-prod`) | SLO TTFT / TPOT |
|---|---|---|---|---|---|---|
| `voicebot-short` | 1,800 + 200 | 20 (5–60) | 40 (15–100) | uniform 5–10 | uniform 2–5 s | 500 ms / 100 ms |
| **`voicebot-standard`** (default) | 3,600 + 400 | 30 (5–100) | 60 (15–150) | uniform 10–20 | uniform 3–8 s | 500 ms / 100 ms |
| `voicebot-complex` | 7,200 + 800 | 50 (10–150) | 100 (20–250) | uniform 20–30 | uniform 3–10 s | 500 ms / 100 ms |
| `agentic` | 2,000 + normal mean 1,000 (max 2,000) | lognormal 300 (max 800) | lognormal 300 (max 600) | normal 4–16, mean 10 | none | 2,000 ms / 100 ms |

- Every voicebot preset renders twice. `-sat` has no think time and measures raw capacity under multi-turn traffic.
  `-prod` uses the preset's think time and measures calls the deployment carries. Files:
  `replay-<preset>-<sat|prod>-<target>.yaml`.
- Voice SLO (my call, overrides `slo.*`): TTFT p95 ≤ 500 ms. TPOT ≤ 100 ms is ample, since speech is ~3–4 tokens/s
  and 100 ms TPOT gives 10 tokens/s to TTS. The figure that matters for voice is **time to first
  sentence ≈ TTFT + 15 × TPOT**. inference-perf doesn't report it, so voicebot runs set
  `report.request_lifecycle.per_request: true` so the later report can compute it. The 30 ms TPOT target
  suggested for MoE models is unreachable on dense 31B models (Gemma idles at ~46 ms/token) and would read as 0 % goodput.
- Whether the TTFT SLO can be met depends on prefix-cache hits. A cold prefill of the history costs I / P seconds
  (Gemma on RTX PRO 6000: 2.8k / 5,287 ≈ 0.54 s, over the SLO before any queueing). This is the case where
  prefix-aware or session-affine routing should show its biggest effect, so voicebot results are
  the headline comparison for EPP vs direct.
- Optional `sessionHeader` (overrides, e.g. `x-session-token`) sets `api.session_token_header_key`, for profiles whose
  router uses llm-d's session-affinity scorer.
- The generator refuses a preset whose worst case (largest system prompt + largest turn count × (largest user turn + largest reply))
  exceeds `L`. All four fit 32k.

### Router comparison matrix (guidance, profiles are a separate task)

The sizing question is usually asked along with "which routing?". Each row is one profile (one profile per
deployment, as in `pipeline/`), run with the same preset and seed and compared with `inference-perf --analyze`:

| Test | Profile / target | Exists |
|---|---|---|
| Prefix cache off, direct | profile variant with `--no-enable-prefix-caching`, `--target direct` | new profile |
| Prefix cache on, direct | current profile, `--target direct` | yes |
| llm-d, no cache awareness | router values with a random picker | new `combos/` values + profile |
| llm-d, KV-cache aware | `optimized-baseline` with **calibrated** `peakPrefillThroughput`; precise-prefix-cache-routing is the stronger variant | approximate yes; precise is new |
| llm-d, session affinity | router values with the session-affinity scorer + `sessionHeader` | new `combos/` values + profile |

Guards applied to every run (the generator refuses or fixes them, and logs which):
- `I + O ≤ L` (shared-prefix: prefix + question + output; synthetic replay: worst case = largest system
  prompt + largest turn count × (largest input + largest output)). Refuse if violated. Also set
  `shared_prefix.max_model_len` and the conversation-replay ceiling to `L` (0.7.1 defaults both to 225,000).
- `load.request_timeout` < `gateway.timeoutSec` (default timeout = `gateway.timeoutSec − 60`). This avoids the
  load-balancer-cuts-first race behind the "incomplete payload" errors at ~898 s. If `2 × E2E` (a request
  that waits one full turn above the ceiling) exceeds the timeout, the generator drops the stages above
  1.0× and logs the `gateway.timeoutSec` that would keep them. Example: fixed 10k/2k needs ~330 s, and the chart
  default is 300 s. The generator doesn't shrink shapes silently; that is an override.
- `num_workers × worker_max_concurrency ≥ 1.5 × (peak stage rate × E2E, or peak concurrency)`, so the client never
  caps the send rate.
- `base_seed` is fixed per suite (default 42) and identical across both targets.
- `api: completion` (replay: `chat`), `streaming: true`; `server.ignore_eos: true` for random, shared_prefix
  and conversation_replay (exact output lengths).
- SLO headers `x-slo-ttft-ms` / `x-slo-tpot-ms` on every request, so reports include goodput. Voicebot presets use
  their own SLO (above); every other run uses 2,000 ms / 100 ms. Overrides `slo.ttftMs`, `slo.tpotMs`.
- `server.wait_for: ready`: the run waits for the readiness route before the first request (a 404 through the
  Gateway just skips the wait).
- `metrics: prometheus` with `google_managed: true` and namespace/cluster filters, only when `MONITORING=gmp`.

## Targets

- **epp**: `server.base_url` = `--endpoint`, else the live Gateway address
  (`kubectl get gateway <GATEWAY_NAME> -n <GATEWAY_NAMESPACE> -o jsonpath='{.status.addresses[0].value}'`).
  Refuse if neither is available.
- **direct**: the file also contains a ClusterIP Service `<name>-direct` selecting
  `llm-d.ai/deployment=<name>`, port 8000 (the vLLM container port). `base_url: http://<name>-direct:8000`.
  kube-proxy spreads requests, which matches the "without EPP" variant. P/D has no meaningful direct
  target (a request needs both halves), so P/D profiles render epp only and say so.

## Job

One file per run × target: `ConfigMap <name>-bench-<run>-<target>` (`config.yaml`), a `Job` with the same name
(`backoffLimit: 0`), and the direct Service when needed.

- `serviceAccountName: $SERVICE_ACCOUNT` (Workload Identity; needs read on the model, dataset and trace buckets, and
  write on `BENCH_RESULTS_GCS_URI`, which is a one-time IAM step documented in the README).
- Init container (the render's `fetch-model` image): `gcloud storage rsync` of the model folder **excluding** weight files
  (`*.safetensors`, `*.bin`, `*.pt`, `*.gguf`) into `/data/tokenizer`. Only tokenizer and config files arrive, a few MB, so
  the Job fits on a CPU node. Plus the ShareGPT file (poisson, sweep) or the trace directory (`--traces` replay)
  into `/data/...` when the run needs it. Synthetic replay, fixed and shared-prefix need only the tokenizer.
- Main container `$INFERENCE_PERF_IMAGE`: `inference-perf --config_file /etc/config/config.yaml`, with env
  `HF_HUB_OFFLINE=1`, `TRANSFORMERS_OFFLINE=1`. `tokenizer.pretrained_model_name_or_path: /data/tokenizer`.
- Results: `storage.google_cloud_storage` →
  `gs://<bucket>/<folder>/<epp|direct>/<deployment-name>/<loadtype>/<timestamp>/`. The bucket and folder come from
  `run.sh --results` or `BENCH_RESULTS_GCS_URI`. `<loadtype>` is `fixed`, `poisson`, `sweep`, `shared-prefix`, or
  `replay-<preset>-<sat|prod>`. The deployment name, not the model, keeps two profiles serving the same model
  apart (the model ID is in `capacity.json`). The timestamp keeps reruns from overwriting each other. inference-perf writes its native lifecycle and
  Prometheus reports and the per-stage BR0.2 partials there. The generator also embeds `capacity.json` in the ConfigMap
  (key `capacity.json`). `run.sh` sets an explicit timestamp, so it knows the exact folder; it copies `capacity.json` and the
  pod log there, so a results folder explains its own stages. A Job applied by hand writes to inference-perf's own
  `{timestamp}` folder, and its `capacity.json` stays in the ConfigMap.

## Testing

- `python3 benchmarks/capacity.py`: assert-based self-check of the formulas against the three g4-96 rows above,
  plus the guards (refuses I + O > L, timeout ordering, dedup and rounding).
- `benchmarks/test.sh`: renders every profile in `pipeline/profiles/` offline with `--kv-tokens 100000 --max-seqs 64
  --tpot 0.05 --endpoint http://test`; R and P come from the dry-run render using `pipeline/.cache`. It checks
  that the YAML parses, names are DNS-valid, every stage list is non-empty and ascending, base_url and seed match
  across the two targets, and the timeout guard holds. It also runs `run.sh --dry-run`, which prints the plan (order,
  patched results paths, deadlines) without touching a cluster, for a two-profile batch. Live paths (K, S, T, endpoint,
  run.sh's apply/wait/reset) run against a stub `kubectl` on `PATH`. Takes about 10 s, like `pipeline/test.sh`.

## Left to the builder

- How `capacity.py` exchanges data with bash and yq (JSON on stdout is the obvious choice).
- The exact regex for `peakPrefillThroughput` inside `pluginsCustomConfig`, and the live-log parsing for `S`
  (vLLM's engine config line, or the `--max-num-seqs` default for the image's vLLM version if it isn't logged).
- How to read DP ranks per endpoint from a wide-EP render.
- Template structure (one skeleton per run, or one base plus per-run yq patches).
- README for `benchmarks/` (how to measure K once, IAM for the results bucket, apply and delete, mirroring
  the v0.7.1 image, getting a trace corpus such as Exgentic into GCS, and the `--analyze` command for EPP-vs-direct).
- The new pipeline profiles for the router comparison matrix (prefix cache off, random picker, session
  affinity, precise prefix-cache routing). They're a separate task: the suite works with them as soon as they exist.
