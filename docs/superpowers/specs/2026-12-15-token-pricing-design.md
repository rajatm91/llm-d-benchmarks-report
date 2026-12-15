# Token pricing for the internal model service: design

Date: 2026-12-15 · Status: draft, for review

## Intent

The llm-d deployments in `pipeline/` are becoming an internal model-as-a-service platform, run like
Bedrock or Vertex Model Garden but for internal teams. Teams pay for what they use through
chargeback, or commit up front to the token volume they expect. Each model needs a published price
per million tokens (for example, "Gemma 4 31B: ₹X per 1M input, ₹Y per 1M output"). That price must
recover the full cost of the GPUs, **idle time included**, and no more: there is no profit margin.

This project produces those prices from measured benchmark data, so every number on the rate card
can be traced to a run, a configuration file and a formula.

A throwaway sample calculator already shows the formula working on the 10–11 Dec tiered runs:
- page: https://claude.ai/artifact/S5zDP1XnWtiYd2Q6TBHvDP
- canvas with run upload: https://claude.ai/artifact/M8WhJMj6JToQmKSK1ibWLw

With the g4-standard-384 priced as 8 × g4-standard-48 at a ₹3,33,000 1-yr CUD each, 15% overhead, 50% utilization and a 60/20/20
multiturn/chat/agentic mix, it gives ₹3.12 per 1M input, ₹12.47 per 1M output and ₹2.06 per 1M
blended. This design turns that calculator into a repeatable tool, and adds the benchmarks that
replace its assumed numbers with measured ones.

## Goals

- One command turns a pricing config plus benchmark results into a rate card per model: input,
  cached input and output prices per 1M tokens, plus a blended price for a stated traffic mix.
  Prices are in ₹, with US$ alongside.
- Every price carries its provenance: the run IDs, the knee stage per workload, every input value and
  the intermediate numbers (cost per hour, capacity, utilization).
- Prices exist per SLO tier (Interactive, Standard, Agent, Batch), all scored from the same runs.
- The output-token and cached-input weights are **fitted from benchmark runs**, not assumed.
- A recovery check shows, per workload, whether the rate card recovers that workload's GPU cost. Any
  workload outside 90–110% is flagged.
- A new benchmark run, a CUD change or a new model means editing YAML and re-running. No code change.

## Non-goals

- Metering, billing, invoicing or quota enforcement. This produces prices; something else charges them.
- A customer-facing portal. The sample calculator may later read this tool's output, but it is not part of this project.
- Market or competitor pricing. Bedrock, Vertex and Sarvam prices are context only.
- Prices for setups other than the one being sold. Direct and EPP-only runs can be priced for
  comparison, but only tiered CPU KV + EPP is published for Gemma 4 31B.

## Anti-goals (failure even if it works)

- A price no one can trace to runs. If a team asks "why ₹2.06?", the output must answer.
- Pricing from peak throughput (past the knee). It undercharges, and the SLO is broken at that load.
- Per-team or per-workload prices. Teams get one rate card per model and tier; cross-subsidy between
  workloads is shown, not priced away.
- Silent defaults. Every assumed number (FX rate, overhead %, utilization) is in the config and printed on the output.

## Constraints

- Results come from inference-perf **v0.7.1**, in the layout already used under
  `llm-d-benchmark-reports/<setup>/<arm>/<day>/<workload>/<run-id>/`: `config.yaml` (JSON
  content) and `stage_N_lifecycle_metrics.json` per stage.
- `llm-d-benchmark-reports/build_report_data.py` already flattens those into `stages.json`:
  per-stage p90 TTFT and TPOT, input and output tokens/s, and prompt and cached tokens. The pricing
  tool reads that file and does not parse runs a second way. That folder is untracked in git today
  (see "Left to the builder").
- Count requests from `request_lifecycle`, not Prometheus counters, which read 2× high on the vLLM
  v0.34 Rust frontend (as in the test plan).
- `python3` standard library only, like `build_report_data.py`: no PyYAML, pandas or numpy. Read
  `pricing.yaml` through `yq -o=json` (yq v4 is already a pipeline prerequisite). The fit is small
  enough for a hand-written least-squares solve.
- The deployment being priced is `pipeline/profiles/gemma-4-31b-tiered-g4-384-gke.yaml`: 1 ×
  g4-standard-384, 8 × RTX PRO 6000, TP=1 × 8 replicas, tiered CPU KV + EPP. The tiered CPU KV
  uses host RAM on the same VM, so the machine CUD covers it.
- The quoted CUD (₹3,33,000 per year) is for a g4-standard-48: 1 × RTX PRO 6000 plus its 48 vCPU
  and host RAM. The benchmarks ran on a g4-standard-384, which is 8 × that shape (8 GPUs, 384 vCPU).
  The owner confirmed that one g4-standard-384 is priced as 8 × ₹3,33,000 = ₹26,64,000 per year.

## Approaches considered

| | Approach | Trade-off | Verdict |
|---|---|---|---|
| A | Script in this repo: `pricing.yaml` + `stages.json` → rate card (JSON, Markdown) | Edit YAML and re-run to change an input; fully reproducible and traceable | **Chosen** |
| B | Spreadsheet with benchmark numbers pasted in | Finance can edit directly; drifts from the runs, no provenance, manual work every run | Rejected |
| C | Interactive calculator page | Good for what-if conversations; still needs A's data, so it is not a source of truth | Exists as the sample; may later read A's JSON |

A was chosen because the price has to follow the benchmarks automatically and be auditable.

## The pricing model (decided)

### 1. Cost per hour

```
cost/hr = units × CUD ₹ per unit per year ÷ 8,760 × (1 + overhead %)
```

A unit is the machine shape the CUD was quoted for (here g4-standard-48, so 8 units make one
g4-standard-384). The CUD is paid whether the GPUs are busy or not, so it is spread over every hour of the year.
Overhead % covers the EPP, gateway, storage, egress and platform team.

### 2. Capacity at the SLO, per workload

For each workload, the **knee** is the highest-load stage where p90 TTFT ≤ the tier's TTFT limit
**and** p90 TPOT ≤ its TPOT limit. Taking the highest passing stage skips a near-idle first stage
that misses on warm-up.

| Tier | TTFT p90 | TPOT p90 |
|---|---|---|
| Interactive | ≤ 0.5 s | ≤ 50 ms |
| Standard | ≤ 1 s | ≤ 100 ms |
| Agent | ≤ 2 s | ≤ 100 ms |
| Batch | none | none (highest stage) |

Throughput at the knee is converted to **input-token equivalents per second**:

```
equiv/s = uncached input tok/s + c × cached input tok/s + w × output tok/s
```

`w` is the output weight and `c` the cached-input weight, both relative to one uncached input token.

### 3. Average over the traffic mix

Each workload has a share of tokens (default: 60% gp-multiturn, 20% gp-chat, 20% agentic-replay).
The tool averages GPU time per token, not throughput:

```
mix tokens/s     = 1 / Σ(share_i / tokens/s_i at knee)
equiv per token  = Σ(share_i × equiv/s_i / tokens/s_i)
mix capacity     = mix tokens/s × equiv per token
```

A workload with a share > 0 and no stage within the SLO makes that tier unpriceable. The output
says so and names the workload; it does not drop the workload silently.

### 4. Idle time and the rate card

```
₹ per 1M input   = cost/hr ÷ (mix capacity × utilization × 3,600) × 1e6
₹ per 1M output  = w × input price
₹ per 1M cached  = c × input price
₹ per 1M blended = equiv per token × input price
```

Utilization is the planned average share of capacity in use. It is the lever that builds idle cost
into every token. It is a config input, taken from production traffic (Prometheus), not from benchmarks.

### 5. Recovery check

Per workload: `recovery = equiv/s at its knee ÷ mix capacity`. A value of 100% means the rate card
exactly pays for that workload's GPU time; the mix as a whole is 100% by construction. Anything
outside 90–110% is flagged in the output. In the sample, agentic-replay recovers only 49%, which
points at `c`. Measuring `c` and `w` is what the benchmarks below are for.

## Measuring the weights (decided)

The current `w = 4` and `c = 0.1` are assumptions. Two new benchmark sets measure them, both on the
tiered + EPP deployment with the same stage plan and three repeats, as in the test plan.

**Shape grid → `w`.** Random prompts, no prefix reuse (like `gp-chat`), fixed lengths: input
{256, 1k, 4k, 16k} × output {64, 256, 1k}, 12 cells. Each cell is a Poisson sweep through its knee.
For each cell, `GPU-seconds per request = gpus ÷ completed req/s at the knee`. Fit
`GPU-s/request = α·input + β·output + γ` by least squares across the cells. Then `w = β ÷ α`.

- **One `w` and one `c` per model**, fitted at the Standard tier, so the output:input price ratio is the same in every tier (my call). Fits at the other tiers are written to the fit output as diagnostics only.
- **Speculative decoding.** The profile runs MTP with 4 draft tokens, and draft acceptance depends on content: random tokens accept far fewer drafts than real text, which would inflate `w`. The grid therefore uses real text cut to fixed lengths, if inference-perf v0.7.1 can do that. If it cannot, run random prompts, then correct `β` by the ratio of draft acceptance in the real workloads (gp-multiturn, agentic-replay) to acceptance in the grid, read from vLLM's spec-decode metrics (my call). Record the acceptance rate of every run either way.
`γ` (fixed cost per request) is reported, but folded into token prices rather than billed as a
per-request fee (my call: no per-request fee, as Bedrock, Vertex and Sarvam have none).

**Prefix-hit grid → `c`.** One shape (4k input, 256 output) at prefix-cache hit rates of 0%, 50%
and 90%, built as variants of `gp-shared-prefix.yaml`, each at two working-set sizes: one that fits in
GPU KV (HBM) and one that spills into the CPU tier. CPU-tier hits cost more, since the KV is copied back
to the GPU. The published `c` comes from the spill case, because production has many tenants with
their own system prompts (my call). The HBM-only `c` is reported alongside it. The cost of a cached input token, relative to
an uncached one, comes from how GPU-s per request falls as the hit rate rises. Measure the actual hit
rate from `cached_tokens / prompt_tokens`, not the target.

**Also run:**
- `gp-shared-prefix` on tiered at the current sizing (128 tenants × 6k system prompts). This measures
  the real cached share when many apps each bring their own system prompt.
- One long-context cell (24k input, 256 output), close to the 32k limit. It shows whether
  long-context requests need their own price band, since KV memory caps concurrency there.

**Repeats.** Each cell and workload runs three times. The knee is taken per repeat; the tool uses the
median repeat's equivalents/s at the knee, and the provenance lists all three run IDs (my call). This
means `build_report_data.py`, which today keeps only the latest run per setup × workload, must keep
every repeat.

**Long context.** The 24k-input cell is reported with its recovery at the published rate card. The
tool does not produce prompt-length price bands in this version (my call). If that cell recovers under
90%, the output flags it for the owner to decide on a band.

**Validation:** with the fitted `w` and `c`, the recovery check on gp-chat, gp-multiturn,
agentic-replay and gp-heavy-tail should land within 90–110%. A workload outside that range, after
the fit, is a finding to report, not a reason to re-tune by hand.

## Inputs and outputs

`pricing/pricing.yaml`, one entry per model on sale:

```yaml
fx_inr_per_usd: 88          # assumption, printed on every rate card
models:
  gemma-4-31b:
    profile: pipeline/profiles/gemma-4-31b-tiered-g4-384-gke.yaml
    stages: llm-d-benchmark-reports/out/stages.json
    setup: tiered
    cud_unit: g4-standard-48     # shape the CUD quote is for
    cud_inr_per_unit_year: 333000
    units: 8                     # g4-standard-384 = 8 × g4-standard-48 (owner-confirmed)
    overhead_pct: 15
    utilization_pct: 50
    mix: {gp-multiturn: 60, gp-chat: 20, agentic-replay: 20}
    weights: {output: 4, cached: 0.1}   # or "fit: <path to fit result>"
    tiers: [interactive, standard, agent, batch]
```

`pricing/price.py <pricing.yaml>` writes, per model:

- `pricing/out/<model>.json`: every price per tier, plus all inputs, run IDs, knees, intermediate
  numbers and recovery per workload.
- `pricing/out/<model>.md`: the rate card table, then the same working as the sample's "How the price
  is built" steps, then the recovery table and the assumptions list.

`pricing/fit.py` reads the shape-grid and prefix-hit `stages.json` and writes the fitted `α, β, γ`,
`w`, `c` with their residuals. `pricing.yaml` points at that result.

## Tests

- **Formula:** with the sample's inputs and the 10–11 Dec tiered `stages.json`, `price.py` reproduces
  unrounded prices matching the sample (₹350 per hour, ₹3.12 input, ₹12.47 output, ₹0.312
  cached, ₹2.06 blended, Standard tier), published prices equal to those rounded up to the paisa, and
  recovery of 105 / 85 / 116 / 49%.
- **Fit:** synthetic cells generated from known `α, β, γ` come back within 1%.
- **Edges:** a tier with no passing stage for a workload in the mix fails clearly. Zero shares and
  shares that don't add up to 100 are normalised, and the output says so.

## Left to the builder

- Generating the 12 shape-grid configs: one template plus a loop, or files under
  `benchmarks/manual/`. Check that inference-perf v0.7.1 accepts a fixed length (`min = max`, or a
  `fixed` distribution). With `ignore_eos: true` the output length is exact either way.
- Stage plans for each shape cell. Use a sweep first, then fixed stages, as in phase 1 of
  `gp-test-plan.md`.
- Where `stages.json` comes from for the new runs. `build_report_data.py` only globs `*/t1-e/*`
  and skips aborted runs by hand; extend it, or pass it a different root.
- Whether `llm-d-benchmark-reports/` (scripts and results) is committed, or only the scripts.
- The Markdown layout of the rate card.

## Commitments and rounding (decided by the owner)

- **Commitments are a minimum charge.** A team that commits to a token volume pays for that volume
  whether it uses it or not. Tokens used beyond it are charged on top. Both the commitment and the
  overage use the published rate card for that model and tier (my call: the owner set no discount for
  committing). The tool prices; it does not track commitments or usage (see Non-goals).
- **Prices are published to 2 decimal places in ₹**, for example ₹3.12 and ₹0.31. Each price is
  rounded **up** to the next paisa, so rounding never takes a price below cost (my call). US$ figures
  are shown for reference at 4 decimal places, because 2 places would round most of them to a few
  cents. The JSON output keeps the unrounded values next to the published ones.
- **When prices are re-issued** is the owner's process, outside the tool. The tool re-runs whenever a
  new benchmark set, CUD price or config change arrives.
