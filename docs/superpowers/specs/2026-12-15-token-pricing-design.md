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
- portal prototype (current defaults, editable tier limits, sign-in, approval): https://claude.ai/artifact/Qi6221xwdgKoEPmQBTyWAT
- price list design, approved by the owner on 2026-12-16: https://claude.ai/artifact/Ei5BecyANyn2oyLiFoKL9W,
  with its sources in `docs/superpowers/designs/2026-12-16-price-list/`

With the g4-standard-384 priced as 8 × g4-standard-48 at ₹3,33,000 per month each on a 1-yr commitment, 15% overhead, 50% utilization, the
Standard tier at 3 s / 500 ms and a 50/20/15/15 multiturn/agentic/chat/heavy-tail mix (see "Average
over the traffic mix"), the same formula gives ₹35.09 per 1M input, ₹140.33 per 1M output and ₹25.80 per 1M
blended. (The first two pages above still show the earlier 1 s / 100 ms tier and 60/20/20 mix, with the ₹3,33,000 read as a yearly cost: ₹3.12, ₹12.47, ₹2.06, which is 12 times too low. The price list design was drawn with those prices too.) This design turns that calculator into an internal pricing service, and adds the benchmarks that
replace its assumed numbers with measured ones.

## Goals

- The platform team uploads benchmark runs to a service, sets the pricing inputs, and publishes a
  rate card per model: input,
  cached input and output prices per 1M tokens, plus a blended price for a stated traffic mix.
  Prices are in ₹, with US$ alongside.
- A rate card is published only after a second person approves it. A preparer submits a version;
  an approver who did not submit it approves or rejects it.
- Consuming teams read a price list page, open without sign-in: one price per model, for input,
  cached input and output per 1M tokens.
- Every price carries its provenance: the run IDs, the knee stage per workload, every input value and
  the intermediate numbers (cost per hour, capacity, utilization).
- Prices exist per SLO tier (Interactive, Standard, Agent, Batch), all scored from the same runs.
- The output-token and cached-input weights are **fitted from benchmark runs**, not assumed.
- A recovery check shows, per workload, whether the rate card recovers that workload's GPU cost. Any
  workload outside 90–110% is flagged.
- A new benchmark run, a CUD change or a new model means uploading runs and publishing a new rate
  card version. No code change.
- A billing or chargeback system can later pull the current rate card, or any earlier version, over
  an API. A published version never changes.

## Non-goals

- Metering, billing, invoicing or quota enforcement. This produces prices; something else charges them.
- A self-service portal for consuming teams. They get the read-only price list and nothing else: no
  cost estimator, usage view or API keys. The calculator page is for the platform team only.
- Market or competitor pricing. Bedrock, Vertex and Sarvam prices are context only.
- Prices for setups other than the one being sold. Direct and EPP-only runs can be priced for
  comparison, but only tiered CPU KV + EPP is published for Gemma 4 31B.

## Anti-goals (failure even if it works)

- A price no one can trace to runs. If a team asks "why ₹25.80?", the output must answer.
- Pricing from peak throughput (past the knee). It undercharges, and the SLO is broken at that load.
- Per-team or per-workload prices. Teams get one rate card per model and tier; cross-subsidy between
  workloads is shown, not priced away.
- Silent defaults. Every assumed number (FX rate, overhead %, utilization) is in the config and printed on the output.

## Constraints

- Results come from inference-perf **v0.7.1**, in the layout already used under
  `llm-d-benchmark-reports/<setup>/<arm>/<day>/<workload>/<run-id>/`: `config.yaml` (JSON
  content) and `stage_N_lifecycle_metrics.json` per stage.
- `llm-d-benchmark-reports/build_report_data.py` already flattens runs into `stages.json`: per-stage
  p90 TTFT and TPOT, input and output tokens/s, and prompt and cached tokens. `pricing/src/llmd_pricing/runs.py`
  takes that parsing logic over, so the service and the report read runs the same way. That folder is
  untracked in git today (see "Left to the builder").
- Count requests from `request_lifecycle`, not Prometheus counters, which read 2× high on the vLLM
  v0.34 Rust frontend (as in the test plan).
- Python 3.12+, `pricing/` managed with uv. Runtime dependencies are FastAPI, uvicorn and
  python-multipart only. Storage is SQLite through the standard-library `sqlite3` module, with no
  ORM. No pandas or numpy: the fit is small enough for a hand-written least-squares solve.
- SQLite means one writer: the service runs as a single replica with its database file on a
  persistent volume.
- The deployment being priced is `pipeline/profiles/gemma-4-31b-tiered-g4-384-gke.yaml`: 1 ×
  g4-standard-384, 8 × RTX PRO 6000, TP=1 × 8 replicas, tiered CPU KV + EPP. The tiered CPU KV
  uses host RAM on the same VM, so the machine CUD covers it.
- The quoted CUD (₹3,33,000 per month, on a 1-year commitment; the owner's figure, 2026-12-17: US$3,586.968588 per month, which is ₹3,33,000 at ₹92.84 per US$) is for a g4-standard-48: 1 × RTX PRO 6000 plus its 48 vCPU
  and host RAM. The benchmarks ran on a g4-standard-384, which is 8 × that shape (8 GPUs, 384 vCPU).
  The owner confirmed that one g4-standard-384 is priced as 8 × ₹3,33,000 = ₹26,64,000 per month (₹3,19,68,000 per year).

## Approaches considered

First round (how to compute prices):

| | Approach | Trade-off | Verdict |
|---|---|---|---|
| A | Code in this repo: inputs + benchmark results → rate card | Reproducible and traceable | **Chosen**, then run as a service (below) |
| B | Spreadsheet with benchmark numbers pasted in | Finance can edit directly; drifts from the runs, no provenance | Rejected |
| C | Interactive calculator page only | Good for what-if; not a source of truth | Kept as the service's calculator page |

Second round (the owner asked for A to run as a service with a SQLite store):

| | Approach | Trade-off | Verdict |
|---|---|---|---|
| 1 | FastAPI service + SQLite | Uploads, versioned rate cards and a billing API come almost free; adds three dependencies and a container | **Chosen by the owner** |
| 2 | Standard-library `http.server` + SQLite | No dependencies; hand-written routing, multipart parsing (`cgi` is gone in 3.13) and validation | Rejected |
| 3 | CLI writes SQLite, publishes rate-card JSON to a GCS bucket | Least code; no page for the platform team, billing reads files not an API | Rejected |

The owner also asked for the repo to be organised as three modules: pipeline, benchmarks and pricing (see "Repository layout").

## The pricing model (decided)

### 1. Cost per hour

```
cost/hr = units × CUD ₹ per unit per month × 12 ÷ 8,760 × (1 + overhead %)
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
| Standard | ≤ 3 s | ≤ 500 ms |
| Agent | ≤ 3 s | ≤ 250 ms |
| Batch | none | none (highest stage) |

**The limits are inputs, not constants.** Each tier's p90 TTFT and p90 TPOT limit is part of a
quote's inputs (`tiers`), editable on the calculator page next to the tier's on/off switch. A blank
limit means no limit on that metric. Changing a limit re-picks the knee of every workload from the
stored stages and reprices the tier; a published card stores the limits it was priced at. The table
above is only the default.

The Standard and Agent limits are the owner's (set 2026-12-16; they were 1 s / 100 ms and
2 s / 100 ms before). Two effects:

- Standard and Agent share the TTFT limit and differ only in TPOT, which does not bind (below). In
  the current runs they pick the same knees and so get the same price. Whether Agent stays as a
  separate tier is the owner's call.
- In the 10–11 Dec tiered runs the highest p90 TPOT at a knee is 116 ms (gp-heavy-tail at 20 req/s),
  under both TPOT limits, so only the TTFT limit binds.
  gp-multiturn passes at its highest stage run (640 users, 1.08 s), so its real 3 s knee is higher
  and the price is an upper bound until a run goes further.

Throughput at the knee is converted to **input-token equivalents per second**:

```
equiv/s = uncached input tok/s + c × cached input tok/s + w × output tok/s
```

`w` is the output weight and `c` the cached-input weight, both relative to one uncached input token.

### 3. Average over the traffic mix

Each workload has a share of tokens. Production traffic is not labelled by workload type, so the
default mix maps the owner's description of it (2026-12-16) onto the closest measured workload:

| Production traffic | Share | Priced as | Why |
|---|---|---|---|
| Chat apps with a fixed system prompt (asknow, cqr) | 50% | gp-multiturn | Fixed shared system prompt, about 84% cached input |
| Voice bots | 20% | agentic-replay | Stand-in: long cached prompt, short replies. No tiered `voicebot-replay` run yet |
| Others | 30% | gp-chat 15% + gp-heavy-tail 15% | Assumed uncached (my call) |

The 30% "others" share moves the Standard blended price between about ₹14.5 (all of it cached like
the chat apps, priced as gp-multiturn) and ₹26.1 (all gp-chat). The owner's shares are taken as shares of tokens (my call);
if they are shares of requests or apps, voice bots with a 14k prompt take more than 20% of tokens.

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
outside 90–110% is flagged in the output. In the sample, gp-multiturn recovers 116% and
gp-heavy-tail 86%, so the cached chat apps subsidise the long uncached prompts. Whether that is
real depends on `c` and `w`; measuring them is what the benchmarks below are for.

## Measuring the weights (decided)

The current `w = 4` and `c = 0.1` are assumptions. Two new benchmark sets measure them, both on the
tiered + EPP deployment with the same stage plan and three repeats, as in the test plan.

**Shape grid → `w`.** Random prompts, no prefix reuse (like `gp-chat`), fixed lengths. The grid scales
with the model's context length (`2026-12-18-generic-benchmark-loads-design.md`): inputs at 1/128 to 3/4
of the context × outputs 128 to 2,048. Twelve corner and edge cells carry the fit and run three times;
three interior cells check linearity. (The first Gemma 4 runs used input {256, 1k, 4k, 16k} × output
{64, 256, 1k}.) Each cell is a set of Poisson stages through its knee.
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
- `voicebot-replay` on tiered. Voice bots are 20% of the mix and are priced from agentic-replay
  until this run exists. Its config asks for a 500 ms TTFT, which is the Interactive limit, not
  Standard: the run also shows whether voice bots can be sold at Standard at all.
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

## Repository layout

The repo has three top-level modules. `pipeline/` (deploy) and `benchmarks/` (workload configs and
test plans) stay as they are. `pricing/` is new and holds everything in this design:

```
pipeline/                      # module 1: deploy profiles and scripts (unchanged)
benchmarks/                    # module 2: inference-perf workloads and test plans (unchanged)
pricing/                       # module 3: the pricing service
  pyproject.toml               #   one Python project, managed with uv
  uv.lock
  src/llmd_pricing/
    runs.py                    #   parse inference-perf v0.7.1 run folders and .tar.gz uploads
                               #   into run + stage records (logic from build_report_data.py)
    model.py                   #   pure pricing math, no I/O: cost/hr, knee per tier, mix,
                               #   rate card, rounding, recovery
    fit.py                     #   w/c least-squares fit
    store.py                   #   SQLite schema, migrations, queries
    api.py                     #   FastAPI app and auth
    static/                    #   price list and calculator pages
  tests/
  Dockerfile
  deploy/                      #   Kubernetes manifests
docs/                          # shared design docs and plans
```

`model.py` imports nothing from the service, so a billing system or notebook can reuse the math.
Switching `build_report_data.py` over to `runs.py` is out of scope for v1 (my call).

## The service

**Users.** The platform team uploads runs, computes rate cards and submits them; an approver on the
team signs them off. Consuming teams read the price list. Billing and chargeback systems read
published rate cards later.

**Storage (SQLite, one file on the volume).**

- `runs`: one row per uploaded run. Setup, arm, day, workload, run ID, inference-perf version, the
  run's `config.yaml` as JSON, SHA-256 of its files (unique, so a re-upload is a no-op), uploader,
  upload time, and an `excluded` flag with a reason. The flag replaces the hand-kept `ABORTED` set.
- `stages`: one row per stage of a run, with the `stages.json` fields plus completed requests/s.
- `weight_fits`: each fit of `w` and `c`: `α, β, γ`, `w`, `c`, residuals, the run IDs used, time.
- `rate_cards`: each submitted card. Model, version (1, 2, 3 … per model), every input, the full
  result (the JSON the design describes: prices per tier, unrounded and published, knees, run IDs,
  intermediate numbers, recovery), submitter, time and note, and the approval: status (`pending`,
  `approved` or `rejected`), approver, decision time and comment. The service has no delete, and the
  only update is the one decision that moves a `pending` row to `approved` or `rejected`. Inputs and
  result never change.

Uploaded raw files are not kept after parsing (my call): the database holds every number the price
uses, and the original runs stay in GCS where the pipeline wrote them.

**API (`/v1`).**

| Method and path | Who | Does |
|---|---|---|
| `POST /runs` | platform | Upload a `.tar.gz` of run folders, or a `stages.json`. Returns the runs added and skipped. |
| `GET /runs`, `GET /runs/{id}` | platform | List runs and stages; filter by setup, workload, day. |
| `PATCH /runs/{id}` | platform | Set or clear `excluded` with a reason. |
| `POST /fits` | platform | Fit `w`, `c` over chosen shape-grid and prefix-hit runs; store the result. |
| `POST /quotes` | platform | Compute a rate card from inputs and chosen runs. Nothing is stored. |
| `POST /rate-cards` | platform | Same inputs plus a note for the approver; compute and store as the next version for that model, status `pending`. |
| `POST /rate-cards/{model}/{version}/decision` | approver | Approve or reject, with a comment. 403 for the version's submitter, 409 if it is already decided. |
| `GET /rate-cards/{model}/current` | anyone | Latest approved version. |
| `GET /rate-cards/{model}/{version}`, `GET /rate-cards` | anyone | A given version with its status; the list. |
| `GET /price-list` | anyone | Per model with an approved version: name, model ID, context length and the listed prices. |
| `GET /me` | signed in | The caller's email and role, so the calculator page can show or hide the approval controls. |

"Platform" means a preparer or an approver.

**Approval (added 2026-12-16, from the portal prototype).** A card is *published* once it is
approved: a "published rate card" in this document is an approved one. ("Published prices" still
means the prices rounded up to the paisa, on any card.) A preparer or an approver can
submit a version, but nobody decides their own submission. A model has at most one `pending`
version: a submit while one is waiting returns 409 (my call). A rejected version stays in the list
with its comment and is never listed. `current` and the price list move to a new version only when
it is approved, so teams keep seeing the previous approved prices while a new version waits.

The inputs of a quote or rate card are the fields the old `pricing.yaml` had: model, the model's
display name and context length (shown on the price list), profile, setup,
`cud_unit`, `cud_inr_per_unit_month` (333000), `units` (8), `overhead_pct`, `utilization_pct`, mix,
weights (fixed values or a fit ID), tiers (each with on/off and its TTFT and TPOT limits), `fx_inr_per_usd` (92.84, the rate that ties the ₹ cost to the quoted US$ cost), plus the run IDs. A published card
stores them all, so it can be recomputed and checked.

**Price list page (added 2026-12-16).** `GET /` serves the price list, open without sign-in. It
follows the approved design in `docs/superpowers/designs/2026-12-16-price-list/` and reads
`GET /price-list`.

- One price per model: input, cached input and output, in ₹ per 1M tokens. No tiers, blended price,
  US$, estimator or filters (the owner's call: keep it simple). The price shown is the **Standard**
  tier of the model's latest approved card (my call; the design was drawn with Standard prices). A
  card must price Standard to be submitted. The other tiers stay on the rate card and in the API.
- A dark header with the product name "Token Factory", a "Platform team sign-in" link to the
  calculator, the headline, and the lowest input price on the list ("From ₹X per 1M input tokens";
  with several models, "N models · from").
- One model is shown as a card (`Main.dc.html`): name, model ID, context length, an "Available" tag
  and the three prices, with the cached discount under the cached price ("90% off input", which is
  `1 − c`). Two or more models are shown as a table (`Many.dc.html`): model, context, input, cached
  input, output.
- Three fixed notes under the prices: what cached input is, commitments as a minimum monthly charge,
  and that new models are listed once benchmarked and approved.
- With no approved card yet, the page says so and shows no prices.

The design files are canvas sources, not production pages. Their "Example" rows and made-up prices
are not shipped: the page lists only what `GET /price-list` returns.

**Calculator page.** `GET /calculator` serves the calculator, behind sign-in. It follows the portal
prototype: three numbered input blocks (benchmark runs, cost and demand, service tiers and token
weights), a "Recalculate" button, the rate card per tier with blended and US$ prices, the working
steps, and the recovery chart. Runs come from the API, not a local upload. Below the rate card is
the approval block:

- "Submit vN for approval" with a note, which calls `POST /rate-cards`. It is enabled only when the
  result on screen was computed from the current inputs.
- For an approver, the pending version with its submitter, blended price and note, a comment field,
  and "Approve and list" and "Reject". The submitter sees the pending version without those buttons.
- A table of the model's versions: status, blended price, who submitted and when, and the decision.

**Auth (changed 2026-12-16).** The design has company SSO sign-in and two roles, Preparer and
Approver. The service does not handle logins or store passwords (my call): it runs behind the
company's SSO proxy, which passes the signed-in email with each request. Roles come from two email
lists in the service's config. A signed-in email on neither list gets 403 on platform endpoints. The
prototype's email and password form is not built (my call). The proxy lets `GET /`,
`GET /price-list` and the `GET /rate-cards` endpoints through without sign-in. A bearer token from
a Kubernetes Secret remains for scripted run uploads, and is accepted on `POST /runs` only (my call).

**Deploy.** One container, one replica, `Recreate` strategy, a ReadWriteOnce PersistentVolumeClaim
for the database, in the same GKE cluster as llm-d. SQLite runs in WAL mode. The Service stays
ClusterIP; the SSO proxy is the only route in from outside the cluster.

## Tests

- **Formula:** with the sample's inputs and the 10–11 Dec tiered runs, `model.py` reproduces
  unrounded prices matching the sample (₹4,197 per hour, ₹35.081 input, ₹140.325 output, ₹3.5081
  cached, ₹25.796 blended, Standard tier at 3 s / 500 ms, knees at 640 users / 28 req/s / 192 sessions /
  20 req/s), published prices equal to those rounded up to the paisa (₹35.09, ₹140.33, ₹3.51, ₹25.80), and
  recovery of 116 / 99 / 99 / 86% for gp-multiturn / gp-chat / agentic-replay / gp-heavy-tail.
- **Fit:** synthetic cells generated from known `α, β, γ` come back within 1%.
- **Limits:** changing a tier's TTFT or TPOT limit moves the knees: Standard at 1 s / 100 ms with the
  60/20/20 mix gives ₹37.397 input and ₹24.669 blended; a blank limit is not applied.
- **Edges:** a tier with no passing stage for a workload in the mix fails clearly. Zero shares and
  shares that don't add up to 100 are normalised, and the output says so.
- **Runs:** parsing the real 10–11 Dec tiered folders gives the same rows as `build_report_data.py`.
  A re-upload adds nothing.
- **Service:** upload → quote → submit → approve → `current` round trip on a temp database gives the
  formula test's prices. A second submit and approve makes version 2 and leaves version 1 unchanged.
  Platform endpoints without a signed-in platform email return 401 or 403.
- **Approval:** a pending or rejected version is not in `current` or the price list. The submitter
  approving their own version gets 403, a preparer deciding gets 403, a second decision gets 409, and
  a submit while a version is pending gets 409.
- **Price list:** `GET /price-list` returns the Standard published prices of each model's latest
  approved card. `GET /` is served without sign-in and shows them; with no approved card it shows
  the empty state.

## Left to the builder

- Generating the 12 shape-grid configs: one template plus a loop, or files under
  `benchmarks/manual/`. Check that inference-perf v0.7.1 accepts a fixed length (`min = max`, or a
  `fixed` distribution). With `ignore_eos: true` the output length is exact either way.
- Stage plans for each shape cell. Use a sweep first, then fixed stages, as in phase 1 of
  `gp-test-plan.md`.
- How `runs.py` finds setup, arm, day and workload in an upload: from the folder path, as
  `build_report_data.py` does, or from `config.yaml`.
- Whether `llm-d-benchmark-reports/` (scripts and results) is committed, or only the scripts.
- Which SSO proxy fronts the service (IAP or oauth2-proxy), and how the service checks that a request
  really came through it (a signed header, or a NetworkPolicy that admits only the proxy). Without
  that check any pod in the cluster could forge an approver's email.
- Where the two role lists live (a ConfigMap is enough for v1).
- Database backup: a volume snapshot schedule, or a periodic `sqlite3` backup copied to GCS.
- Schema migrations: a numbered SQL file list applied at start-up is enough for v1.

## Commitments and rounding (decided by the owner)

- **Commitments are a minimum charge.** A team that commits to a token volume pays for that volume
  whether it uses it or not. Tokens used beyond it are charged on top. Both the commitment and the
  overage use the published rate card for that model and tier (my call: the owner set no discount for
  committing). The tool prices; it does not track commitments or usage (see Non-goals).
- **Prices are published to 2 decimal places in ₹**, for example ₹35.09 and ₹3.51. Each price is
  rounded **up** to the next paisa, so rounding never takes a price below cost (my call). US$ figures
  are shown for reference at 4 decimal places, because 2 places would round most of them to a few
  cents. The JSON output keeps the unrounded values next to the published ones.
- **When prices are re-issued** is the owner's process, outside the tool. The tool re-runs whenever a
  new benchmark set, CUD price or config change arrives.
