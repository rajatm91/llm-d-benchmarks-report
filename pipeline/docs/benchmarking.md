# Benchmarking a deployment

How a deployment is load-tested with inference-perf (v0.7.1), what the results are used for, and how to run it.
One command runs every workload against one deployment and stores the results in GCS:

```bash
./run-benchmarks.sh -e <env> profiles/<name>.yaml <plan> ../benchmarks/generic
```

The workloads in `benchmarks/generic/` are the same for every model. Their sizes (prompt lengths, number of
system prompts) are worked out from the profile, and their load levels from one rate you measure on the
deployment. A new model needs a profile, one short measuring run, and no new workload files.

## Testing methodology

Nothing about the load is predicted from the hardware. One short run measures what the deployment can serve,
and every other run is scaled from that measurement.

| Step | What | How | Time |
| --- | --- | --- | --- |
| 1. Deploy | The strategy the model will run on in production | `./deploy.sh -e <env> <profile>`, then copy the `kvCache` line `--kv-cache` prints into the profile | 15 to 30 min |
| 2. Measure | The chat rate the deployment holds within the latency limits | The job `gp-chat-sweep`: inference-perf finds the saturation rate and runs ten stages up to it | about 35 min |
| 3. Read the knee | The last stage within the limits | `python3 lib/bench.py knee <report folder>` prints `BENCH_CHAT_RATE` and `BENCH_CHAT_E2E` | 1 min |
| 4. Set | Put both values in the env file | One per deployment. A comparison run reuses the priced deployment's values | |
| 5. Run | Every workload, each at six or seven load levels around its scaled rate | `./run-benchmarks.sh -e <env> <profile> <plan> ../benchmarks/generic` | about 25 h |
| 6. Check | Each job's knee is inside its stages; repeats agree | "What to check in a result", below | |
| 7. Price | Fit the weights `w` and `c` from the knees | Outside this script: the token-pricing design, "Measuring the weights" | |

The rules behind it:

- **Limits.** A stage passes when p90 TTFT <= 3 s, p90 TPOT <= 500 ms (the Standard tier), failures <= 1%, and
  the rate reached is at least 95% of the rate asked for. The knee is the last stage that passes.
- **Open and closed loop.** Rate jobs (`gp-chat`, `gp-heavy-tail`, `gp-shared-prefix`, prefix-hit, shape) send at
  a fixed rate whatever the answer time, so a slow deployment shows as a queue. User jobs (`gp-multiturn`,
  `agentic-replay`, `voicebot-replay`) keep a fixed number of users, each waiting for its answer.
- **Cold or warm.** Jobs that measure caching start on an empty cache (a reset before each). The others send
  prompts nothing else sends and run back to back.
- **Repeats.** What sets the price runs three times; take the median.
- **Same load for both sides of a comparison.** Same `BENCH_CHAT_RATE`, same seeds, same stages.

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

These set the token sizes: the shape grid, the long-input workloads, the number of prefixes.

### Load comes from one measured rate

The load levels are not predicted. You measure one number per deployment and give it to the script:

`BENCH_CHAT_RATE` = the `gp-chat` rate, in requests per second, at the knee.

To get it, run the job `gp-chat-sweep` once. inference-perf finds the saturation rate itself and runs ten
stages up to it. In its report, take the highest stage that still meets the latency limits. If the report
only gives you the saturation rate, use about 0.7 of it. From the same stage, the mean request latency is
`BENCH_CHAT_E2E` (seconds; default 6).

Every other job is scaled from that rate by what one of its requests costs, in input-token equivalents:

```text
cost   = uncached input + 0.1 x cached input + 4 x output
rate   = BENCH_CHAT_RATE x cost of a gp-chat request (1,500 in, 300 out = 2,700) / cost
users  = rate x (BENCH_CHAT_E2E x cost / 2,700 + think time)
```

4 and 0.1 are the price list's current weights for an output token and a cached input token. They are the
same assumptions the pricing runs exist to replace with measured values, so they are rough. The stages are
spread around the scaled rate for that reason:

| Kind of job | Stages |
| --- | --- |
| Open loop (rates) | 0.2 req/s for 120 s (near idle), then 0.5, 0.7, 0.85, 1.0, 1.15 and 1.4 x the scaled rate, 180 s each (300 s when the output is 1,024 tokens or more) |
| Closed loop (users) | 0.1, 0.25, 0.5, 0.75, 1.0, 1.25 and 1.5 x the scaled users |
| Sessions (agentic) | 0.25, 0.5, 0.75, 1.0 and 1.25 x the scaled sessions, 600 s each |
| Voice bot | 25, 45, 70, 110 and 160 calls (the business load), then 1.0 and 1.25 x the scaled value if that is above 160 |

If the first stage of a job already misses the limits, or the last one still meets them, rerun that job with
another `BENCH_CHAT_RATE` under another `BENCH_RUN_DATE`, so the first result is kept.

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

1. The profile deploys, and has `modelserver.kvCache` (copy the line `./deploy.sh <profile> --kv-cache` prints).
2. The env file (or the shell) has `BENCH_BUCKET` and `INFERENCE_PERF_IMAGE`. The deployment's service account
   can write to the bucket.
3. `agentic-replay` and `voicebot-replay` read their traces from the bucket: `benchmarks/manual/gp-test-plan.md`
   says where to put them.
4. Measure the rate, about 35 minutes:

```bash
./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-tiered-g4-384-gke.yaml tiered ../benchmarks/generic gp-chat-sweep
```

Then read the knee. Copy the run's report folder from the bucket and let the script print it:

```bash
gcloud storage cp -r gs://<BENCH_BUCKET>/inference-perf/<model>/tiered/<run date>/gp-chat-sweep/<timestamp> /tmp/sweep
python3 lib/bench.py knee /tmp/sweep/<timestamp>
```

It lists every stage (rate asked for, rate reached, failures, p90 TTFT, p90 TPOT, mean request seconds) and
marks the ones within the Standard tier's limits. The last such stage is the knee: it prints
`BENCH_CHAT_RATE` and `BENCH_CHAT_E2E` for it. Put both in the env file. If the last stage of the sweep still
meets the limits, the real knee is higher: the script says so, and the printed rate is a safe low start.

5. Look at the numbers without a cluster:

```bash
./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-tiered-g4-384-gke.yaml tiered ../benchmarks/generic --dry-run
```

It prints the job list and writes the filled-in job files to `.build/bench/<deployment>/<plan>/<date>/`.

### Pricing run

```bash
tmux new -s bench
./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-tiered-g4-384-gke.yaml tiered ../benchmarks/generic
```

`tiered` is the plan: a label of your choice (lower-case letters, digits, `-`) that names the results folder.
The script deploys the profile if it is not running and runs the jobs in order.

### Comparison run

Run the other strategy with the same `BENCH_CHAT_RATE` as the priced one, so both get the same load. Do not
measure a new rate for it. Its profile needs the same `modelserver.kvCache` values too:

```bash
./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-g4-384-gke.yaml epp ../benchmarks/generic --set compare
```

The plan `direct` sends the load to `<Gateway>/direct`, past the router. Its Service and HTTPRoute must exist
first: [guide 8](guides/08-direct-baseline.md).

### Single jobs, resume, rerun

```bash
./run-benchmarks.sh -e dev <profile> tiered ../benchmarks/generic gp-chat shape-1024x256   # only these
BENCH_RUN_DATE=2026-12-18 ./run-benchmarks.sh -e dev <profile> tiered ../benchmarks/generic   # resume that day's run
BENCH_CHAT_RATE=40 BENCH_RUN_DATE=2026-12-18-low ./run-benchmarks.sh -e dev <profile> tiered ../benchmarks/generic shape-49152x2048
```

A run that is resumed skips what finished (`<job>.r<n>.done` in the local folder). A failed or timed-out job is
written to `summary.tsv` and the run goes on; the script exits 1 at the end if any job did not finish.

To see where a run is, add `--status` to its command in another shell (same arguments and settings; set
`BENCH_RUN_DATE` if the run started on an earlier day). It lists every job as `done`, `running`, `pending`,
`failed`, `timeout` or `interrupted` (the script died during that job), from the local folder: it needs no
cluster and starts nothing.

```bash
BENCH_RUN_DATE=2026-12-18 ./run-benchmarks.sh -e dev <profile> tiered ../benchmarks/generic --status
```
`gp-chat-sweep` is not in any set: name it. It is the only job that runs without `BENCH_CHAT_RATE`.

### Settings

Settings go in the env file (`envs/<name>.env`, loaded with `-e`) or the shell. The file wins over the shell.

Mandatory:

| Setting | Meaning |
| --- | --- |
| `BENCH_BUCKET` | GCS bucket for results and traces. The name alone; `gs://name/` is accepted too |
| `INFERENCE_PERF_IMAGE` | The inference-perf v0.7.1 image |
| `BENCH_CHAT_RATE` | `gp-chat` requests per second at the knee, from the sweep. Every load level is scaled from it. The one job that runs without it is `gp-chat-sweep` |
| `NAMESPACE`, `SERVICE_ACCOUNT` | The deployment's own settings ([Configuration](configuration.md)). The jobs run in that namespace as that service account, which must read the model bucket and write to `BENCH_BUCKET` |

Optional:

| Setting | Default | Meaning |
| --- | --- | --- |
| `BENCH_CHAT_E2E` | `6` | Seconds a `gp-chat` request takes at the knee (printed with the rate). Sizes the user and session counts |
| `BENCH_RUN_DATE` | today | Results folder; reuse a value to resume, use another to keep an earlier result |
| `BENCH_RESET` | `redeploy` | `redeploy`: `deploy.sh --delete`, then deploy. `pods`: delete the model-server pods and restart the EPP. `none`: never. `always`: before every job |
| `BENCH_REPEATS` | `3` for the pricing set, else `1` | Runs of each repeated job (of each named job, when jobs are named) |
| `BENCH_JOB_TIMEOUT` | `21600` | Seconds per job |
| `BENCH_ENDPOINT` | the Gateway's address | Where the load goes |
| `BENCH_MODEL` | the profile's model | Model name in requests |
| `BENCH_WORKLOAD_CONTEXT` | the context length | Sizes `gp-heavy-tail` and `agentic-replay` as for a smaller context |
| `DOWNLOADER_IMAGE` | Google Cloud CLI image | Fetches the tokenizer in each job |

Removed, and refused if still in an env file: `BENCH_TPOT`, `BENCH_TPOT_FACTOR`, `BENCH_RATE_SCALE`,
`BENCH_CAPACITY_FILE`, `BENCH_REDEPLOY`, and the option `--recalc`. Delete those lines. The profile no longer
needs `--max-num-seqs` or `peakPrefillThroughput` for benchmarks.

### Where results go

```text
gs://<BENCH_BUCKET>/inference-perf/<model>/<plan>/<run date>/<job>/<timestamp>/   inference-perf reports
gs://<BENCH_BUCKET>/inference-perf/<model>/<plan>/<run date>/_run/                job files, logs, sizing.txt  
pipeline/.build/bench/<deployment>/<plan>/<run date>/                             the same, and summary.tsv
```

`<model>` is the last part of the model name in lower case: `Qwen/Qwen3.6-35B-A3B` gives `qwen3.6-35b-a3b`.
Each repeat of a job writes its own timestamp folder under the job. The `_run/` copy needs `gcloud` on the
machine that runs the script; without it the files stay local.

### Reading the job log

Follow a running job with `kubectl logs -n <namespace> -f job/<job> -c inference-perf`. After each stage
inference-perf prints summary tables: rate asked for and reached, error rate, TTFT, TPOT, token lengths.

A number that ends in `…` (`300…`, `1115…`) is cut off, not hidden: the table did not fit the width of the
log. The job files set `COLUMNS=250` so the tables are drawn wide. If numbers are still cut, read them from
the report files in the bucket, which always hold the full values:

| File | Holds |
| --- | --- |
| `stage_<n>_lifecycle_metrics.json` | One stage: `load_summary.requested_rate` and `achieved_rate`, `failures.count`, and under `successes.latency` the `time_to_first_token`, `time_per_output_token` and `request_latency` figures (mean, median, p90 ...), in seconds |
| `summary_lifecycle_metrics.json` | The same over all stages |
| `per_request_lifecycle_metrics.json` | Timings of every request. Prompt and reply text are left out on purpose (`per_request_fields` in the job file): with them the file runs to gigabytes |

`python3 lib/bench.py knee <report folder>` prints the stage figures as one table and marks the knee.

In the log tables, compare "Req Rate" with "Ach Rate" first. A reached rate far below the rate asked for means
the deployment is saturated at that stage, and its latencies describe a queue, not the model.

### What to check in a result

- The knee is inside the stages: the first stage meets the limits, the last does not. Else rerun with
  another `BENCH_CHAT_RATE`.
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
- P/D and wide-EP deployments are refused: the prefix-group sizes depend on the prefill and decode pools
  separately, and that sizing is not built.
- The script runs the load and stores the results. Reading knees and fitting `w` and `c` is a separate step.
- The load of a job is the measured chat rate scaled by assumed token weights. It is right for `gp-chat` and
  rougher the less a job looks like it: check the knee of the long-input shape cells first.
- Two runs of the script on one deployment at the same time break each other. Start one.

## Adding or changing a workload

A workload is a ConfigMap and a Job in one file in `benchmarks/generic/`. A value written as `${{ ... }}` is a
rule: arithmetic over the inputs (`ctx`, `workload_ctx`, `pods`, `kv_tokens`, `cpu_tokens`,
`chat_rate`, `chat_e2e`), the derived sizes (`prefix_groups_hbm`, `prefix_groups_cpu`, `shared_prefix_len`,
`shared_prefix_groups`), and the helpers `rate_stages(input, output, cached=0, duration=180)`,
`user_stages(ctx_in=, new_in=, output=, think=, per_user=)`, `session_stages(ctx_in=, new_in=, output=, think=)`,
`min`, `max`, `ceil`, `floor`, `round`, `pow2_floor`, `pow2_ceil`. After the stage helpers of a file,
`max_stage_requests` and `max_level` hold its largest stage. Add the file's name to a set in `suite.yaml`, and
to `cold` if a warm cache would change its result. `./run-benchmarks.sh ... --dry-run` shows the result;
`python3 lib/bench.py` checks the rules engine.

`benchmarks/manual/` keeps the earlier hand-written Gemma 4 files. The script runs a folder without a
`suite.yaml` as written: every file once, a reset before each job after the first.
