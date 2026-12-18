# Generic workloads

One copy of each inference-perf (v0.7.1) workload, for any model deployed from `pipeline/profiles/`.
Sizes are rules (`${{ ... }}`), filled in per deployment by `pipeline/run-benchmarks.sh` from the profile:
context length, KV cache, CPU tier and pods, and the load levels from one measured rate (`BENCH_CHAT_RATE`). A new model needs a profile and nothing here.

```bash
cd pipeline
./run-benchmarks.sh -e <env> profiles/<name>.yaml <plan> ../benchmarks/generic            # pricing run
./run-benchmarks.sh -e <env> profiles/<name>.yaml <plan> ../benchmarks/generic --set compare
./run-benchmarks.sh -e <env> profiles/<name>.yaml <plan> ../benchmarks/generic --dry-run  # see the numbers
```

Strategy, settings and what to check in a result: `pipeline/docs/benchmarking.md`.

| File | What it is |
| --- | --- |
| `gp-chat`, `gp-heavy-tail`, `gp-multiturn`, `gp-shared-prefix`, `agentic-replay`, `voicebot-replay` | The six workloads |
| `prefix-hit-*` | Five runs that give the cached-input weight `c` |
| `shape.yaml` | Template for every cell of the shape grid, which gives the output-token weight `w` |
| `gp-chat-sweep` | Run first, once per deployment: an inference-perf sweep that gives `BENCH_CHAT_RATE` |
| `suite.yaml` | The shape grid, the job sets (`pricing`, `compare`), which jobs need a cold cache, which are repeated |

`../manual/` holds the earlier hand-written Gemma 4 files and their test plan.
