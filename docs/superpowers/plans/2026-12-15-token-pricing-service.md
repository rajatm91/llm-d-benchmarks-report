# Token Pricing Service Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A third top-level module, `pricing/`, that runs as a FastAPI + SQLite service. The platform team uploads inference-perf runs, previews rate cards and submits versioned per-model cards; an approver signs each one off; consuming teams read an open price list, and billing reads the approved cards later.

**Architecture:** One uv-managed Python project. `runs.py` parses run folders, tarballs and `stages.json` into `Run`/`Stage` records. `model.py` (pure math) and `fit.py` turn runs into rate cards and weights. `store.py` keeps runs, fits and rate cards with their approval status in SQLite. `api.py` exposes them over `/v1`: the caller's identity is the email an SSO proxy passes in a header, and roles come from two email lists. Two static pages drive the API: the open price list and the signed-in calculator.

**Tech Stack:** Python ≥ 3.12, uv, FastAPI, uvicorn, python-multipart, stdlib `sqlite3`; pytest + httpx for tests; Docker; Kubernetes manifests with kustomize.

**Spec:** `docs/superpowers/specs/2026-12-15-token-pricing-design.md`. Read it first; this plan only adds the decisions the spec leaves open.

## Global Constraints

- Everything new lives under `pricing/`. Nothing under `pipeline/`, `benchmarks/` or `llm-d-benchmark-reports/` changes.
- Runtime dependencies: `fastapi`, `uvicorn`, `python-multipart` only. Dev: `pytest`, `httpx`. No ORM, pandas or numpy.
- Run layout: `<setup>/<arm>/<day>/<workload>/<run-id>/` with `config.yaml` (JSON content) and `stage_N_lifecycle_metrics.json`, falling back to `inference-perf.partial.stage_N.yaml` (JSON content) as `build_report_data.py` does.
- SLO tiers (p90 TTFT s, p90 TPOT ms), defaults: interactive 0.5/50, standard 3/500, agent 3/250, batch no limit. The limits are quote inputs, not constants: each request carries its tiers with their limits, `null` meaning no limit on that metric.
- `cost/hr = units × cud_inr_per_unit_month × 12 ÷ 8760 × (1 + overhead_pct/100)`. Defaults: `cud_unit: g4-standard-48`, `cud_inr_per_unit_month: 333000`, `units: 8`, `overhead_pct: 15`, `utilization_pct: 50`, `fx_inr_per_usd: 92.84`, mix `{gp-multiturn: 50, agentic-replay: 20, gp-chat: 15, gp-heavy-tail: 15}` (the spec's mapping of production traffic), weights `{output: 4, cached: 0.1}`.
- Published ₹ prices: rounded **up** to the paisa (2 dp). US$: 4 dp. JSON keeps unrounded values beside published ones.
- Recovery outside 90–110% is flagged.
- Rate cards: versions 1, 2, 3 … per model. No delete. The only update is the one decision that moves a `pending` card to `approved` or `rejected`; inputs and result never change. At most one `pending` card per model.
- "Published" card = approved card. `current` and the price list read approved cards only. The price list shows the **Standard** tier, so a card without a `standard` tier cannot be submitted.
- Identity: the SSO proxy passes the signed-in email in the header named by `PRICING_EMAIL_HEADER`. The service never sees a password. Emails are compared lower-cased. Role: `approver` if the email is in `PRICING_APPROVERS`, else `preparer` if it is in `PRICING_PREPARERS`, else none. "Platform" = either role.
- No header → 401. A signed-in email with no role → 403 on platform endpoints. Nobody decides a card they submitted.
- Env: `PRICING_DB` (default `/data/pricing.db`), `PRICING_WRITE_TOKEN` (required; the app refuses to start without it; accepted on `POST /v1/runs` only), `PRICING_PREPARERS` and `PRICING_APPROVERS` (comma-separated emails), `PRICING_EMAIL_HEADER` (default `X-Forwarded-Email`; set it to whatever the chosen proxy sends).
- Which SSO proxy is used, and deploying it, is outside this plan (the spec leaves it to the builder). This plan delivers the header contract, the role lists and a NetworkPolicy that admits only the proxy.
- Commit messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **Malicious or sloppy tarball** (`../x`, absolute paths, symlinks, hard links): the upload is rejected with 400 and nothing is stored. Test in Task 1 (`test_tarball_rejects_unsafe_members`) and Task 5.
2. **Same run uploaded twice, or once as a folder and once via `stages.json`**: identity is `(setup, workload, run_id)`. Same content → skipped; different content → listed as a conflict, not stored, never overwriting. Test in Task 4.
3. **Stages with missing numbers** (partial-yaml stages without prompt tokens, `ttft_p90` null, cached tokens not recorded): the knee skips stages with null TTFT/TPOT; missing cached tokens count as 0% hit and the result notes it. Test in Task 2.
4. **Quote built from the wrong runs** (an excluded run, a run from another setup, a mix workload with no run): 422 whose message names the run or workload. Test in Task 5.
5. **Two submits for the same model at once**: exactly one becomes the pending version; the other gets a conflict and stores nothing. Versions stay unique and gap-free. Test in Task 4 (`test_concurrent_submits_leave_one_pending`).
6. **Approval bypass**: a submitter approving their own card, a preparer deciding, a second decision on a decided card, or an edit to a card's inputs or result. Each is refused (403, 403, 409, `IntegrityError`) and the stored row is unchanged. Tests in Task 4 and Task 5.
7. **Forged identity**: the bearer token works on `POST /v1/runs` and nowhere else; a pending or rejected card never shows in `current` or the price list. The email header is only as good as the network path, so Task 8's NetworkPolicy and proxy checks are part of the review.

---

### Task 1: Project scaffold and run parsing

**Files:**
- Create: `pricing/pyproject.toml`, `pricing/src/llmd_pricing/__init__.py`, `pricing/src/llmd_pricing/runs.py`
- Create: `pricing/tests/fixtures/tiered-20261210.json`
- Test: `pricing/tests/test_runs.py`
- Modify: `.gitignore` (create; add `.DS_Store`, `pricing/.venv/`, `__pycache__/`)

**Interfaces:**
- Produces (`llmd_pricing.runs`):
  - `@dataclass(frozen=True) class Stage: stage: int; load: float; load_unit: str; ttft_p90: float | None; tpot_p90_ms: float | None; input_tok_s: float | None; output_tok_s: float | None; completed_rps: float | None; prompt_tokens: float | None; cached_tokens: float | None; ok: int; failed: int`
  - `@dataclass(frozen=True) class Run: setup: str; arm: str; day: str; workload: str; run_id: str; config: dict; sha256: str; stages: tuple[Stage, ...]` (stages sorted by `load`)
  - `parse_run_dir(run_dir: Path, root: Path) -> Run`
  - `parse_tree(root: Path) -> list[Run]`: every directory under `root` holding `config.yaml`
  - `parse_tarball(data: bytes) -> list[Run]`
  - `parse_stages_json(data: bytes) -> list[Run]`
  - `class RunParseError(ValueError)`

- [ ] **Step 1: Scaffold the project**

`pricing/pyproject.toml`: name `llmd-pricing`, `requires-python = ">=3.12"`, deps `fastapi`, `uvicorn`, `python-multipart`, dependency-group `dev = ["pytest", "httpx"]`, build backend `uv_build`, `[tool.pytest.ini_options] testpaths = ["tests"]`. Run `cd pricing && uv sync` and commit `uv.lock`.

- [ ] **Step 2: Create the fixture from the real 10–11 Dec runs**

```bash
O=$(mktemp -d) && python3 llm-d-benchmark-reports/build_report_data.py llm-d-benchmark-reports "$O" \
 && python3 -c "import json,sys;d=json.load(open('$O/stages.json'));json.dump({'rows':[r for r in d['rows'] if r['setup_id']=='tiered']},open('pricing/tests/fixtures/tiered-20261210.json','w'),indent=1)"
```
Expected: 44 rows; runs agentic-replay `20261210-020535`, gp-chat `20261211-010959`, gp-heavy-tail `20261211-023142`, gp-multiturn `20261210-005044`.

- [ ] **Step 3: Write the failing tests**

```python
def test_parse_run_dir_reads_lifecycle_stages(tmp_path):
    # build tiered/t1-e/20261210/gp-chat/20261211-010959/ with config.yaml
    # {"load":{"type":"poisson","stages":[{"rate":2},{"rate":4}]}} and two stage_N_lifecycle_metrics.json
    run = parse_run_dir(run_dir, tmp_path)
    assert (run.setup, run.arm, run.day, run.workload, run.run_id) == ("tiered", "t1-e", "20261210", "gp-chat", "20261211-010959")
    assert [s.load for s in run.stages] == [2, 4]
    assert run.stages[0].input_tok_s == total_tok_s - output_tok_s   # values from the stage file
    assert run.stages[0].tpot_p90_ms == p90_tpot_seconds * 1000

def test_parse_run_dir_falls_back_to_partial_yaml(tmp_path): ...   # prompt/cached tokens None
def test_load_units(tmp_path): ...   # poisson→"req/s", concurrent→"concurrent requests", multi_turn→"concurrent sessions", sweep→requested_rate
def test_tarball_with_leading_folder(tmp_path): ...  # llm-d-benchmark-reports/tiered/... → same Run as parse_run_dir
def test_tarball_rejects_unsafe_members():           # "../x", "/etc/x", symlink, hardlink → RunParseError
def test_run_dir_too_shallow_is_an_error(tmp_path):  # fewer than 5 path parts → RunParseError naming the dir
def test_stages_json_fixture_groups_runs():
    runs = parse_stages_json(Path("tests/fixtures/tiered-20261210.json").read_bytes())
    assert {(r.workload, r.run_id) for r in runs} == {("agentic-replay","20261210-020535"), ("gp-chat","20261211-010959"), ("gp-heavy-tail","20261211-023142"), ("gp-multiturn","20261210-005044")}
    assert sum(len(r.stages) for r in runs) == 44

@pytest.mark.skipif(not REAL.exists(), reason="llm-d-benchmark-reports not present")
def test_real_tree_matches_build_report_data():
    # parse_tree(REAL) for tiered latest runs == parse_stages_json(fixture) on load, ttft_p90, tpot_p90_ms, input_tok_s, output_tok_s, cached_tokens (to 4 dp)
```

- [ ] **Step 4: Run the tests; expect import failures**

Run: `cd pricing && uv run pytest tests/test_runs.py -v` → FAIL (`ModuleNotFoundError: llmd_pricing.runs`).

- [ ] **Step 5: Implement `runs.py`**

Port `from_lifecycle`, `from_partial` and `stage_load` from `build_report_data.py` (rounding to 4 dp kept). `setup/arm/day/workload/run_id` are the last five parts of the run dir relative to the root. `sha256` is over `config.yaml` plus every stage file, sorted by name. `parse_tarball` opens with `tarfile.open(fileobj=…, mode="r:*")`, rejects members that are absolute, contain `..`, or are symlinks/hardlinks *before* extracting, then extracts into a `TemporaryDirectory` with `filter="data"`. `parse_stages_json` groups rows by `(setup_id, workload, run)`, takes `arm` = `"t1-e"` when absent, `sha256` over the canonical JSON of the group's rows.

- [ ] **Step 6: Run the tests; expect PASS**

Run: `cd pricing && uv run pytest tests/test_runs.py -v`

- [ ] **Step 7: Commit**

```bash
git add .gitignore pricing/pyproject.toml pricing/uv.lock pricing/src pricing/tests
git commit -m "pricing: project scaffold and inference-perf run parsing"
```

---

### Task 2: Pricing math

**Files:**
- Create: `pricing/src/llmd_pricing/model.py`
- Test: `pricing/tests/test_model.py`

**Interfaces:**
- Consumes: `Run`, `Stage` (Task 1).
- Produces (`llmd_pricing.model`):
  - `DEFAULT_TIERS: dict[str, tuple[float | None, float | None]]` (TTFT s, TPOT ms; `None` = no limit): the Global Constraints defaults
  - `@dataclass(frozen=True) class Inputs: model: str; setup: str; display_name: str = ""; context_tokens: int = 0; profile: str = ""; cud_unit: str = "g4-standard-48"; cud_inr_per_unit_month: float = 333000; units: int = 8; overhead_pct: float = 15; utilization_pct: float = 50; fx_inr_per_usd: float = 92.84; mix: dict[str, float] = {defaults}; w: float = 4; c: float = 0.1; tiers: dict[str, tuple[float | None, float | None]] = DEFAULT_TIERS` (the tiers to price, each with its limits). `display_name` and `context_tokens` are stored with the card for the price list and are not used by the math.
  - `class PricingError(ValueError)`
  - `cost_per_hour(i: Inputs) -> float`
  - `knee(stages: Sequence[Stage], limits: tuple[float | None, float | None]) -> Stage | None`
  - `equivalents(s: Stage, w: float, c: float) -> float`
  - `publish_inr(x: float) -> float` (ceil to paisa)
  - `rate_card(i: Inputs, runs: Sequence[Run]) -> dict`

`rate_card` result shape (the spec's JSON; Task 4 stores it, Task 5 returns it):

```
{"inputs": {...asdict(Inputs)}, "cost_per_hour_inr": float, "notes": [str],
 "tiers": {tier: {"ok": bool, "error": str | None, "mix_tok_s": float, "q": float, "capacity_equiv_s": float,
           "prices": {"input"|"cached"|"output"|"blended": {"inr": float, "inr_published": float, "usd": float}},
           "workloads": [{"workload", "share", "run_id", "run_ids", "knee_stage", "knee_load", "load_unit",
                          "equiv_s", "tok_s", "cached_share", "recovery_pct", "flagged"}]}}}
```

- [ ] **Step 1: Write the failing tests**

```python
RUNS = parse_stages_json(Path("tests/fixtures/tiered-20261210.json").read_bytes())
I = Inputs(model="gemma-4-31b", setup="tiered")

def test_sample_rate_card_standard():
    r = rate_card(I, RUNS); t = r["tiers"]["standard"]
    assert r["cost_per_hour_inr"] == pytest.approx(4196.712328767123)
    p = t["prices"]
    assert p["input"]["inr"] == pytest.approx(35.081129838890945)
    assert p["output"]["inr"] == pytest.approx(140.32451935556378)
    assert p["cached"]["inr"] == pytest.approx(3.5081129838890943)
    assert p["blended"]["inr"] == pytest.approx(25.796443680731993)
    assert [p[k]["inr_published"] for k in ("input","output","cached","blended")] == [35.09, 140.33, 3.51, 25.80]
    assert p["input"]["usd"] == round(35.081129838890945 / 92.84, 4)
    rec = {w["workload"]: round(w["recovery_pct"], 1) for w in t["workloads"]}
    assert rec == {"gp-chat": 98.8, "gp-heavy-tail": 85.7, "gp-multiturn": 116.1, "agentic-replay": 99.4}
    knees = {w["workload"]: w["knee_load"] for w in t["workloads"]}
    assert knees == {"gp-chat": 28, "gp-heavy-tail": 20, "gp-multiturn": 640, "agentic-replay": 192}
    assert {w["workload"]: w["flagged"] for w in t["workloads"]} == {"gp-chat": False, "gp-heavy-tail": True, "gp-multiturn": True, "agentic-replay": False}

def test_tier_limits_are_inputs():
    old = replace(I, tiers={"standard": (1, 100)}, mix={"gp-multiturn": 60, "gp-chat": 20, "agentic-replay": 20})
    t = rate_card(old, RUNS)["tiers"]["standard"]
    assert t["prices"]["input"]["inr"] == pytest.approx(37.396950834685924)
    assert t["prices"]["blended"]["inr"] == pytest.approx(24.669326255338255)
    assert {w["workload"]: w["knee_load"] for w in t["workloads"]} == {"gp-chat": 28, "gp-heavy-tail": 18, "gp-multiturn": 512, "agentic-replay": 64}
    r = rate_card(I, RUNS)["tiers"]       # default limits: agent 3/250 picks the same knees as standard 3/500
    assert r["agent"]["prices"] == r["standard"]["prices"]
    assert r["batch"]["prices"]["blended"]["inr"] == pytest.approx(24.468450284541163)
def test_null_limit_is_not_applied(): ...   # tiers {"x": (None, 30)} → knee bound by TPOT only; (3, None) → by TTFT only

def test_publish_inr_rounds_up(): assert publish_inr(0.311641) == 0.32 and publish_inr(3.12) == 3.12 and publish_inr(2.0000000001) == 2.0
def test_knee_skips_stages_with_missing_latency(): ...   # middle stage ttft_p90=None is ignored, higher passing stage wins
def test_batch_tier_takes_highest_stage(): ...
def test_tier_without_passing_stage_reports_error():
    t = rate_card(replace(I, tiers={"interactive": (0.5, 50)}), [one run whose every stage has ttft_p90 = 5])["tiers"]["interactive"]
    assert t["ok"] is False and "gp-chat" in t["error"] and "interactive" in t["error"]
def test_mix_is_normalised_with_a_note(): ...    # mix {gp-chat: 45, gp-multiturn: 45} → shares 0.5/0.5, a note mentions 90
def test_mix_workload_without_run_raises(): ...  # PricingError naming the workload
def test_missing_cached_tokens_count_as_zero_with_note(): ...
def test_repeats_use_median_run(): ...           # three runs of one workload with equiv/s 10, 20, 30 → run_id of the 20 one, all three in run_ids
```

- [ ] **Step 2: Run; expect FAIL** — `cd pricing && uv run pytest tests/test_model.py -v`

- [ ] **Step 3: Implement `model.py`**

Formulas exactly as the spec's steps 1–5:
- `cached_share = cached_tokens / prompt_tokens` (0 when either is missing).
- `equivalents = input·(1 − h) + c·input·h + w·output`. `tok_s = input + output`.
- Mix tok/s `= 1 / Σ(share / tok_s)`. `q = Σ share · equiv / tok_s`. `capacity = mix_tok_s · q`.
- Input price `= cost/hr ÷ (capacity · utilization · 3600) · 1e6`. Output `= w ·` input, cached `= c ·` input, blended `= q ·` input.
- `recovery_pct = 100 · equiv / capacity` for every workload, in the mix or not.

`knee` walks stages in load order and keeps the last one with non-null latencies inside both limits; a `None` limit is not applied. `rate_card` prices exactly the tiers in `Inputs.tiers`, at the limits given there. With repeats, group runs by workload, compute the knee per run, and pick the run at `statistics.median_low` of equiv/s. A tier error leaves that tier `ok: False` and the other tiers computed. Runs whose `setup` differs from `Inputs.setup` raise `PricingError`.

- [ ] **Step 4: Run; expect PASS**

- [ ] **Step 5: Commit** — `git commit -m "pricing: rate card math with tiers, mix, rounding and recovery"`

---

### Task 3: Weight fit

**Files:**
- Create: `pricing/src/llmd_pricing/fit.py`
- Test: `pricing/tests/test_fit.py`

**Interfaces:**
- Consumes: `Run` (Task 1), `knee` (Task 2).
- Produces (`llmd_pricing.fit`):
  - `@dataclass(frozen=True) class Cell: input_tokens: float; output_tokens: float; gpu_s_per_req: float; hit: float = 0.0; run_id: str = ""`
  - `cell_from_run(run: Run, limits: tuple[float | None, float | None], gpus: int) -> Cell`: knee stage; `input = prompt_tokens / ok`, `output = output_tok_s / completed_rps`, `gpu_s = gpus / completed_rps`, `hit = cached / prompt`. Raises `PricingError` when the knee lacks prompt tokens.
  - `fit_w(cells: Sequence[Cell], beta_correction: float = 1.0) -> dict` → `{"alpha","beta","gamma","w","residuals": [float], "beta_correction"}`; `w = beta·beta_correction / alpha`
  - `fit_c(cells: Sequence[Cell], alpha: float) -> dict` → `{"c", "slope", "intercept", "residuals"}`

`beta_correction` carries the spec's draft-acceptance correction; the platform team supplies it, and it is stored with the fit.

- [ ] **Step 1: Write the failing tests**

```python
A, B, G = 1e-5, 4e-5, 0.01
def test_fit_w_recovers_known_weights():
    cells = [Cell(i, o, A*i + B*o + G) for i in (256, 1024, 4096, 16384) for o in (64, 256, 1024)]
    f = fit_w(cells)
    assert f["w"] == pytest.approx(4, rel=0.01) and f["gamma"] == pytest.approx(G, rel=0.01)
def test_fit_w_with_noise_within_one_percent(): ...    # ±0.5% deterministic noise pattern, w within 1%
def test_fit_w_needs_three_distinct_shapes(): ...      # PricingError
def test_fit_c_recovers_cached_weight():
    cells = [Cell(4096, 256, A*4096*(1-h) + 0.1*A*4096*h + B*256 + G, hit=h) for h in (0, 0.5, 0.9)]
    assert fit_c(cells, A)["c"] == pytest.approx(0.1, rel=0.01)
def test_beta_correction_scales_w(): assert fit_w(cells, 0.8)["w"] == pytest.approx(3.2, rel=0.01)
```

- [ ] **Step 2: Run; expect FAIL**

- [ ] **Step 3: Implement** — least squares via the 3×3 normal equations solved by Gaussian elimination with partial pivoting. `fit_c` is a 1-D OLS of `gpu_s` on `hit`; `c = 1 + slope / (alpha · mean(input_tokens))`.

- [ ] **Step 4: Run; expect PASS**

- [ ] **Step 5: Commit** — `git commit -m "pricing: least-squares fit for output and cached weights"`

---

### Task 4: SQLite store

**Files:**
- Create: `pricing/src/llmd_pricing/store.py`
- Test: `pricing/tests/test_store.py`

**Interfaces:**
- Consumes: `Run`, `Stage` (Task 1).
- Produces (`llmd_pricing.store`):
  - `connect(path: str) -> sqlite3.Connection` (WAL, `foreign_keys=ON`, `row_factory=sqlite3.Row`, migrations applied via `PRAGMA user_version`; `check_same_thread=False`)
  - `add_runs(conn, runs: list[Run], actor: str) -> dict` → `{"added": [id], "skipped": [id], "conflicts": [{"setup","workload","run_id","existing_id"}]}`
  - `list_runs(conn, setup: str | None = None, workload: str | None = None, day: str | None = None) -> list[dict]` (run rows without stages; includes `excluded`, `excluded_reason`)
  - `get_run(conn, run_pk: int) -> dict | None` (with `stages`)
  - `set_excluded(conn, run_pk: int, excluded: bool, reason: str | None) -> None` (KeyError if unknown)
  - `load_runs(conn, run_pks: list[int]) -> list[Run]` (KeyError naming unknown ids, ValueError naming excluded ids)
  - `add_fit(conn, model: str, result: dict, run_pks: list[int], actor: str) -> int`; `get_fit(conn, fit_id: int) -> dict | None`
  - `class Conflict(Exception)`
  - `submit_rate_card(conn, model: str, inputs: dict, result: dict, run_pks: list[int], actor: str, note: str) -> int` (returns the version, stored as `pending`; `Conflict` if the model already has a pending card)
  - `decide_rate_card(conn, model: str, version: int, approve: bool, actor: str, comment: str) -> None` (`KeyError` if unknown, `Conflict` if already decided, `PermissionError` if `actor` submitted it)
  - `get_rate_card(conn, model: str, version: int | None = None) -> dict | None` (None = latest **approved**; a given version is returned whatever its status)
  - `list_rate_cards(conn, model: str | None = None) -> list[dict]` (model, version, status, note, submitted_by, submitted_at, decided_by, decided_at, decision_comment, and `standard_prices`: the Standard tier's published ₹ input, cached, output and blended; no result body)
  - `price_list(conn) -> list[dict]`: one row per model that has an approved card, from its latest approved version: `{"model", "display_name", "context_tokens", "version", "approved_at", "prices": {"input", "cached", "output"}, "cached_discount_pct"}`. Prices are the Standard tier's `inr_published`; `cached_discount_pct = round(100 · (1 − c))`; `display_name` falls back to `model`.

Schema (migration 1):

```sql
CREATE TABLE runs (id INTEGER PRIMARY KEY, setup TEXT NOT NULL, arm TEXT NOT NULL, day TEXT NOT NULL,
  workload TEXT NOT NULL, run_id TEXT NOT NULL, config TEXT NOT NULL, sha256 TEXT NOT NULL,
  uploaded_by TEXT NOT NULL, uploaded_at TEXT NOT NULL, excluded INTEGER NOT NULL DEFAULT 0, excluded_reason TEXT,
  UNIQUE (setup, workload, run_id));
CREATE TABLE stages (run_pk INTEGER NOT NULL REFERENCES runs(id), stage INTEGER NOT NULL, load REAL, load_unit TEXT,
  ttft_p90 REAL, tpot_p90_ms REAL, input_tok_s REAL, output_tok_s REAL, completed_rps REAL,
  prompt_tokens REAL, cached_tokens REAL, ok INTEGER, failed INTEGER, PRIMARY KEY (run_pk, stage));
CREATE TABLE weight_fits (id INTEGER PRIMARY KEY, model TEXT NOT NULL, result TEXT NOT NULL, run_pks TEXT NOT NULL,
  created_by TEXT NOT NULL, created_at TEXT NOT NULL);
CREATE TABLE rate_cards (model TEXT NOT NULL, version INTEGER NOT NULL, inputs TEXT NOT NULL, result TEXT NOT NULL,
  run_pks TEXT NOT NULL, note TEXT NOT NULL DEFAULT '', submitted_by TEXT NOT NULL, submitted_at TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
  decided_by TEXT, decided_at TEXT, decision_comment TEXT, PRIMARY KEY (model, version));
CREATE UNIQUE INDEX rate_cards_one_pending ON rate_cards (model) WHERE status = 'pending';
CREATE TRIGGER rate_cards_one_decision BEFORE UPDATE ON rate_cards
  WHEN OLD.status != 'pending' OR NEW.status NOT IN ('approved', 'rejected')
    OR NEW.model IS NOT OLD.model OR NEW.version IS NOT OLD.version OR NEW.inputs IS NOT OLD.inputs
    OR NEW.result IS NOT OLD.result OR NEW.run_pks IS NOT OLD.run_pks OR NEW.note IS NOT OLD.note
    OR NEW.submitted_by IS NOT OLD.submitted_by OR NEW.submitted_at IS NOT OLD.submitted_at
  BEGIN SELECT RAISE(ABORT, 'rate cards are immutable'); END;
CREATE TRIGGER rate_cards_no_delete BEFORE DELETE ON rate_cards BEGIN SELECT RAISE(ABORT, 'rate cards are immutable'); END;
```

Times are UTC ISO-8601. JSON columns hold `json.dumps(..., sort_keys=True)`.

- [ ] **Step 1: Write the failing tests**

```python
def test_add_runs_then_reupload_is_skipped(conn): ...           # second add_runs → added [], skipped [id]
def test_same_key_different_content_is_a_conflict(conn): ...    # sha differs → conflicts lists it; stored row unchanged
def test_load_runs_round_trips_stages(conn): ...                # load_runs == original Run (stages equal)
def test_excluded_run_cannot_be_loaded(conn): ...               # ValueError mentioning the id
def test_concurrent_submits_leave_one_pending(tmp_path):
    # two threads, each with its own connect(path), submit for "m" at once → one returns 1, the other raises Conflict; one row stored
def test_versions_are_gap_free(conn): ...                       # submit, reject, submit, approve, submit → versions 1, 2, 3
def test_rate_cards_are_immutable(conn):
    submit_rate_card(...)
    with pytest.raises(sqlite3.IntegrityError): conn.execute("UPDATE rate_cards SET result='{}'")
    with pytest.raises(sqlite3.IntegrityError): conn.execute("DELETE FROM rate_cards")
    decide_rate_card(conn, "m", 1, True, "appr", "ok")
    with pytest.raises(sqlite3.IntegrityError): conn.execute("UPDATE rate_cards SET status='rejected'")
def test_decide_rules(conn): ...                                # submitter → PermissionError; second decision → Conflict; unknown version → KeyError; row unchanged each time
def test_current_is_latest_approved(conn): ...                  # v1 approved, v2 rejected, v3 pending → get_rate_card(conn, "m")["version"] == 1; get_rate_card(conn, "m", 2)["status"] == "rejected"
def test_price_list_uses_standard_of_latest_approved(conn): ... # nothing approved → []; after approval → one row, prices == Standard inr_published, cached_discount_pct == 90 for c = 0.1
def test_reopen_keeps_data(tmp_path): ...                       # connect twice to the same file; migrations not re-applied
```

- [ ] **Step 2: Run; expect FAIL**

- [ ] **Step 3: Implement** — `submit_rate_card` runs `BEGIN IMMEDIATE`, raises `Conflict` if the model has a pending row, reads `COALESCE(MAX(version), 0) + 1` for the model, inserts, commits. `decide_rate_card` runs `BEGIN IMMEDIATE`, reads the row, applies its three checks, then updates `status`, `decided_by`, `decided_at` and `decision_comment` only. `connect` sets `busy_timeout = 5000`. `RAISE(ABORT)` and the unique index surface as `sqlite3.IntegrityError`.

- [ ] **Step 4: Run; expect PASS**

- [ ] **Step 5: Commit** — `git commit -m "pricing: SQLite store with rate card approval"`

---

### Task 5: HTTP API

**Files:**
- Create: `pricing/src/llmd_pricing/api.py`
- Test: `pricing/tests/test_api.py`

**Interfaces:**
- Consumes: Tasks 1–4.
- Produces:
  - `create_app(db_path: str, write_token: str, preparers: Collection[str] = (), approvers: Collection[str] = (), email_header: str = "X-Forwarded-Email") -> FastAPI` (ValueError if `write_token` is empty)
  - `app_from_env() -> FastAPI` (reads the Global Constraints env; uvicorn `--factory` target)

Endpoints (all under `/v1` except `/healthz`; the pages come in Tasks 6 and 7). Auth column: `platform` = preparer or approver, `signed in` = any email header, `open` = no check:

| Route | Auth | Body / query | Response |
|---|---|---|---|
| `GET /healthz` | none | | `{"ok": true}` after a `SELECT 1` |
| `POST /v1/runs` | platform or token | multipart `file`: `*.tar.gz`/`*.tgz` → `parse_tarball`, `*.json` → `parse_stages_json` | 200 `add_runs` result; 400 on `RunParseError` |
| `GET /v1/runs` | platform | `setup`, `workload`, `day` | `list_runs` |
| `GET /v1/runs/{id}` | platform | | `get_run`; 404 |
| `PATCH /v1/runs/{id}` | platform | `{"excluded": bool, "reason": str \| null}` | 204; 404 |
| `POST /v1/fits` | platform | `{"model", "gpus", "limits": [3, 500], "shape_run_ids": [int], "prefix_run_ids": [int], "beta_correction": 1.0}` | `{"id", "w", "c", "alpha", "beta", "gamma", ...}` |
| `POST /v1/quotes` | platform | `{"inputs": {Inputs fields minus w/c; `tiers` as `{"standard": [3, 500], "batch": [null, null]}`, omitted = defaults}, "weights": {"output": 4, "cached": 0.1} \| {"fit_id": int}, "run_ids": [int]}` | `rate_card` result; nothing stored |
| `POST /v1/rate-cards` | platform | same as quotes, plus `"note": str` | `{"model", "version", "status": "pending", "result"}`; 422 if `standard` is not among the tiers or any requested tier has `ok: false`; 409 if the model has a pending version |
| `POST /v1/rate-cards/{model}/{version}/decision` | approver | `{"approve": bool, "comment": str}` | 204; 404 unknown; 403 for a preparer or for the version's submitter; 409 if already decided |
| `GET /v1/rate-cards` | open | `model` | `list_rate_cards` |
| `GET /v1/rate-cards/{model}/current` | open | | latest approved card; 404 if none |
| `GET /v1/rate-cards/{model}/{version}` | open | | stored card with its status; 404 |
| `GET /v1/price-list` | open | | `price_list` |
| `GET /v1/me` | signed in | | `{"email", "role"}`, `role` one of `"preparer"`, `"approver"`, `null`; 401 without the header |

Identity is one FastAPI dependency: it reads the email header, lower-cases it and looks up the role, as in Global Constraints. `actor` for stored rows is that email. On `POST /v1/runs` only, a request without the header may instead send `Authorization: Bearer <token>`, compared with `hmac.compare_digest`; its `actor` is `"token"`. The token is ignored everywhere else. `store.Conflict` → 409 and `PermissionError` → 403. `PricingError`, `KeyError` and `ValueError` from `load_runs` → 422 with the message. Request bodies are Pydantic models whose fields mirror `Inputs`.

- [ ] **Step 1: Write the failing tests**

```python
@pytest.fixture
def client(tmp_path):
    return TestClient(create_app(str(tmp_path / "p.db"), "secret", preparers=["prep@x.test"], approvers=["appr@x.test", "Appr2@x.test"]))
def who(email): return {"X-Forwarded-Email": email}
P, A, A2 = who("prep@x.test"), who("appr@x.test"), who("appr2@x.test")
T = {"Authorization": "Bearer secret"}

def test_platform_needs_identity(client):
    assert client.post("/v1/quotes", json={}).status_code == 401
    assert client.get("/v1/runs", headers=who("someone@x.test")).status_code == 403
def test_token_only_uploads(client):
    assert client.post("/v1/runs", headers=T, files={"file": ("stages.json", FIXTURE_BYTES)}).status_code == 200
    assert client.post("/v1/quotes", headers=T, json={}).status_code == 401 and client.get("/v1/runs", headers=T).status_code == 401
def test_reads_are_open(client):
    assert client.get("/v1/rate-cards").status_code == 200 and client.get("/v1/price-list").json() == []
def test_me(client):
    assert client.get("/v1/me").status_code == 401
    assert client.get("/v1/me", headers=A2).json() == {"email": "appr2@x.test", "role": "approver"}
    assert client.get("/v1/me", headers=who("someone@x.test")).json()["role"] is None
def test_upload_quote_submit_approve_round_trip(client):
    up = client.post("/v1/runs", headers=P, files={"file": ("stages.json", FIXTURE_BYTES)}).json()
    ids = up["added"]; assert len(ids) == 4
    body = {"inputs": {"model": "gemma-4-31b", "setup": "tiered", "display_name": "Gemma 4 31B-it", "context_tokens": 32768},
            "weights": {"output": 4, "cached": 0.1}, "run_ids": ids, "note": "first card"}
    q = client.post("/v1/quotes", headers=P, json=body).json()
    assert q["tiers"]["standard"]["prices"]["blended"]["inr_published"] == 25.80
    body2 = {**body, "inputs": {**body["inputs"], "tiers": {"standard": [1, 100]}, "mix": {"gp-multiturn": 60, "gp-chat": 20, "agentic-replay": 20}}}
    assert client.post("/v1/quotes", headers=P, json=body2).json()["tiers"]["standard"]["prices"]["blended"]["inr_published"] == 2.06
    D = "/v1/rate-cards/gemma-4-31b/%d/decision"
    r = client.post("/v1/rate-cards", headers=P, json=body).json(); assert (r["version"], r["status"]) == (1, "pending")
    assert client.get("/v1/rate-cards/gemma-4-31b/current").status_code == 404 and client.get("/v1/price-list").json() == []
    assert client.post("/v1/rate-cards", headers=A, json=body).status_code == 409                       # one pending per model
    assert client.post(D % 1, headers=P, json={"approve": True, "comment": ""}).status_code == 403      # preparer cannot decide
    assert client.post(D % 1, headers=A, json={"approve": True, "comment": "ok"}).status_code == 204
    assert client.post(D % 1, headers=A2, json={"approve": False, "comment": ""}).status_code == 409    # already decided
    row, = client.get("/v1/price-list").json()
    assert row["display_name"] == "Gemma 4 31B-it" and row["prices"] == {"input": 35.09, "cached": 3.51, "output": 140.33} and row["cached_discount_pct"] == 90
    assert client.post("/v1/rate-cards", headers=A, json=body).json()["version"] == 2
    assert client.post(D % 2, headers=A, json={"approve": True, "comment": ""}).status_code == 403      # own submission
    assert client.get("/v1/rate-cards/gemma-4-31b/current").json()["version"] == 1                      # pending is not current
    assert client.post(D % 2, headers=A2, json={"approve": False, "comment": "mix is stale"}).status_code == 204
    assert client.get("/v1/rate-cards/gemma-4-31b/2").json()["status"] == "rejected"
    assert client.post("/v1/rate-cards", headers=P, json=body).json()["version"] == 3
    assert client.post(D % 3, headers=A, json={"approve": True, "comment": ""}).status_code == 204
    assert client.get("/v1/rate-cards/gemma-4-31b/current").json()["version"] == 3
    v1 = client.get("/v1/rate-cards/gemma-4-31b/1").json(); assert v1["version"] == 1 and v1["status"] == "approved"
def test_submit_without_standard_tier_is_422(client): ...   # tiers {"batch": [null, null]} → 422, nothing stored
def test_unsafe_tarball_is_400_and_stores_nothing(client): ...
def test_quote_with_excluded_run_is_422(client): ...        # message contains the run id
def test_quote_with_run_from_other_setup_is_422(client): ...
def test_quote_with_mix_workload_missing_is_422(client): ...
def test_submit_with_failing_tier_is_422(client): ...       # tiers standard + {"interactive": [0.5, 50]} on a run that never passes it
def test_fit_then_quote_with_fit_id(client): ...            # synthetic shape-grid runs uploaded as stages.json; quote uses fit's w
def test_app_refuses_empty_token(tmp_path): pytest.raises(ValueError, create_app, str(tmp_path / "p.db"), "")
```

- [ ] **Step 2: Run; expect FAIL**

- [ ] **Step 3: Implement `api.py`** — one `sqlite3` connection per request via a FastAPI dependency (`connect(db_path)` then close). The `fit_id` path loads the fit and uses its `w` and `c`, recording `fit_id` in the stored inputs.

- [ ] **Step 4: Run the whole suite; expect PASS** — `cd pricing && uv run pytest -v`

- [ ] **Step 5: Commit** — `git commit -m "pricing: FastAPI service for runs, fits, quotes and rate cards"`

---

### Task 6: Price list page

**Files:**
- Create: `pricing/src/llmd_pricing/static/index.html`
- Modify: `pricing/src/llmd_pricing/api.py` (serve `GET /` → `index.html`, mount `/static`)
- Test: `pricing/tests/test_api.py` (add `test_price_list_page_served`)

**Interfaces:**
- Consumes: `GET /v1/price-list` only.

One static page in vanilla JS, open without sign-in, following the approved design in `docs/superpowers/designs/2026-12-16-price-list/` (colours, type and spacing from its inline styles). Read the spec's "Price list page" first. It holds:
- the dark header: "Token Factory", a "Platform team sign-in" link to `/calculator`, the headline, and the lowest input price on the list ("From ₹X per 1M input tokens"; with two or more models the label reads "N models · from");
- one model → the card of `Main.dc.html`: name, model ID, context length, an "Available" tag, and input, cached input and output prices, with "N% off input" (`cached_discount_pct`) under the cached price;
- two or more models → the table of `Many.dc.html`: model, context, input, cached input, output;
- the three fixed notes (cached input, commitments, new models), copied from the design;
- no approved card → "No approved prices yet" and no prices.

Not on this page: tiers, blended price, US$, the design's "Example" rows and made-up prices. `context_tokens` is shown in k (32768 → "32k"). The design loads Inter, Space Grotesk and JetBrains Mono from Google Fonts; keep the link, and give every `font-family` a system fallback so the page still reads where that host is blocked. API text goes into the page with `textContent`, never `innerHTML`.

- [ ] **Step 1: Write the failing test** — `test_price_list_page_served`: `GET /` without any header is 200, `text/html`, and the body contains `Token Factory`, `Platform team sign-in` and `/v1/price-list`.
- [ ] **Step 2: Run; expect FAIL**
- [ ] **Step 3: Implement the page and the route**
- [ ] **Step 4: Run; expect PASS.** The manual check comes at the end of Task 7, once a card can be approved.
- [ ] **Step 5: Commit** — `git commit -m "pricing: open price list page"`

---

### Task 7: Calculator page

**Files:**
- Create: `pricing/src/llmd_pricing/static/calculator.html`
- Modify: `pricing/src/llmd_pricing/api.py` (serve `GET /calculator` → `calculator.html`)
- Test: `pricing/tests/test_api.py` (add `test_calculator_served`)

**Interfaces:**
- Consumes: the Task 5 endpoints only; no pricing math in the page.

One static page in vanilla JS, laid out like the portal prototype (https://claude.ai/artifact/Qi6221xwdgKoEPmQBTyWAT). Sign-in is the proxy's job: the page has no login form and no token field. On load it calls `GET /v1/me`; on 401, or a null role, it shows "The calculator is for the platform team" with a link back to the price list, and nothing else. Otherwise it shows the email and role, and:
- block 1, benchmark runs: upload (`.tar.gz` or `stages.json`) showing added / skipped / conflicts; a runs table filtered by setup, with an exclude toggle and reason, the knee at the selected tier, and run selection (default: latest run per workload for the chosen setup);
- block 2, cost and demand: model, display name, context length, the cost inputs and the traffic mix, prefilled with the Global Constraints defaults;
- block 3, service tiers and token weights: a row per tier (on/off switch, TTFT p90 and TPOT p90 limit fields, blank = no limit; Standard cannot be switched off), and the weights;
- a "Recalculate" button → `POST /v1/quotes`. Changing an input does not recompute and never reloads the page. Instead, the shown result is marked stale ("Inputs changed. Recalculate to update.") and Submit is disabled until Recalculate has run on the current inputs;
- the result: rate card per tier with blended and US$ prices, the working steps, and recovery bars per workload;
- the approval block:
  - "Submit vN for approval" with a note → `POST /v1/rate-cards`, sending the same inputs as the last Recalculate. A 409 shows "vN is already waiting for approval";
  - the pending version, if any: submitter, time, Standard blended price and note. An approver who did not submit it also gets a comment field and "Approve and list" / "Reject" → `POST …/decision`. Everyone else sees "An approver must sign this off";
  - a table of the model's versions from `GET /v1/rate-cards?model=…`: status, Standard blended price, submitter and time, decision and comment, each opening its stored result.

Recovery outside 90–110% is shown in a warning colour. All labels say "g4-standard-48 units" and "CUD per g4-standard-48". API text goes into the page with `textContent`.

- [ ] **Step 1: Write the failing test** — `test_calculator_served`: `GET /calculator` is 200, `text/html`, and the body contains `Recalculate`, `Submit`, `Approve and list` and `g4-standard-48`.
- [ ] **Step 2: Run; expect FAIL**
- [ ] **Step 3: Implement the page and the route**
- [ ] **Step 4: Run; expect PASS**, then a manual check. Locally there is no proxy, so send the email header from the browser with a header-editing extension. Start with `cd pricing && PRICING_DB=/tmp/p.db PRICING_WRITE_TOKEN=dev PRICING_PREPARERS=prep@x.test PRICING_APPROVERS=appr@x.test uv run uvicorn --factory llmd_pricing.api:app_from_env --port 8080`.
  1. No header: http://localhost:8080 shows "No approved prices yet"; `/calculator` shows the platform-team message.
  2. As `prep@x.test`: upload `tests/fixtures/tiered-20261210.json`; Recalculate shows ₹35.09 / ₹140.33 / ₹3.51 / ₹25.80 at Standard and the same at Agent. Set Standard's TTFT limit to 1: the result shows as stale and Submit is disabled; Recalculate moves the gp-multiturn knee to 512 users and raises the prices. Set it back to 3, Recalculate, and submit v1 with a note. No Approve button is shown, and the price list is still empty.
  3. As `appr@x.test`: approve v1. The price list now shows the card with ₹35.09 / ₹3.51 / ₹140.33, "90% off input" and "From ₹35.09".
  4. As `appr@x.test`: change utilization to 60, Recalculate, submit v2. The Approve button is not offered on v2, and the price list still shows v1's prices.
- [ ] **Step 5: Commit** — `git commit -m "pricing: calculator page with submit and approval"`

---

### Task 8: Container, Kubernetes manifests and README

**Files:**
- Create: `pricing/Dockerfile`, `pricing/.dockerignore`
- Create: `pricing/deploy/kustomization.yaml`, `pricing/deploy/pvc.yaml`, `pricing/deploy/deployment.yaml`, `pricing/deploy/service.yaml`, `pricing/deploy/roles.yaml`, `pricing/deploy/networkpolicy.yaml`
- Create: `pricing/README.md`
- Modify: `README.md` (list the three modules: `pipeline/`, `benchmarks/`, `pricing/`, one line each)

Decisions:
- Image: `python:3.12-slim`, uv copied from `ghcr.io/astral-sh/uv`, `uv sync --frozen --no-dev`, non-root user, `EXPOSE 8080`, `CMD uvicorn --factory llmd_pricing.api:app_from_env --host 0.0.0.0 --port 8080`.
- Deployment `llmd-pricing`: `replicas: 1`, `strategy: Recreate`, PVC `llmd-pricing-data` (ReadWriteOnce, 5Gi) at `/data`, env `PRICING_DB=/data/pricing.db`, `PRICING_WRITE_TOKEN` from Secret `llmd-pricing` key `write-token`, `PRICING_PREPARERS`, `PRICING_APPROVERS` and `PRICING_EMAIL_HEADER` from ConfigMap `llmd-pricing-roles`, readiness and liveness on `/healthz`, `runAsNonRoot: true`, and `fsGroup` so the volume is writable.
- ConfigMap `llmd-pricing-roles` (`roles.yaml`): the two email lists and the header name, with placeholder emails. Changing a role is an edit to this file and a restart.
- Service `llmd-pricing`: ClusterIP, port 80 → 8080.
- NetworkPolicy `llmd-pricing`: ingress to port 8080 only from the SSO proxy's pods (namespace and pod labels are values at the top of the file, to be set once the proxy is chosen). Billing and every other in-cluster reader go through the proxy's open paths. This is the check the spec asks for: without it any pod could send an approver's email.
- `kustomization.yaml` sets `namespace: llm-d` (the `NAMESPACE` in `pipeline/envs/example.env`) and `images:` for the tag.
- The README covers local run (with the header-extension note from Task 7), tests, build and push, creating the Secret (`kubectl -n llm-d create secret generic llmd-pricing --from-literal=write-token=$(openssl rand -hex 32)`), editing the role lists, `kubectl apply -k pricing/deploy`, the API table from Task 5, the backup note from the spec's "Left to the builder", and what the SSO proxy must do:
  - let through without sign-in: `GET /`, `GET /static/*`, `GET /v1/price-list`, `GET /v1/rate-cards` and below; require sign-in for everything else;
  - set the email header itself on every request it forwards, replacing any value the client sent;
  - checks to run once it is in place: a request with a hand-set email header and no session does not reach a platform endpoint; a pod outside the proxy cannot connect to `llmd-pricing:80`; the kubelet probes still pass.

- [ ] **Step 1: Write the files**
- [ ] **Step 2: Verify the image** — `docker build -t llmd-pricing:dev pricing && docker run --rm -e PRICING_WRITE_TOKEN=x -e PRICING_DB=/tmp/p.db -p 8080:8080 llmd-pricing:dev`, then `curl -s localhost:8080/healthz` → `{"ok":true}`, `curl -s -o /dev/null -w '%{http_code}' localhost:8080/` → `200`, and `curl -s -o /dev/null -w '%{http_code}' localhost:8080/v1/runs` → `401`. Without `PRICING_WRITE_TOKEN` the container exits non-zero.
- [ ] **Step 3: Verify the manifests** — `kubectl kustomize pricing/deploy` renders without error, with one Deployment (replicas 1, Recreate), one PVC, one Service, one ConfigMap and one NetworkPolicy. Confirm the cluster enforces NetworkPolicy; if it does not, say so in the README and do not expose the service until it does.
- [ ] **Step 4: Commit** — `git commit -m "pricing: container image, Kubernetes manifests and README"`
