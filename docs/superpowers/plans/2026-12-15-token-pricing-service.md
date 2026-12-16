# Token Pricing Service Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A third top-level module, `pricing/`, that runs as a FastAPI + SQLite service. The platform team uploads inference-perf runs, previews and publishes versioned per-model rate cards, and billing reads them later.

**Architecture:** One uv-managed Python project. `runs.py` parses run folders, tarballs and `stages.json` into `Run`/`Stage` records. `model.py` (pure math) and `fit.py` turn runs into rate cards and weights. `store.py` keeps runs, fits and insert-only rate cards in SQLite. `api.py` exposes them over `/v1` with a bearer token on writes. A static page drives the API.

**Tech Stack:** Python ≥ 3.12, uv, FastAPI, uvicorn, python-multipart, stdlib `sqlite3`; pytest + httpx for tests; Docker; Kubernetes manifests with kustomize.

**Spec:** `docs/superpowers/specs/2026-12-15-token-pricing-design.md`. Read it first; this plan only adds the decisions the spec leaves open.

## Global Constraints

- Everything new lives under `pricing/`. Nothing under `pipeline/`, `benchmarks/` or `llm-d-benchmark-reports/` changes.
- Runtime dependencies: `fastapi`, `uvicorn`, `python-multipart` only. Dev: `pytest`, `httpx`. No ORM, pandas or numpy.
- Run layout: `<setup>/<arm>/<day>/<workload>/<run-id>/` with `config.yaml` (JSON content) and `stage_N_lifecycle_metrics.json`, falling back to `inference-perf.partial.stage_N.yaml` (JSON content) as `build_report_data.py` does.
- SLO tiers (p90 TTFT s, p90 TPOT ms), defaults: interactive 0.5/50, standard 3/500, agent 3/250, batch no limit. The limits are quote inputs, not constants: each request carries its tiers with their limits, `null` meaning no limit on that metric.
- `cost/hr = units × cud_inr_per_unit_year ÷ 8760 × (1 + overhead_pct/100)`. Defaults: `cud_unit: g4-standard-48`, `cud_inr_per_unit_year: 333000`, `units: 8`, `overhead_pct: 15`, `utilization_pct: 50`, `fx_inr_per_usd: 88`, mix `{gp-multiturn: 50, agentic-replay: 20, gp-chat: 15, gp-heavy-tail: 15}` (the spec's mapping of production traffic), weights `{output: 4, cached: 0.1}`.
- Published ₹ prices: rounded **up** to the paisa (2 dp). US$: 4 dp. JSON keeps unrounded values beside published ones.
- Recovery outside 90–110% is flagged.
- Rate cards are insert-only; versions 1, 2, 3 … per model.
- Env: `PRICING_DB` (default `/data/pricing.db`), `PRICING_WRITE_TOKEN` (required; the app refuses to start without it).
- Commit messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **Malicious or sloppy tarball** (`../x`, absolute paths, symlinks, hard links): the upload is rejected with 400 and nothing is stored. Test in Task 1 (`test_tarball_rejects_unsafe_members`) and Task 5.
2. **Same run uploaded twice, or once as a folder and once via `stages.json`**: identity is `(setup, workload, run_id)`. Same content → skipped; different content → listed as a conflict, not stored, never overwriting. Test in Task 4.
3. **Stages with missing numbers** (partial-yaml stages without prompt tokens, `ttft_p90` null, cached tokens not recorded): the knee skips stages with null TTFT/TPOT; missing cached tokens count as 0% hit and the result notes it. Test in Task 2.
4. **Quote built from the wrong runs** (an excluded run, a run from another setup, a mix workload with no run): 422 whose message names the run or workload. Test in Task 5.
5. **Two publishes for the same model at once**: versions stay unique and gap-free; neither overwrites the other. Test in Task 4 (`test_publish_versions_are_unique`).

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
  - `@dataclass(frozen=True) class Inputs: model: str; setup: str; profile: str = ""; cud_unit: str = "g4-standard-48"; cud_inr_per_unit_year: float = 333000; units: int = 8; overhead_pct: float = 15; utilization_pct: float = 50; fx_inr_per_usd: float = 88; mix: dict[str, float] = {defaults}; w: float = 4; c: float = 0.1; tiers: dict[str, tuple[float | None, float | None]] = DEFAULT_TIERS` (the tiers to price, each with its limits)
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
    assert r["cost_per_hour_inr"] == pytest.approx(349.7260273972602)
    p = t["prices"]
    assert p["input"]["inr"] == pytest.approx(2.9234274865742456)
    assert p["output"]["inr"] == pytest.approx(11.693709946296982)
    assert p["cached"]["inr"] == pytest.approx(0.29234274865742454)
    assert p["blended"]["inr"] == pytest.approx(2.1497036400609995)
    assert [p[k]["inr_published"] for k in ("input","output","cached","blended")] == [2.93, 11.70, 0.30, 2.15]
    assert p["input"]["usd"] == round(2.9234274865742456 / 88, 4)
    rec = {w["workload"]: round(w["recovery_pct"], 1) for w in t["workloads"]}
    assert rec == {"gp-chat": 98.8, "gp-heavy-tail": 85.7, "gp-multiturn": 116.1, "agentic-replay": 99.4}
    knees = {w["workload"]: w["knee_load"] for w in t["workloads"]}
    assert knees == {"gp-chat": 28, "gp-heavy-tail": 20, "gp-multiturn": 640, "agentic-replay": 192}
    assert {w["workload"]: w["flagged"] for w in t["workloads"]} == {"gp-chat": False, "gp-heavy-tail": True, "gp-multiturn": True, "agentic-replay": False}

def test_tier_limits_are_inputs():
    old = replace(I, tiers={"standard": (1, 100)}, mix={"gp-multiturn": 60, "gp-chat": 20, "agentic-replay": 20})
    t = rate_card(old, RUNS)["tiers"]["standard"]
    assert t["prices"]["input"]["inr"] == pytest.approx(3.11641256955716)
    assert t["prices"]["blended"]["inr"] == pytest.approx(2.0557771879448548)
    assert {w["workload"]: w["knee_load"] for w in t["workloads"]} == {"gp-chat": 28, "gp-heavy-tail": 18, "gp-multiturn": 512, "agentic-replay": 64}
    r = rate_card(I, RUNS)["tiers"]       # default limits: agent 3/250 picks the same knees as standard 3/500
    assert r["agent"]["prices"] == r["standard"]["prices"]
    assert r["batch"]["prices"]["blended"]["inr"] == pytest.approx(2.0390375237117637)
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
  - `publish_rate_card(conn, model: str, inputs: dict, result: dict, run_pks: list[int], actor: str) -> int` (returns the version)
  - `get_rate_card(conn, model: str, version: int | None = None) -> dict | None` (None = current)
  - `list_rate_cards(conn, model: str | None = None) -> list[dict]` (model, version, published_at, published_by; no result body)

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
  run_pks TEXT NOT NULL, published_by TEXT NOT NULL, published_at TEXT NOT NULL, PRIMARY KEY (model, version));
CREATE TRIGGER rate_cards_no_update BEFORE UPDATE ON rate_cards BEGIN SELECT RAISE(ABORT, 'rate cards are immutable'); END;
CREATE TRIGGER rate_cards_no_delete BEFORE DELETE ON rate_cards BEGIN SELECT RAISE(ABORT, 'rate cards are immutable'); END;
```

Times are UTC ISO-8601. JSON columns hold `json.dumps(..., sort_keys=True)`.

- [ ] **Step 1: Write the failing tests**

```python
def test_add_runs_then_reupload_is_skipped(conn): ...           # second add_runs → added [], skipped [id]
def test_same_key_different_content_is_a_conflict(conn): ...    # sha differs → conflicts lists it; stored row unchanged
def test_load_runs_round_trips_stages(conn): ...                # load_runs == original Run (stages equal)
def test_excluded_run_cannot_be_loaded(conn): ...               # ValueError mentioning the id
def test_publish_versions_are_unique(tmp_path):
    # two threads, each with its own connect(path), publish 5 cards each for "m" → versions == list(range(1, 11))
def test_rate_cards_are_immutable(conn):
    publish_rate_card(...); with pytest.raises(sqlite3.IntegrityError): conn.execute("UPDATE rate_cards SET result='{}'")
def test_current_is_latest_and_old_versions_stay(conn): ...
def test_reopen_keeps_data(tmp_path): ...                       # connect twice to the same file; migrations not re-applied
```

- [ ] **Step 2: Run; expect FAIL**

- [ ] **Step 3: Implement** — `publish_rate_card` runs `BEGIN IMMEDIATE`, reads `COALESCE(MAX(version), 0) + 1` for the model, inserts, commits. `connect` sets `busy_timeout = 5000`. `RAISE(ABORT)` surfaces as `sqlite3.IntegrityError`.

- [ ] **Step 4: Run; expect PASS**

- [ ] **Step 5: Commit** — `git commit -m "pricing: SQLite store with insert-only rate cards"`

---

### Task 5: HTTP API

**Files:**
- Create: `pricing/src/llmd_pricing/api.py`
- Test: `pricing/tests/test_api.py`

**Interfaces:**
- Consumes: Tasks 1–4.
- Produces:
  - `create_app(db_path: str, write_token: str) -> FastAPI` (ValueError if `write_token` is empty)
  - `app_from_env() -> FastAPI` (reads `PRICING_DB`, `PRICING_WRITE_TOKEN`; uvicorn `--factory` target)

Endpoints (all under `/v1` except `/healthz` and `/`):

| Route | Auth | Body / query | Response |
|---|---|---|---|
| `GET /healthz` | none | | `{"ok": true}` after a `SELECT 1` |
| `POST /v1/runs` | token | multipart `file`: `*.tar.gz`/`*.tgz` → `parse_tarball`, `*.json` → `parse_stages_json` | 200 `add_runs` result; 400 on `RunParseError` |
| `GET /v1/runs` | token | `setup`, `workload`, `day` | `list_runs` |
| `GET /v1/runs/{id}` | token | | `get_run`; 404 |
| `PATCH /v1/runs/{id}` | token | `{"excluded": bool, "reason": str \| null}` | 204; 404 |
| `POST /v1/fits` | token | `{"model", "gpus", "limits": [3, 500], "shape_run_ids": [int], "prefix_run_ids": [int], "beta_correction": 1.0}` | `{"id", "w", "c", "alpha", "beta", "gamma", ...}` |
| `POST /v1/quotes` | token | `{"inputs": {Inputs fields minus w/c; `tiers` as `{"standard": [3, 500], "batch": [null, null]}`, omitted = defaults}, "weights": {"output": 4, "cached": 0.1} \| {"fit_id": int}, "run_ids": [int]}` | `rate_card` result; nothing stored |
| `POST /v1/rate-cards` | token | same as quotes | `{"model", "version", "result"}`; 422 if any requested tier has `ok: false` |
| `GET /v1/rate-cards` | open | `model` | `list_rate_cards` |
| `GET /v1/rate-cards/{model}/current` | open | | stored card; 404 |
| `GET /v1/rate-cards/{model}/{version}` | open | | stored card; 404 |

Token check: `Authorization: Bearer <token>` compared with `hmac.compare_digest`; missing or wrong → 401. `actor` for stored rows = `X-Actor` header, else `"platform"`. `PricingError`, `KeyError` and `ValueError` from `load_runs` → 422 with the message. Request bodies are Pydantic models whose fields mirror `Inputs`.

- [ ] **Step 1: Write the failing tests**

```python
@pytest.fixture
def client(tmp_path): return TestClient(create_app(str(tmp_path / "p.db"), "secret"))
H = {"Authorization": "Bearer secret"}

def test_writes_need_token(client): assert client.post("/v1/runs").status_code == 401 and client.post("/v1/quotes", json={}).status_code == 401
def test_reads_are_open(client): assert client.get("/v1/rate-cards").status_code == 200
def test_upload_quote_publish_current_round_trip(client):
    up = client.post("/v1/runs", headers=H, files={"file": ("stages.json", FIXTURE_BYTES)}).json()
    ids = up["added"]; assert len(ids) == 4
    body = {"inputs": {"model": "gemma-4-31b", "setup": "tiered"}, "weights": {"output": 4, "cached": 0.1}, "run_ids": ids}
    q = client.post("/v1/quotes", headers=H, json=body).json()
    assert q["tiers"]["standard"]["prices"]["blended"]["inr_published"] == 2.15
    body2 = {**body, "inputs": {**body["inputs"], "tiers": {"standard": [1, 100]}, "mix": {"gp-multiturn": 60, "gp-chat": 20, "agentic-replay": 20}}}
    assert client.post("/v1/quotes", headers=H, json=body2).json()["tiers"]["standard"]["prices"]["blended"]["inr_published"] == 2.06
    assert client.post("/v1/rate-cards", headers=H, json=body).json()["version"] == 1
    assert client.post("/v1/rate-cards", headers=H, json=body).json()["version"] == 2
    cur = client.get("/v1/rate-cards/gemma-4-31b/current").json()
    assert cur["version"] == 2 and client.get("/v1/rate-cards/gemma-4-31b/1").json()["version"] == 1
def test_unsafe_tarball_is_400_and_stores_nothing(client): ...
def test_quote_with_excluded_run_is_422(client): ...        # message contains the run id
def test_quote_with_run_from_other_setup_is_422(client): ...
def test_quote_with_mix_workload_missing_is_422(client): ...
def test_publish_with_failing_tier_is_422(client): ...      # tiers {"interactive": [0.5, 50]} on a run that never passes it
def test_fit_then_quote_with_fit_id(client): ...            # synthetic shape-grid runs uploaded as stages.json; quote uses fit's w
def test_app_refuses_empty_token(tmp_path): pytest.raises(ValueError, create_app, str(tmp_path / "p.db"), "")
```

- [ ] **Step 2: Run; expect FAIL**

- [ ] **Step 3: Implement `api.py`** — one `sqlite3` connection per request via a FastAPI dependency (`connect(db_path)` then close). The `fit_id` path loads the fit and uses its `w` and `c`, recording `fit_id` in the stored inputs.

- [ ] **Step 4: Run the whole suite; expect PASS** — `cd pricing && uv run pytest -v`

- [ ] **Step 5: Commit** — `git commit -m "pricing: FastAPI service for runs, fits, quotes and rate cards"`

---

### Task 6: Calculator page

**Files:**
- Create: `pricing/src/llmd_pricing/static/index.html`
- Modify: `pricing/src/llmd_pricing/api.py` (serve `GET /` → `index.html`, mount `/static`)
- Test: `pricing/tests/test_api.py` (add `test_index_served`)

**Interfaces:**
- Consumes: the Task 5 endpoints only; no pricing math in the page.

One static page in vanilla JS, laid out like the canvas (https://claude.ai/artifact/M8WhJMj6JToQmKSK1ibWLw): rate card on top, inputs, working steps, per-workload knees and recovery bars, then runs. It holds:
- a token field kept in `sessionStorage`, sent as the bearer header;
- upload (`.tar.gz` or `stages.json`) showing added / skipped / conflicts;
- a runs table filtered by setup, with an exclude toggle and reason;
- inputs prefilled with the Global Constraints defaults, a row per tier (on/off switch, TTFT p90 and TPOT p90 limit fields, blank = no limit), and run selection (default: latest run per workload for the chosen setup);
- a "Recalculate" button → `POST /v1/quotes`. Changing an input does not recompute and never reloads the page. Instead, the shown result is marked stale ("Inputs changed. Recalculate to update.") and Publish is disabled until Recalculate has run on the current inputs;
- "Publish" → `POST /v1/rate-cards`, sending the same inputs as the last Recalculate, with the version shown after publishing;
- a list of published cards per model, each opening its stored result.

Recovery outside 90–110% is shown in a warning colour. All labels say "g4-standard-48 units" and "CUD per g4-standard-48".

- [ ] **Step 1: Write the failing test** — `test_index_served`: `GET /` is 200, `text/html`, and the body contains `Recalculate`, `Publish` and `g4-standard-48`.
- [ ] **Step 2: Run; expect FAIL**
- [ ] **Step 3: Implement the page and the route**
- [ ] **Step 4: Run; expect PASS**, then a manual check: `cd pricing && PRICING_DB=/tmp/p.db PRICING_WRITE_TOKEN=dev uv run uvicorn --factory llmd_pricing.api:app_from_env --port 8080`, open http://localhost:8080, upload `tests/fixtures/tiered-20261210.json`, and Recalculate shows ₹2.93 / ₹11.70 / ₹0.30 / ₹2.15 at Standard and the same at Agent. Set Standard's TTFT limit to 1: the result shows as stale; Recalculate moves the gp-multiturn knee to 512 users and raises the prices. Change utilization to 60: the result shows as stale and Publish is disabled. Click Recalculate: the prices drop and Publish is enabled again.
- [ ] **Step 5: Commit** — `git commit -m "pricing: calculator page backed by the API"`

---

### Task 7: Container, Kubernetes manifests and README

**Files:**
- Create: `pricing/Dockerfile`, `pricing/.dockerignore`
- Create: `pricing/deploy/kustomization.yaml`, `pricing/deploy/pvc.yaml`, `pricing/deploy/deployment.yaml`, `pricing/deploy/service.yaml`
- Create: `pricing/README.md`
- Modify: `README.md` (list the three modules: `pipeline/`, `benchmarks/`, `pricing/`, one line each)

Decisions:
- Image: `python:3.12-slim`, uv copied from `ghcr.io/astral-sh/uv`, `uv sync --frozen --no-dev`, non-root user, `EXPOSE 8080`, `CMD uvicorn --factory llmd_pricing.api:app_from_env --host 0.0.0.0 --port 8080`.
- Deployment `llmd-pricing`: `replicas: 1`, `strategy: Recreate`, PVC `llmd-pricing-data` (ReadWriteOnce, 5Gi) at `/data`, env `PRICING_DB=/data/pricing.db`, `PRICING_WRITE_TOKEN` from Secret `llmd-pricing` key `write-token`, readiness and liveness on `/healthz`, `runAsNonRoot: true`, and `fsGroup` so the volume is writable.
- Service `llmd-pricing`: ClusterIP, port 80 → 8080.
- `kustomization.yaml` sets `namespace: llm-d` (the `NAMESPACE` in `pipeline/envs/example.env`) and `images:` for the tag.
- The README covers local run, tests, build and push, creating the Secret (`kubectl -n llm-d create secret generic llmd-pricing --from-literal=write-token=$(openssl rand -hex 32)`), `kubectl apply -k pricing/deploy`, the API table from Task 5, and the backup note from the spec's "Left to the builder".

- [ ] **Step 1: Write the files**
- [ ] **Step 2: Verify the image** — `docker build -t llmd-pricing:dev pricing && docker run --rm -e PRICING_WRITE_TOKEN=x -e PRICING_DB=/tmp/p.db -p 8080:8080 llmd-pricing:dev` and `curl -s localhost:8080/healthz` → `{"ok":true}`. Without `PRICING_WRITE_TOKEN` the container exits non-zero.
- [ ] **Step 3: Verify the manifests** — `kubectl kustomize pricing/deploy` renders without error, with one Deployment (replicas 1, Recreate), one PVC and one Service.
- [ ] **Step 4: Commit** — `git commit -m "pricing: container image, Kubernetes manifests and README"`
