# Generic benchmark loads — design

Date: 2026-12-18 · Status: approved, built 2026-12-18 · Replaces `2026-11-30-benchmark-suite-design.md`

## Intent

One set of inference-perf (v0.7.1) workloads that runs against any model deployed from
`pipeline/profiles/`, with every size worked out from that deployment: its context length, KV cache,
CPU tier, replica count and speed. A new model needs a profile and nothing else.

**Why.** Each model is pushed to its own limit, and that limit gives its price per 1M tokens
(`2026-12-15-token-pricing-design.md`). Comparing models on identical traffic is not the goal.

**Two uses, one of them the main one.**

- *Pricing run (main).* One profile: the strategy the model runs on in production. A model is deployed
  on a single strategy, so its price comes from that one deployment and nothing else. Full job set, with
  repeats.
- *Comparison run (occasional).* The same workloads on another strategy of the same model, to see what
  llm-d adds (with and without the router, with and without the CPU tier), or to try a new strategy
  such as P/D, wide-EP or P2P cache sharing. Workloads only: no shape grid, no prefix-hit runs, no
  repeats.

**Why now.** Qwen3.6-35B-A3B needed a hand-edited copy of the Gemma files (`benchmarks/qwen/`, 60
files): context-bound lengths, prefix counts and stage rates were all reworked by hand from
`--max-model-len=65536`, `kvCache: {gpuTokens: 841183, bytesPerToken: 35511}` and
`peakPrefillThroughput: 35000`. Every one of those edits followed a rule. This design writes the rules
down once.

## Goals

- `benchmarks/generic/` holds each workload once. Sizes are rules, not numbers.
- `pipeline/run-benchmarks.sh` fills the rules in at run time from the profile and the running
  deployment, then runs the jobs in sequence as it does today.
- Each workload's limit is measured and stored on its own. The pricing mix is applied afterwards and
  is not part of this design (the owner will revisit it with more data).
- Repeats of a job use the same stage plan without anyone copying rates by hand.
- A full pricing run of one model fits in about a day: one pass of everything, and repeats only of the
  jobs that set the price.
- What a model was measured with is on record next to its results.
- A docs page explains the strategy and how to run it.

## Non-goals

- The pricing mix weights, the price calculation and the report (`2026-12-15` spec and plan). That
  includes reading the knee out of a result: the runner stores raw results and does not judge them, so a
  knee outside the ladder is found when the results are read, not during the run.
- Cross-model comparison on identical traffic.
- P/D and wide-EP deployments in this version: the runner refuses them with a clear message. They
  come back when such a strategy is introduced; the `2026-11-30` design has the per-pool formulas, and
  the plan label and job sets already leave room for them.
- Building or mirroring the inference-perf image.
- Committed per-model folders.

## Anti-goals

- A run whose sizes cannot be reconstructed afterwards.
- Stage plans that differ between repeats of the same job on the same deployment.
- A silent fallback: a missing input (context length, KV tokens) must stop the run with the fix named,
  never substitute a default that makes the numbers look plausible.
- Breaking plain folders: `benchmarks/manual/` (Gemma, hand-written) must keep running unchanged.

## Constraints

- inference-perf v0.7.1 config schema (`StrictBaseModel`: unknown keys fail).
- Tools already required by the pipeline only: bash, `kubectl`, `yq`, `python3` (stdlib).
- The profile is read through `pipeline/deploy.sh <profile> --env` and `--dry-run`; no second profile
  parser.
- Results path, decided by the owner:
  `gs://$BENCH_BUCKET/inference-perf/<model>/<plan>/<run date>/<job>/{timestamp}`. `<plan>` is a short
  label for the strategy: `tiered`, `epp`, `direct` today, and any new one later (`pd`, `wide-ep`,
  `p2p`). The runner accepts any lower-case label; only `direct` has a meaning to it (the `/direct`
  endpoint).
- Sequence, decided by the owner: job, `deploy.sh --delete`, `deploy.sh`, next job.
- The `direct` Service and `/direct` route are created beforehand by the operator
  (`pipeline/docs/guides/08-direct-baseline.md`).

## Approaches

1. **One generic folder, filled in at run time (picked).** One copy of each workload; a new model needs
   no benchmark work. The numbers a model ran with are not in git, so the runner saves the filled-in
   files with the results.
2. **A generator that writes a committed folder per model** (the `2026-11-30` design). Every number is
   reviewable in git and one model can be hand-tuned, but folders drift from the rules and a rule change
   means regenerating all of them.
3. **Generic folder plus a hand-written values file per model.** No computing, but the hand-editing
   only moves to a smaller file.

The owner picked 1, with the record-keeping of 2. From the `2026-11-30` design this one keeps the
capacity formula and the inputs table; its layout, CLI and committed suites are dropped.

## Layout

```
benchmarks/
├── generic/                 # NEW: one file per workload, sizes as rules
│   ├── gp-chat.yaml  gp-chat-sweep.yaml  gp-heavy-tail.yaml  gp-multiturn.yaml  gp-shared-prefix.yaml
│   ├── agentic-replay.yaml  voicebot-replay.yaml
│   ├── prefix-hit-0-none.yaml  prefix-hit-50-hbm.yaml  prefix-hit-50-cpu.yaml
│   ├── prefix-hit-90-hbm.yaml  prefix-hit-90-cpu.yaml
│   ├── shape.yaml           # one template for the whole shape grid
│   ├── suite.yaml           # shape grid, default cells, the pricing and compare job sets
│   └── README.md
├── manual/                  # unchanged: the hand-written Gemma files and their test plan
└── qwen/                    # REMOVED: replaced by generic/
pipeline/
├── run-benchmarks.sh        # extended
├── lib/bench.py             # NEW: inputs -> capacity -> rule values; self-check in __main__
└── docs/benchmarking.md     # NEW: strategy and how to run
```

## Rules in the workload files

A rule is `${{ expression }}` in place of a value. The file stays valid YAML before it is filled in
(the rule reads as a string), so editors and linters keep working.

```yaml
data:
  type: shared_prefix
  shared_prefix:
    num_groups: ${{ prefix_groups_cpu }}
    num_prompts_per_group: ${{ ceil(max_stage_requests / prefix_groups_cpu) }}
load:
  type: poisson
  stages: ${{ rate_stages(input=4000, cached=0.5, output=256) }}
```

`lib/bench.py` evaluates the expression with a fixed set of names (the variables and functions below)
and nothing else: no builtins, no attribute access. An unknown name stops the run and names the file
and line. A list result is written as a YAML flow list.

The existing placeholders (`<http://GATEWAY_IP>`, `<bucket>`, `<namespace>`, ...) and the runner's
substitutions for model name, tokenizer path, service account and results path stay as they are.

## Inputs

| Name | Meaning | Source, first hit wins |
| --- | --- | --- |
| `ctx` | context limit, tokens | `--max-model-len` in the profile args; else **refuse** |
| `pods` | router endpoints | `MS_REPLICAS`; else `.spec.replicas` in the dry-run render |
| `kv_tokens` | GPU KV tokens per pod | profile `modelserver.kvCache.gpuTokens`; else **refuse** |
| `kv_bytes` | KV bytes per token | profile `modelserver.kvCache.bytesPerToken`; needed only with a CPU tier |
| `cpu_tokens` | CPU-tier tokens per pod | `cpu_bytes_to_use` in the render ÷ `kv_bytes`; 0 without a tier |
| `max_seqs` | running sequences per pod | `--max-num-seqs` in the profile args; else **refuse** |
| `prefill_tps` | prefill tokens/s per pod | `peakPrefillThroughput` in the rendered router config; else **refuse** |
| `tpot` | decode s/token at saturation | `BENCH_TPOT`; else a live probe (below) |
| `workload_ctx` | context used to stretch workloads | `BENCH_WORKLOAD_CONTEXT`; else `ctx` |

A refusal names the fix, for example: `no modelserver.kvCache.gpuTokens in <profile>: deploy it, then
copy the line './deploy.sh <profile> --kv-cache' prints`.

**Probe for `tpot`** (from the `2026-11-30` design). After the first deploy, `kubectl run --rm -i` with
`SMOKE_IMAGE` sends non-streaming completions with `ignore_eos`, `max_tokens` 1 and 201, three of
each, and takes the medians: `t = (t201 − t1) / 200`, `tpot = 1.8 × t`. The 1.8 is the idle-to-saturation
ratio seen on Gemma 4 31B / RTX PRO 6000 (46 to 84 ms per token); `BENCH_TPOT_FACTOR` overrides it.

**Capacity file.** Inputs and derived values are written once to
`.build/bench/<deployment>/capacity.json` and reused by every later run of that deployment, whatever
the run date or plan label. That keeps the repeats of a pricing run on one stage plan. For a comparison
run, `epp` and `direct` are the same pods with and without the router, so they share the file and
compare stage for stage; a different profile is a different deployment with its own file, and
`BENCH_CAPACITY_FILE=<path>` makes it use the priced deployment's stages when the two must match. The file records where each input came from.

The file is never reused silently after a change: if an input read from the profile, or `BENCH_TPOT`,
differs from what the file holds, the run stops, lists the differences and names `--recalc`, which
rebuilds the file (and probes `tpot` again unless `BENCH_TPOT` is set).

## Capacity model

Kept from the `2026-11-30` design, where it matched three measured Gemma knees within 30%. Per workload,
with `ctx_in` the tokens a request holds in KV, `new_in` the tokens it has to prefill (uncached), and
`out` its output tokens:

```
c_max  = pods × min(kv_tokens / (ctx_in + out), max_seqs)     concurrent requests held
e2e    = new_in / prefill_tps + out × tpot                    seconds per request at saturation
rate   = min(c_max / e2e, pods × prefill_tps / new_in)       req/s ceiling
users  = rate × (e2e + think)                                 for workloads counted in users or sessions
```

The second term of `rate` is new here: all requests on a pod share its prefill speed, so long inputs
with short outputs are prefill-bound (Qwen, 49,152 in / 128 out: 8 × 35,000 / 49,152 = 5.7 req/s, where
the first term alone gives about 34). The three Gemma rows are decode-bound and do not exercise it, so
the self-check adds that Qwen cell.

Functions available to rules:

| Function | Returns |
| --- | --- |
| `rate_stages(input, output, cached=0, duration=180)` | Poisson stages: one near-idle stage at 0.2 req/s for 120 s, then `rate × {0.5, 0.7, 0.85, 1.0, 1.15, 1.4}`, each × `BENCH_RATE_SCALE` (default 1). Six stages, not ten: the formula places the knee within about 30%, so six around it still bracket it |
| `user_stages(ctx_in, new_in, output, think, per_user)` | `concurrency_level` stages at `users × {0.1, 0.25, 0.5, 0.75, 1.0, 1.25, 1.5}`, `num_requests = per_user × level` |
| `session_stages(ctx_in, new_in, output, think, duration=600)` | `concurrent_sessions` stages at `users × {0.25, 0.5, 0.75, 1.0, 1.25}` with a fixed window: five, because each takes 10 minutes |
| `max_stage_requests` | requests in the largest stage of this file (rate × duration), for length tables and prompt pools |
| `pow2_floor(x)`, `pow2_ceil(x)`, `ceil`, `floor`, `min`, `max`, `round` | arithmetic |

If a job's knee falls outside its ladder (stage 1 already fails, or the last stage still passes), rerun it
with `BENCH_RATE_SCALE` set; the scale is recorded with the run.

*My call, differs from what was said in the conversation:* rate-based jobs take their stages from the
formula, not from an inference-perf sweep. A sweep picks different rates on every run, so repeats could
not share a stage plan without copying rates by hand. `gp-chat-sweep.yaml` stays as an optional job to
check the formula against a real probe; it is not in the default set.

## Workload rules

Qwen and Gemma columns show what the rules give for the two tiered profiles today (Qwen: `ctx` 65,536,
`kv_tokens` 841,183, `cpu_tokens` 3,023,688; Gemma: 32,768, 700,000, 1,426,407; 8 pods each).

| Workload | Rule | Qwen | Gemma |
| --- | --- | --- | --- |
| `gp-chat` | input lognormal mean 1,500 (50–8,000), output 300: fixed, describes users | same | same |
| `gp-multiturn` | conversation shape fixed; client `max_model_len = ctx` | 65,536 | 32,768 |
| `gp-heavy-tail` | input max `workload_ctx × 27/32`, mean `/16`, std `/8`; output 250 | 55,296 / 4,096 / 8,192 | 27,648 / 2,048 / 4,096 |
| `agentic-replay` | sessions whose largest call ≤ `workload_ctx × 3/4` | 49,152 | 24,576 |
| `gp-shared-prefix` | prefix `min(6000, ctx/4)`; `num_groups = pow2_ceil(1.5 × kv_tokens / prefix)`: more than one pod's GPU cache holds, so the no-EPP arm evicts | 256 | 256 |
| `prefix-hit-*-hbm` | 4,000 in / 256 out; prefixes per pod `pow2_floor(kv_tokens / (8 × 4,256))`: stays in GPU KV | 16 per pod, 128 | 16 per pod, 128 |
| `prefix-hit-*-cpu` | prefixes per pod `pow2_floor((kv_tokens + cpu_tokens / 2) / 4,256)`: reuse distance past the GPU cache, inside GPU + CPU. Skipped when `cpu_tokens` is 0 | 512 per pod, 4,096 | 256 per pod, 2,048 |
| `voicebot-replay` | the stated business load (25, 45, 70, 110, 160 calls) plus `users × {1.0, 1.25}` when above 160 | — | — |
| shape grid | below | | |

4,256 = prefix + question + output of one prefix-hit request, which is how much cache each request
displaces. `num_prompts_per_group = ceil(max_stage_requests / num_groups)` everywhere.

*My call:* heavy-tail and agentic stretch with the context window, chat and multi-turn do not.
`BENCH_WORKLOAD_CONTEXT=32768` sizes the two stretching workloads as for a 32k model without touching
the shape grid, so the owner can change this later with one setting.

## Shape grid

`shape.yaml` is one template; `suite.yaml` defines the cells:

```yaml
shape:
  inputs: [1/128, 1/64, 1/32, 1/16, 1/8, 1/4, 3/8, 3/4]    # fractions of ctx
  outputs: [128, 256, 512, 1024, 1536, 2048]
  default:                                                   # run when no job is named
    - [1/128, 128]
    - [1/128, 512]
    - [1/128, 2048]
    - [1/16, 128]
    - [1/16, 512]
    - [1/16, 2048]
    - [1/4, 128]
    - [1/4, 512]
    - [1/4, 2048]
    - [3/4, 128]
    - [3/4, 512]
    - [3/4, 2048]
    - [1/32, 1024]      # interior cells: test that cost is linear in input and output
    - [1/8, 1536]
    - [3/8, 256]
```

`suite.yaml` also names the job sets, which jobs need a cold cache, and which are repeated:

```yaml
sets:
  pricing: [gp-chat, gp-heavy-tail, gp-multiturn, gp-shared-prefix, agentic-replay, voicebot-replay,
            prefix-hit, shape]          # prefix-hit and shape stand for their default runs
  compare: [gp-chat, gp-heavy-tail, gp-multiturn, gp-shared-prefix, agentic-replay, voicebot-replay]
cold: [gp-multiturn, gp-shared-prefix, agentic-replay, voicebot-replay, prefix-hit]   # reset before these
repeat:                                  # what sets the price: run BENCH_REPEATS times in a pricing run
  shape: fit                             # the 12 corner and edge cells, not the 3 interior ones
  jobs: [prefix-hit-0-none, prefix-hit-50-cpu, prefix-hit-90-cpu]
```

At `ctx` 65,536 the inputs are 512, 1024, 2048, 4096, 8192, 16384, 24576, 49152: the matrix the owner
chose for Qwen, and the same 15 default cells. At 32,768 they are 256 to 24,576. Jobs are named
`shape-<input>x<output>` with the real numbers, and any cell of the grid can be named explicitly. Stages
come from `rate_stages(input, output)`, with 300 s stages when output ≥ 1,024. Prompts stay real text
(`data.type: synthetic`) because of speculative decoding.

## Runner changes (`pipeline/run-benchmarks.sh`)

Usage: `./run-benchmarks.sh -e <env> <profile> <plan> <jobs dir> [--set pricing|compare] [job ...]`.

- **Job set.** No job names: the `pricing` set (26 jobs on a profile with a CPU tier). `--set compare`
  runs the six workloads only. Named jobs win over both. Folders without a `suite.yaml` run every file,
  as today.
- **Plan label.** Free text (`[a-z0-9-]+`) instead of the fixed three names.

- **Rules.** If a file contains `${{`, it is filled in by `lib/bench.py`; files without rules pass
  through as today.
- **Shape jobs.** With a `suite.yaml` in the folder, `shape-*` jobs are produced from `shape.yaml`.
  This replaces the `shape-defaults.txt` list.
- **Capacity.** Built once per deployment and type as described above, including the `tpot` probe.
- **Repeats.** A pricing run does one pass of the whole set, then repeats only the jobs under `repeat:`
  in `suite.yaml` until each has `BENCH_REPEATS` runs (default 3): the 12 fit cells, which give `w`, and
  the 0% and CPU-tier prefix-hit runs, which give `c`. The workloads, the HBM prefix-hit runs and the
  interior shape cells run once. Each repeat writes under the same results path with its own
  `{timestamp}`; done markers are per repeat. `--set compare` and named jobs never repeat unless
  `BENCH_REPEATS` is set explicitly.
- **Cold cache.** The reset happens only before jobs listed under `cold:` in `suite.yaml`, the ones that
  measure caching or would be flattered by a warm one. Shape cells, `gp-chat` and `gp-heavy-tail` send
  prompts nothing else sends, so they run back to back: each shape cell gets its own `base_seed`
  (from its input and output size), and every repeat a different one again, so no run can hit what an
  earlier one left behind. `BENCH_RESET=redeploy` (default: delete, then deploy), `pods` (delete the
  model-server pods and restart the EPP, a few minutes faster), `none`, or `always` (reset before every
  job, as the runner does today). Replaces `BENCH_REDEPLOY`. Folders without a `suite.yaml` reset before
  every job, as today.
- **Record.** After each job the filled-in job file and the job log are copied with `gcloud storage cp`
  to `inference-perf/<model>/<plan>/<run date>/_run/<job>.r<repeat>.{yaml,log}`, and `capacity.json`
  to that `_run/` folder: beside the job folders, not inside them, so nothing that reads a job's
  `{timestamp}` folders meets it. Without `gcloud` on the machine the runner warns once and keeps them
  only under `.build/bench/`.
- **Dry run.** `--dry-run` needs no cluster: `tpot` must then come from `BENCH_TPOT` or an existing
  capacity file.
- **Refusals.** P/D and wide-EP profiles; missing inputs.

New settings, added to the allowed names in `lib/env.sh`: `BENCH_TPOT`, `BENCH_TPOT_FACTOR`,
`BENCH_RATE_SCALE`, `BENCH_RESET`, `BENCH_REPEATS`, `BENCH_WORKLOAD_CONTEXT`, `BENCH_CAPACITY_FILE`.

## Time budget

For a deployment like Qwen tiered (8 pods, about 12 minutes per redeploy):

| Part | Jobs | About |
| --- | --- | --- |
| Shape cells, first pass | 15 | 6.2 h (20 min each, 32 min when output ≥ 1,024), no resets |
| Prefix-hit, first pass | 5 | 2.7 h with resets |
| Workloads | 6 | 3.8 h with 4 resets |
| **First pass** | 26 | **about 12.5 h** |
| Each repeat of what sets the price | 12 + 3 | about 6.4 h |
| **Pricing run, 3 runs of the priced jobs** | | **about 25 h** |
| Comparison run | 6 | about 4 h |

## Documentation

- `pipeline/docs/benchmarking.md`: what is measured and why (limits per workload, the shape grid for
  `w`, the prefix-hit runs for `c`), how sizes follow from the profile, how to run a pricing run and a comparison run (settings, resume, repeats, dry run), what to check in a result (knee inside the ladder, cached share,
  CPU-tier hits), time budget.
- `pipeline/README.md`: a row in the documentation table and in the commands table.
- `2026-11-30-benchmark-suite-design.md` and its plan: a "superseded by" line at the top.
- `2026-12-15-token-pricing-design.md`, "Measuring the weights": the grid is described as fractions of
  the context length, pointing here.
- `benchmarks/manual/gp-test-plan.md`: one line pointing at the generic set for new models.

## Testing

- `python3 pipeline/lib/bench.py` self-check:
  - the three measured Gemma rows of the `2026-11-30` design within 30%;
  - Qwen `shape-49152x128` is prefill-bound at about 5.7 req/s;
  - a changed input against an existing capacity file is refused;
  - two shape cells, and two repeats of one cell, get different seeds;
  - Qwen tiered inputs give prefix groups 128 and 4,096, shared-prefix groups 256, grid inputs 512 to
    49,152 and the 15 default cells;
  - an unknown name in a rule, and a missing input, fail with the file and the fix.
- `pipeline/test.sh`: dry-run of `benchmarks/generic` for the Qwen and Gemma tiered profiles with
  `BENCH_TPOT` set: every job parses, no `${{` or `<...>` left, the pricing set is 26 jobs for a tiered
  profile (4 `gp-*`, agentic, voicebot, 5 prefix-hit, 15 shape cells) plus 2 × 15 repeat runs, a reset is
  planned before 9 of the 26, `--set compare` is 6, a named non-default shape cell renders, `benchmarks/manual` still renders unchanged.
- Not tested here: a real run on a cluster. The first run on Qwen is the acceptance test; compare its
  knees with the formula and adjust the ladder fractions if they sit at an edge.

## Changes made while building (2026-12-18)

- A dry run never writes the shared `capacity.json`; it uses `capacity.dry-run.json` in its run folder.
- `BENCH_CAPACITY_FILE` is used as it is, with no comparison against the profile's inputs.
- A shape cell must leave 64 tokens of the context free; an exact fit is dropped.
- `suite.yaml` has `min_context`: `voicebot-replay` needs 32,768, `prefix-hit` 8,192. Below that they are left out.
- A rerun with `BENCH_RATE_SCALE` other than 1 gets `-x<scale>` in its file names and done marker.
- The decode probe refuses HTTP errors and values outside 0.002 to 1 s per token.
- Not built: `--set compare` honouring `BENCH_REPEATS`; a fallback to the hbm prefix-hit runs for repeats when
  there is no CPU tier; ending a job whose pod never starts before `BENCH_JOB_TIMEOUT`.

## Changed after the first cluster run (2026-12-18): measured rate replaces the capacity model

The "Capacity model" section above, and what the "Inputs" and "Runner changes" sections say about it, are no
longer what is built. `pipeline/docs/benchmarking.md` describes the current behaviour.

What the first run on Qwen3.6-35B-A3B showed: the model placed the `gp-chat` stages at 93 to 261 req/s. Its
rate was the prefill limit (8 pods x 35,000 tokens/s / 1,500 input tokens = 187 req/s), which assumes every
GPU prefills at peak while it also decodes. The decode figure came from an idle probe (4.03 ms/token) times an
assumed 1.8. The load generator ran out of local ports. The rates still had to be scaled by hand.

Decided with the owner: stop predicting.

- One measured number per deployment, `BENCH_CHAT_RATE`: the `gp-chat` rate at the knee, read from the
  `gp-chat-sweep` report. `BENCH_CHAT_E2E` (default 6 s) is the request latency at that rate.
- Every job's load is that rate scaled by request cost: `uncached input + 0.1 x cached input + 4 x output`,
  the price list's current weights. The stage ladders are unchanged.
- Removed: the decode probe, `BENCH_TPOT`, `BENCH_TPOT_FACTOR`, `BENCH_RATE_SCALE`, `BENCH_CAPACITY_FILE`,
  `capacity.json` and `--recalc`, and the inputs `--max-num-seqs` and `peakPrefillThroughput`.
- A comparison run uses the priced deployment's `BENCH_CHAT_RATE`.
- Token sizes (shape grid, prefix groups, long-input workloads) still come from the profile, as designed.

Known cost: the weights 4 and 0.1 are assumptions, so the scaled rate is rough for jobs unlike `gp-chat`
(long-input shape cells most of all). No memory limit is modelled.

Also changed the same day: every workload uses 8 workers and 8 CPUs, as the hand-written files do, and the
load-generator pod's local port range is widened to 1024-65535.

## Left to the builder

- The exact `ctx_in`, `new_in` and `think` values for multi-turn, agentic and voicebot (estimates from
  each file's own header are fine), and the ladder fractions.
- How `lib/bench.py` is split, and how the runner calls it.
- How the `pods` reset finds the EPP deployment.
- The wording of the docs page.
