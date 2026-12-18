# Benchmarking a deployment

How a deployment is load-tested with inference-perf (v0.7.1), what the results are used for, and how to run it.
One command runs every workload against one deployment and stores the results in GCS:

```bash
./run-benchmarks.sh -e <env> profiles/<name>.yaml <plan> ../benchmarks/generic
```

The workloads in `benchmarks/generic/` are the same for every model. Their sizes (prompt lengths, number of
system prompts, request rates) are worked out from the profile, so a new model needs a profile and no new
workload files.

## Strategy

### Two kinds of run

| Run | What for | Deployment | Jobs |
| --- | --- | --- | --- |
| **Pricing** (default) | The price per 1M tokens of a model | The one strategy the model runs on in production | All: six workloads, the prefix-hit runs, the shape grid. What sets the price runs three times. |
| **Comparison** (`--set compare`) | How much a strategy gains over another (with or without the router, a new strategy such as P2P cache) | Each strategy in turn, same model and hardware | The six workloads, once |

A price needs one deployment only, because production serves a model on one strategy. A comparison is an
occasional study, run when a new strategy is introduced.

### What is measured

| Jobs | Load | Gives |
| --- | --- | --- |
| `gp-chat` | Unique chat-length prompts, open loop | The knee for plain chat. Nothing to cache: the control workload |
| `gp-heavy-tail` | Mostly short prompts, some as long as the context allows | Tail latency when long prompts share pods with short ones |
| `gp-multiturn` | Conversations that grow turn by turn, closed loop | Users served when the history is cached |
| `gp-shared-prefix` | Many tenants, each with its own 6,000-token system prompt | The cached share with many system prompts; where prefix routing shows |
| `agentic-replay` | Recorded coding-agent sessions | Sessions served at once, tool calls included |
| `voicebot-replay` | Recorded voice-bot calls | Calls served at once, against the stated business load |
| `prefix-hit-*` (5) | One shape (4,000 in / 256 out) at 0%, 50% and 90% cached, at a working set that fits the GPU cache and one that spills into the CPU tier | `c`, the price weight of a cached input token |
| `shape-<input>x<output>` (15 by default) | Fixed input and output lengths, no reuse | `w`, the price weight of an output token |

Every job runs stages of rising load. The **knee** of a job is the highest stage that still meets the tier's
latency limits (Standard: p90 TTFT <= 3 s, p90 TPOT <= 500 ms). Reading the knee and fitting `w` and `c` from
the results is done afterwards from the inference-perf reports; this script does not do it. The method is in
`docs/superpowers/specs/2026-12-15-token-pricing-design.md`, "Measuring the weights".

### Sizes come from the profile

| Input | Read from | Missing |
| --- | --- | --- |
| Context length | `--max-model-len` in `modelserver.args` | Refused |
| Pods | `modelserver.replicas` | Refused |
| GPU KV cache, tokens per pod | `modelserver.kvCache.gpuTokens` | Refused: deploy, then copy the line `./deploy.sh <profile> --kv-cache` prints |
| KV bytes per token | `modelserver.kvCache.bytesPerToken` | Refused if there is a CPU tier |
| CPU tier, bytes per pod | `cpu_bytes_to_use` in the rendered model server | No tier: the two `prefix-hit-*-cpu` jobs are left out |
| Requests per pod | `--max-num-seqs` | Refused |
| Prefill speed, tokens/s per pod | `peakPrefillThroughput` in the router values ([Fine-tuning](fine-tuning.md)) | Refused |
| Decode time per token at saturation | `BENCH_TPOT`, else measured once on the live deployment: the time 201 tokens take over 1 token, x 1.8 (`BENCH_TPOT_FACTOR`) | Measured |

From these the script predicts, for a request of a given shape, the rate the deployment can hold:

```text
held at once  = pods x min(GPU KV tokens / (context in + output), requests per pod)
seconds each  = new input / prefill speed + output x decode time per token
rate          = min(held at once / seconds each, pods x prefill speed / new input)
users         = rate x (seconds each + think time)
```

The stages are then placed around that prediction, so the knee falls inside them:

| Kind of job | Stages |
| --- | --- |
| Open loop (rates) | 0.2 req/s for 120 s (near idle), then 0.5, 0.7, 0.85, 1.0, 1.15 and 1.4 x the predicted rate, 180 s each (300 s when the output is 1,024 tokens or more) |
| Closed loop (users) | 0.1, 0.25, 0.5, 0.75, 1.0, 1.25 and 1.5 x the predicted users |
| Sessions (agentic) | 0.25, 0.5, 0.75, 1.0 and 1.25 x the predicted sessions, 600 s each |
| Voice bot | 25, 45, 70, 110 and 160 calls (the business load), then 1.0 and 1.25 x the prediction if that is above 160 |

The prediction is a model, not a measurement. If the first stage of a job already misses the limits, or the
last one still meets them, rerun that job with `BENCH_RATE_SCALE` (for example `0.5` or `2`). Such a rerun is kept apart: its files and marker end in `-x0.5`.

Other sizes follow the same inputs:

| Size | Rule | Qwen3.6-35B-A3B tiered (65,536 context) |
| --- | --- | --- |
| Shape grid inputs | 1/128, 1/64, 1/32, 1/16, 1/8, 1/4, 3/8, 3/4 of the context | 512 ... 49,152 |
| Shape grid outputs | 128, 256, 512, 1,024, 1,536, 2,048 | same |
| `gp-heavy-tail` input | max 27/32 of the context, mean 1/16, std 1/8 | 55,296 / 4,096 / 8,192 |
| `agentic-replay` sessions kept | largest call <= 3/4 of the context | 49,152 |
| `gp-shared-prefix` system prompts | 6,000 tokens each (a quarter of the context if that is less); next power of two above 1.5 x GPU KV tokens / 6,000 | 256 |
| `prefix-hit-*-hbm` prefixes | pods x power of two below GPU KV tokens / (8 x 4,256) | 128 |
| `prefix-hit-*-cpu` prefixes | pods x power of two below (GPU KV tokens + CPU-tier tokens / 2) / 4,256 | 4,096 |

`gp-chat`, `gp-multiturn` and `voicebot-replay` keep their lengths on every model, so their results compare
across models. The other jobs stretch with the context, so a model is tested at its own limit.

### The shape grid

The full grid has 48 cells. Fifteen run by default: twelve corner and edge cells (inputs 1/128, 1/16, 1/4 and
3/4 of the context x outputs 128, 512 and 2,048), which carry the fit of `w`, and three interior cells, which
check that cost is linear in input and output. Any other cell runs when named: `shape-1024x256`. The lists are
in `benchmarks/generic/suite.yaml`.

### Repeats and resets

The pricing set runs every job once. Then the jobs that set the price run again until each has three runs
(`BENCH_REPEATS`): the twelve fit cells (`w`) and `prefix-hit-0-none`, `prefix-hit-50-cpu`, `prefix-hit-90-cpu`
(`c`). Take the median of the three. Every repeat runs the same stages; a shape cell also gets its own seed per
repeat, so it sends prompts no earlier run sent.

A reset gives a job an empty prefix cache. Only the jobs that measure caching, or that a warm cache would
flatter, get one: `gp-multiturn`, `gp-shared-prefix`, `agentic-replay`, `voicebot-replay` and the prefix-hit
runs. The others send prompts that nothing else sends, and run back to back.

Rough time for a 15-minute redeploy: first pass 12 to 13 hours, each repeat pass about 6.5 hours, a pricing run
about 25 hours, a comparison run about 4 hours per strategy. `BENCH_RESET=pods` is faster than a redeploy.

## How to run it

### Before the first run

1. The profile deploys, and has `modelserver.kvCache` and a calibrated `peakPrefillThroughput`
   ([Fine-tuning](fine-tuning.md)).
2. The env file (or the shell) has `BENCH_BUCKET` and `INFERENCE_PERF_IMAGE`. The deployment's service account
   can write to the bucket.
3. `agentic-replay` and `voicebot-replay` read their traces from the bucket: `benchmarks/manual/gp-test-plan.md`
   says where to put them.
4. Look at the numbers without a cluster. A dry run cannot measure decode speed, so give it one:

```bash
BENCH_TPOT=0.02 ./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-tiered-g4-384-gke.yaml tiered \
  ../benchmarks/generic --dry-run
```

It prints the job list and writes the filled-in job files to `.build/bench/<deployment>/<plan>/<date>/`. A dry
run before the first real run keeps its guessed decode speed to itself (`capacity.dry-run.json` in that
folder); after a real run, leave `BENCH_TPOT` out and a dry run shows the stages of the measured capacity file.

### Pricing run

```bash
tmux new -s bench
./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-tiered-g4-384-gke.yaml tiered ../benchmarks/generic
```

`tiered` is the plan: a label of your choice (lower-case letters, digits, `-`) that names the results folder.
The script deploys the profile if it is not running, measures decode speed once, and runs the jobs in order.

### Comparison run

Run the other strategy on exactly the stages of the priced one, by giving it that deployment's capacity file:

```bash
BENCH_CAPACITY_FILE=.build/bench/qwen3-6-35b-a3b-tiered-g4-384-vllm/capacity.json \
  ./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-g4-384-gke.yaml epp ../benchmarks/generic --set compare
```

The plan `direct` sends the load to `<Gateway>/direct`, past the router. Its Service and HTTPRoute must exist
first: [guide 8](guides/08-direct-baseline.md).

### Single jobs, resume, rerun

```bash
./run-benchmarks.sh -e dev <profile> tiered ../benchmarks/generic gp-chat shape-1024x256   # only these
BENCH_RUN_DATE=2026-12-18 ./run-benchmarks.sh -e dev <profile> tiered ../benchmarks/generic   # resume that day's run
BENCH_RATE_SCALE=0.5 ./run-benchmarks.sh -e dev <profile> tiered ../benchmarks/generic shape-49152x2048
```

A run that is resumed skips what finished (`<job>.r<n>.done` in the local folder). A failed or timed-out job is
written to `summary.tsv` and the run goes on; the script exits 1 at the end if any job did not finish.
`gp-chat-sweep` is not in any set: name it to let inference-perf probe the saturation point itself, as a check
on the predicted rates.

### Settings

| Setting | Default | Meaning |
| --- | --- | --- |
| `BENCH_BUCKET` | required | GCS bucket for results and traces |
| `INFERENCE_PERF_IMAGE` | required | The inference-perf v0.7.1 image |
| `BENCH_ENDPOINT` | the Gateway's address | Where the load goes |
| `BENCH_MODEL` | the profile's model | Model name in requests |
| `BENCH_RUN_DATE` | today | Results folder; reuse a date to resume |
| `BENCH_JOB_TIMEOUT` | `21600` | Seconds per job |
| `BENCH_RESET` | `redeploy` | `redeploy`: `deploy.sh --delete`, then deploy. `pods`: delete the model-server pods and restart the EPP. `none`: never. `always`: before every job |
| `BENCH_REPEATS` | `3` for the pricing set, else `1` | Runs of each repeated job (of each named job, when jobs are named) |
| `BENCH_TPOT` | measured | Decode seconds per output token at saturation |
| `BENCH_TPOT_FACTOR` | `1.8` | Applied to the measured idle value |
| `BENCH_RATE_SCALE` | `1` | Multiplies every predicted rate and user count |
| `BENCH_WORKLOAD_CONTEXT` | the context length | Sizes `gp-heavy-tail` and `agentic-replay` as for a smaller context |
| `BENCH_CAPACITY_FILE` | `.build/bench/<deployment>/capacity.json` | Another deployment's capacity file, used as it is |

### The capacity file

`.build/bench/<deployment>/capacity.json` holds the inputs and the measured decode speed. It is written on the
first run and reused on every later one, on any date and for any plan, so repeats and reruns get the same
stages. If the profile's inputs no longer match the file (a new `--max-model-len`, replica count, KV figures,
prefill speed), the script stops and says which. `--recalc` rebuilds the file; runs made before and after a
rebuild are not repeats of each other.

### Where results go

```text
gs://<BENCH_BUCKET>/inference-perf/<model>/<plan>/<run date>/<job>/<timestamp>/   inference-perf reports
gs://<BENCH_BUCKET>/inference-perf/<model>/<plan>/<run date>/_run/                job files, logs, capacity.json
pipeline/.build/bench/<deployment>/<plan>/<run date>/                             the same, and summary.tsv
```

`<model>` is the last part of the model name in lower case: `Qwen/Qwen3.6-35B-A3B` gives `qwen3.6-35b-a3b`.
Each repeat of a job writes its own timestamp folder under the job. The `_run/` copy needs `gcloud` on the
machine that runs the script; without it the files stay local.

### What to check in a result

- The knee is inside the stages: the first stage meets the limits, the last does not. Else rerun with
  `BENCH_RATE_SCALE`.
- The failure rate of the stages up to the knee is near zero.
- Prefix-hit runs: read the real cached share from `cached_tokens / prompt_tokens`, not the target.
  `vllm:external_prefix_cache_hits` is about zero in the `hbm` runs and well above zero in the `cpu` runs.
- The three interior shape cells land near the plane fitted through the twelve fit cells. If not, cost is not
  linear and one `w` does not describe the model.
- The three repeats of a job agree within a few percent at the knee.

## Limits

- A shape cell must leave 64 tokens of the context free, and `voicebot-replay` needs a context of 32,768
  (`min_context` in `suite.yaml`); what does not fit is left out, with a line in the output.
- A job whose pod never starts (image pull, no node) is only ended by `BENCH_JOB_TIMEOUT`.
- P/D and wide-EP deployments are refused: their limits depend on the prefill and decode pools separately,
  and that sizing is not built.
- The script runs the load and stores the results. Reading knees and fitting `w` and `c` is a separate step.
- The predicted rates depend on `peakPrefillThroughput` and on one decode measurement. Treat the first run of
  a new model as the check of that prediction.

## Adding or changing a workload

A workload is a ConfigMap and a Job in one file in `benchmarks/generic/`. A value written as `${{ ... }}` is a
rule: arithmetic over the inputs (`ctx`, `workload_ctx`, `pods`, `kv_tokens`, `cpu_tokens`, `max_seqs`,
`prefill_tps`, `tpot`), the derived sizes (`prefix_groups_hbm`, `prefix_groups_cpu`, `shared_prefix_len`,
`shared_prefix_groups`), and the helpers `rate_stages(input, output, cached=0, duration=180)`,
`user_stages(ctx_in=, new_in=, output=, think=, per_user=)`, `session_stages(ctx_in=, new_in=, output=, think=)`,
`min`, `max`, `ceil`, `floor`, `round`, `pow2_floor`, `pow2_ceil`. After the stage helpers of a file,
`max_stage_requests` and `max_level` hold its largest stage. Add the file's name to a set in `suite.yaml`, and
to `cold` if a warm cache would change its result. `./run-benchmarks.sh ... --dry-run` shows the result;
`python3 lib/bench.py` checks the rules engine.

`benchmarks/manual/` keeps the earlier hand-written Gemma 4 files. The script runs a folder without a
`suite.yaml` as written: every file once, a reset before each job after the first.
