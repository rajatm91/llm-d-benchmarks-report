# EPP vs no-EPP test plan: Gemma 4 31B-it, 1 x g4-standard-384

Question: on the same 8 vLLM replicas (TP=1, `profiles/gemma-4-31b-g4-384-gke.yaml`), how much
general-purpose traffic does the llm-d EPP serve within SLO compared with plain load balancing, and
where does the gain come from?

Only the router changes between runs. The vLLM pods, args, image and workload files stay the same.

## Arms

| Arm | Front door | Router values (`pipeline/combos/gemma-4-31b-g4-384/`) |
|---|---|---|
| B | Gateway, no EPP (round-robin over the pods) | none: `pipeline/docs/guides/08-direct-baseline.md` |
| C | Gateway + EPP, random pick | `router-c-random.values.yaml` |
| D | Gateway + EPP, load scorers only | `router-d-load.values.yaml` |
| E | Gateway + EPP, production (prefix affinity + load) | `router-e-tuned.values.yaml` |
| E0 | Gateway + EPP, guide defaults | `router.values.yaml` |

What each comparison answers:

- **E vs B:** the headline: what the EPP is worth.
- **C vs B** at 0.2 req/s: the latency the EPP hop adds.
- **D vs B:** what load balancing alone is worth.
- **E vs D:** what prefix affinity adds on top.
- **E vs E0:** what the tuning in `router-e-tuned` bought.

## Workloads (`benchmarks/manual/`)

| File | Traffic | Load | What it isolates |
|---|---|---|---|
| `gp-chat.yaml` | unique prompts, in ~1.5k / out ~300 | Poisson 0.2-24 req/s | load balancing only (no prefix reuse): the control |
| `gp-shared-prefix.yaml` | 128 tenants x 6k system prompt | Poisson 0.2-24 req/s | prefix affinity when prefixes outgrow one pod |
| `gp-heavy-tail.yaml` | in mean 2.5k, up to 24k | Poisson 0.2-10 req/s | prefill hot-spots, p99 TTFT |
| `gp-multiturn.yaml` | conversations, 2-20 turns, think time | 16-320 users | conversation stickiness |
| `agentic-replay.yaml` | 5,155 real agent sessions (tau2, SWE-bench, BrowseComp, AppWorld) with tools, <= 24k per call | 8-128 concurrent sessions | agent sessions: growing histories, tool calls, shared tool definitions |
| `voicebot-replay.yaml` | the voicebot workload | 25-160 calls | the production use case |
| `shape-<input>x<output>.yaml` (13 files) | real text, fixed input x output lengths, 13 cells | Poisson sweep per cell | pricing: the output-token weight `w` |
| `prefix-hit-*.yaml` (5 files) | 4k in / 256 out at 0 / 50 / 90% shared prefix, two working sets | Poisson sweep per run | pricing: the cached-input weight `c` |

inference-perf runs one data generator per job, so a single mixed-traffic run is not possible. The
four workloads stand in for the parts of a real mix.

## SLO and headline metric

A request is good if TTFT <= 1000 ms and TPOT <= 100 ms (the `x-slo-*` headers in each file).

- **Goodput:** the share of requests that are good, per stage.
- **Headline:** the highest stage where goodput is at least 95%, per workload and arm.
- **Also report per stage:** p50/p99 TTFT, p50/p99 TPOT, throughput (output tokens/s), and the
  prefix-cache hit rate (`vllm:prefix_cache_hits_total / vllm:prefix_cache_queries_total`).
- **Also report the spread between pods:** the stddev of `vllm:num_requests_running` and of
  `num_requests_waiting`. It is the direct evidence of balancing.

For `agentic-replay` the SLO is TTFT <= 2000 ms (agent steps have long cached prefixes and no human
reading each token). Also report session completion time and the share of failed calls: an HTTP 400
there usually means a call overflowed 32k or Gemma's tool-call JSON broke the session.

Count requests from the client (`request_lifecycle`). Prometheus counter totals read 2x high on the
vLLM v0.34 Rust frontend.

## Phases

### 0. Ready the deployment (once)

1. Deploy the profile with arm E and check the vLLM log:
   - `GPU KV cache size: N tokens`
   - the maximum concurrency line
   - no FP8 or attention-backend warnings.
2. **`peakPrefillThroughput` is calibrated for FP8: 8023 tok/s** (2026-12-08), in
   `router-e-tuned.values.yaml` and `router.values.yaml`. Re-run `pipeline/docs/fine-tuning.md` if
   the quantization, TP or `--max-num-batched-tokens` changes.
3. **Resize `gp-shared-prefix.yaml`.** Use the measured KV size: one pod must not hold all prefixes,
   and all 8 together must. See the sizing comment in that file.
4. **Smoke test.** Send one `/v1/chat/completions` request with `tools` and check that `tool_calls` is
   filled in. Send one `/v1/completions` request through the Gateway and one through the `-direct`
   Service.
5. **Quality check.** FP8 weights and FP8 KV are uncalibrated. Run a short eval before trusting any
   numbers for production.

### 1. Find the saturation point (arm E, ~25 min)

Run `gp-chat.yaml` once with `load.stages` replaced by an automatic sweep:

```yaml
    load:
      type: poisson
      sweep: {type: linear, num_stages: 8, stage_duration: 180}
```

Pick fixed stages so that about two stages sit past saturation, then write them back into **every**
Poisson workload. Stages must be identical across arms. A sweep picks its own rates each run, so it
cannot be used for the comparison itself.

### 2. Headline: B vs E (all workloads)

| Workload | Arms | Time per run |
|---|---|---|
| gp-chat | B, E | ~25 min |
| gp-shared-prefix | B, E | ~25 min |
| gp-heavy-tail | B, E | ~22 min |
| gp-multiturn | B, E | ~40 min |
| agentic-replay | B, E | ~45-60 min (check the first run) |

About 5 h in total.

### 3. Attribution (where the gain comes from)

| Workload | Arms | Answers |
|---|---|---|
| gp-chat | C (first two stages only), D | EPP overhead; load balancing alone |
| gp-shared-prefix | D, E0 | prefix affinity vs load; tuning |
| gp-multiturn | D, E0 | same, for conversations |
| gp-heavy-tail | D | whether token-load scoring fixes p99 TTFT |
| agentic-replay | D | prefix affinity vs load for agent sessions |

About 4 h in total.

### 4. Repeats

Run the phase 2 pairs two more times, so each has three runs. Report the median and the min-max
range. A gap smaller than the run-to-run range is not a result.

About 7 h in total.

### 5. Optional: topology T2 (TP=1, DP=4, 2 pods)

Run `gp-shared-prefix` and `gp-multiturn` with three arms: B, EPP routing to pods, and EPP routing to
DP ranks. This only matters if the 2-pod layout is a real option for you.

### 6. Pricing runs (token weights)

> For any other model, and for new Gemma runs, use the generic workloads and `pipeline/run-benchmarks.sh`:
> `pipeline/docs/benchmarking.md`. The files below are the hand-written Gemma 4 set.

For the rate card (`docs/superpowers/specs/2026-12-15-token-pricing-design.md`, "Measuring the
weights"). All on the deployment being priced: `profiles/gemma-4-31b-tiered-g4-384-gke.yaml`, arm E
(`t1-e`). The knee is read afterwards at the tier's limits (Standard: p90 TTFT <= 3 s, p90 TPOT <=
500 ms), not at the 1000 ms / 100 ms of the `x-slo-*` headers.

| Runs | File | Gives |
|---|---|---|
| 12 cells: input 256, 1000, 4000, 16000 x output 64, 256, 1000 | `shape-<input>x<output>.yaml` | `w` |
| 1 cell: input 24000, output 256 | `shape-24000x256.yaml` | whether long context needs its own price band |
| 0%; 50% and 90% at an HBM and a CPU-tier working set (5 runs) | `prefix-hit-*.yaml` | `c` |
| 128 tenants x 6k system prompt | `gp-shared-prefix.yaml` | the real cached share with many system prompts |
| voicebot | `voicebot-replay.yaml` | replaces agentic-replay as the stand-in for voice bots (20% of the mix) |

- **Three runs each.** The first run of a grid cell uses the sweep; runs 2 and 3 use fixed stages
  copied from its log, so all three share one stage plan. The knee is taken per run and the rate card
  uses the median run.
- **Restart the vLLM pods before every run.** The grid sends the same prompts on every run (same
  seed), so a cache left in HBM or in the CPU tier turns a repeat into a cached run.
- **Record per run:** the measured cached share (`cached_tokens / prompt_tokens`) and the draft
  acceptance from vLLM's spec-decode counters.

A sweep run takes about 35 min (probe + 10 stages x 180 s). 18 grid runs x 3 is about 32 h, plus about
3 h for `gp-shared-prefix` and `voicebot-replay` x 3.

## Run hygiene

- **Order:** alternate arms (B, E, B, E ...) instead of all B then all E, so drift (thermals, node
  neighbours) does not favour one arm.
- **Between runs:**
  - Reset the prefix cache: restart the pods, or `POST /reset_prefix_cache` on each.
  - Wait for all 8 pods to be ready.
  - Delete the previous Job.
- **Before each run, check:**
  - The `<arm>` folder in the GCS path matches the arm under test.
  - `base_url` points at the Gateway for C/D/E/E0, or at the `-direct` Service for B.
  - The EPP log shows the expected plugins.
- **Discard a run** if any pod restarted, the client logged connection errors, or a stage ended with
  requests still queued in the client.
- **Keep constant:** seeds (`base_seed: 42`), spec decode (4 draft tokens) and the inference-perf
  version (0.7.1).

## Expected outcome (hypotheses to confirm or reject)

| Workload | Expectation for E vs B |
|---|---|
| gp-chat | Small gap, mostly in p99 TTFT near saturation (load balancing only). |
| gp-shared-prefix | Large gap: hit rate near 100% vs low, more req/s within SLO. |
| gp-heavy-tail | p99 TTFT lower with E: long prompts no longer stack on one pod. |
| gp-multiturn | Large gap: about 1 in 8 turns hits the cache with B, almost all with E. |
| C vs B at 0.2 req/s | A few ms of extra TTFT from the EPP hop. |
