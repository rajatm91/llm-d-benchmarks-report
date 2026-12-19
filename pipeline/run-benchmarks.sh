#!/usr/bin/env bash
# Runs the inference-perf jobs of a folder one after another against one deployment.
#
#   ./run-benchmarks.sh -e <env> <profile> <plan> <jobs dir> [--set pricing|compare] [job ...]
#   ./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-tiered-g4-384-gke.yaml tiered ../benchmarks/generic
#   ./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-g4-384-gke.yaml epp ../benchmarks/generic --set compare
#   ./run-benchmarks.sh ... shape-1024x256 gp-chat    # only these jobs
#   ./run-benchmarks.sh ... --dry-run                 # only write the filled-in job files (no cluster needed)
#   ./run-benchmarks.sh ... --status                  # where a run is: every job as done | running | pending | failed |
#                                                     # timeout | interrupted. Same arguments and settings as the run
#                                                     # (BENCH_RUN_DATE too, after midnight); from another shell, no cluster needed
#
# <plan> is a short label for the strategy (tiered, epp, direct, pd, ...): it names the results folder.
#   "direct" also sends the load to <Gateway>/direct (its Service and HTTPRoute must exist already:
#   docs/guides/08-direct-baseline.md).
#
# A folder with a suite.yaml (benchmarks/generic): token sizes come from the profile, load levels from
# BENCH_CHAT_RATE, which you measure once per deployment with the job gp-chat-sweep (docs/benchmarking.md):
#   ./run-benchmarks.sh ... gp-chat-sweep             # 1. read the knee from its report
#   BENCH_CHAT_RATE=75 ./run-benchmarks.sh ...        # 2. everything else
# Without job names the "pricing" set runs: every workload once, then the jobs that
# set the price again until each has BENCH_REPEATS runs. The deployment is reset only before the jobs
# suite.yaml lists as cold.
# A folder without one (benchmarks/manual): every *.yaml as written, a reset before each job after the first.
# It takes hours to a day: run it under tmux or nohup.
#
# Settings (shell or the env file):
#   BENCH_BUCKET            required: GCS bucket for the results (and the agentic traces)
#   INFERENCE_PERF_IMAGE    required: the inference-perf image
#   BENCH_ENDPOINT          default http://<Gateway address> (plus /direct for the plan "direct")
#   BENCH_MODEL             default the profile's model
#   BENCH_RUN_DATE          default today (YYYY-MM-DD). Reuse a date to resume: finished runs are skipped
#   BENCH_JOB_TIMEOUT       default 21600 (seconds, per job)
#   BENCH_RESET             redeploy (default: deploy.sh --delete, then deploy) | pods (delete the model-server
#                           pods, restart the EPP) | none | always (before every job)
#   BENCH_REPEATS           runs of each repeated job; default 3 for the pricing set, else 1
#   BENCH_CHAT_RATE         gp-chat req/s at the knee: the highest rate that met the latency limits in the
#                           gp-chat-sweep report. Every load level is scaled from it. Needed for all jobs but the sweep
#   BENCH_CHAT_E2E          default 6: seconds a gp-chat request takes at that rate (same report); sizes user counts
#   BENCH_WORKLOAD_CONTEXT  default the context length: sizes gp-heavy-tail and agentic-replay as for this one
#
# Results: gs://$BENCH_BUCKET/inference-perf/<model>/<plan>/<run date>/<job>/{timestamp}
#   <model> = the last part of the model name in lower case (Qwen/Qwen3.6-35B-A3B -> qwen3.6-35b-a3b).
#   The filled-in job files, logs and sizing.txt are copied to .../<run date>/_run/ (needs gcloud).
# Locally: .build/bench/<deployment>/<plan>/<run date>/ (job files, logs, summary.tsv).
# A failed or timed-out job is logged in summary.tsv and the run goes on.
set -euo pipefail

help() { sed -n '2,/^set -euo pipefail/{/^set /d;s/^# \{0,1\}//;p;}' "$0"; }
log() { printf '\033[1;34m==> %s\033[0m\n' "$*" >&2; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

[[ ${1:-} != -h && ${1:-} != --help ]] || { help; exit 0; }
ROOT=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/env.sh
source "$ROOT/lib/env.sh"
env_args "$@"; set -- ${ARGS[@]+"${ARGS[@]}"}
DRY=; STATUS=; SET=; ARGS=()
while (($#)); do
  case $1 in
    --dry-run) DRY=1 ;;
    --status)  STATUS=1 ;;
    --set)     SET=${2:?--set needs a name}; shift ;;
    --set=*)   SET=${1#*=} ;;
    *)         ARGS+=("$1") ;;
  esac
  shift
done
set -- ${ARGS[@]+"${ARGS[@]}"}
[[ $# -ge 3 ]] || { help >&2; exit 1; }
PROFILE=$(cd "$(dirname "$1")" && pwd)/$(basename "$1"); PLAN=$2
[[ $PLAN =~ ^[a-z0-9-]+$ ]] || die "the plan label must be lower-case letters, digits and '-', got '$PLAN'"
[[ -d $3 ]] || die "jobs dir not found: $3"
JOBS_DIR=$(cd "$3" && pwd); shift 3
NAMED=("$@")

cd "$ROOT"
eval "$(./deploy.sh "$PROFILE" --env)"     # NAME, NAMESPACE, MODEL, MODEL_GCS_URI, SERVICE_ACCOUNT, GATEWAY_*, MS_*, KV_*
: "${BENCH_BUCKET:?set BENCH_BUCKET (GCS bucket for the results)}"
BENCH_BUCKET=${BENCH_BUCKET#gs://}; BENCH_BUCKET=${BENCH_BUCKET%/}   # the name alone: gs://name/ is a common way to write it
: "${INFERENCE_PERF_IMAGE:?set INFERENCE_PERF_IMAGE}"
MODEL_NAME=${BENCH_MODEL:-$MODEL}
RUN_DATE=${BENCH_RUN_DATE:-$(date +%F)}
TIMEOUT=${BENCH_JOB_TIMEOUT:-21600}
RESET=${BENCH_RESET:-redeploy}
[[ $RESET =~ ^(redeploy|pods|none|always)$ ]] || die "BENCH_RESET must be redeploy, pods, none or always, got '$RESET'"
DOWNLOADER=${DOWNLOADER_IMAGE:-gcr.io/google.com/cloudsdktool/google-cloud-cli:slim}
SLUG=$(basename "$MODEL_NAME" | tr '[:upper:]' '[:lower:]')
OUT=$ROOT/.build/bench/$NAME/$PLAN/$RUN_DATE
GCS=gs://$BENCH_BUCKET/inference-perf/$SLUG/$PLAN/$RUN_DATE
SUITE=; [[ ! -f $JOBS_DIR/suite.yaml ]] || SUITE=$OUT/suite.json
mkdir -p "$OUT"

endpoint() {
  [[ -z ${BENCH_ENDPOINT:-} ]] || { echo "$BENCH_ENDPOINT"; return; }
  [[ -z $DRY ]] || { echo "http://GATEWAY-ADDRESS$([[ $PLAN != direct ]] || echo /direct)"; return; }
  local ip
  ip=$(kubectl get gateway "$GATEWAY_NAME" -n "$GATEWAY_NAMESPACE" -o jsonpath='{.status.addresses[0].value}') && [[ -n $ip ]] ||
    die "Gateway $GATEWAY_NAMESPACE/$GATEWAY_NAME has no address: set BENCH_ENDPOINT"
  echo "http://$ip$([[ $PLAN != direct ]] || echo /direct)"
}

pods_exist() { [[ -n $(kubectl get pod -n "$NAMESPACE" -l "llm-d.ai/deployment=$NAME" -o name) ]]; }

# ---- sizing inputs (folders with a suite.yaml) ----
# arg <name>: the number of --<name>=N (or "--<name>", "N") in modelserver.args
arg() { grep -oE -- "--$1(=|\",\")[0-9]+" <<<"$MS_ARGS_JSON" | grep -oE '[0-9]+$' | head -1 || true; }

# sizing: the B_* inputs of lib/bench.py, from the profile's render and the BENCH_* settings
sizing() {
  local ms=.build/$NAME/modelserver.yaml
  ./deploy.sh "$PROFILE" --dry-run >/dev/null 2>"$OUT/render.err" || { cat "$OUT/render.err" >&2; die "the profile does not render"; }
  ! grep -q 'llm-d.ai/role: *prefill' "$ms" ||
    die "$NAME is a P/D or wide-EP deployment: its prefix-group sizes need per-pool sizing, which this version does not have (docs/benchmarking.md)"
  export B_CTX B_PODS B_KV_TOKENS=$KV_GPU_TOKENS B_KV_BYTES=$KV_BYTES_PER_TOKEN B_CPU_BYTES \
         B_WORKLOAD_CTX=${BENCH_WORKLOAD_CONTEXT:-} B_CHAT_RATE=${BENCH_CHAT_RATE:-} B_CHAT_E2E=${BENCH_CHAT_E2E:-}
  B_CTX=$(arg max-model-len)
  B_PODS=${MS_REPLICAS:-$(yq -N 'select(.kind == "Deployment") | .spec.replicas' "$ms" | head -1)}
  B_CPU_BYTES=$(grep -oE 'cpu_bytes_to_use[^0-9$]*(\$\{[A-Za-z_][A-Za-z0-9_]*:-)?[0-9]+' "$ms" | grep -oE '[0-9]+$' | sort -n | tail -1 || true)
  echo "context $B_CTX, $B_PODS pods, $B_KV_TOKENS GPU KV tokens, CPU tier ${B_CPU_BYTES:-0} bytes, gp-chat rate ${B_CHAT_RATE:-not set} req/s, ${B_CHAT_E2E:-6} s per request" > "$OUT/sizing.txt"
  log "sizing: $(cat "$OUT/sizing.txt")"
}

# ---- run list: "job <tab> template <tab> repeat <tab> cold <tab> vars" ----
RUNS=()
if [[ -n $SUITE ]]; then
  sizing
  yq -o=json "$JOBS_DIR/suite.yaml" > "$SUITE"
  SET=${SET:-pricing}
  REPEATS=${BENCH_REPEATS:-$([[ $SET == pricing && ${#NAMED[@]} == 0 ]] && echo 3 || echo 1)}
  files=$(cd "$JOBS_DIR" && ls ./*.yaml | sed -E 's|^\./||; s|\.yaml$||' | grep -vx suite | tr '\n' ' ')
  plan=$(python3 lib/bench.py plan --suite "$SUITE" --files "$files" --set "$SET" --repeats "$REPEATS" \
           ${NAMED[@]+"${NAMED[@]}"}) || exit 1
  while IFS= read -r l; do [[ -z $l ]] || RUNS+=("$l"); done <<<"$plan"
else
  [[ -z $SET ]] || die "--set needs a suite.yaml in $JOBS_DIR"
  if ((${#NAMED[@]})); then
    for j in "${NAMED[@]}"; do j=${j%.yaml}; [[ -f $JOBS_DIR/$j.yaml ]] || die "no $JOBS_DIR/$j.yaml"; RUNS+=("$j"$'\t'"$j"$'\t1\t1\t{}'); done
  else
    seen=" "
    for pat in gp-chat-sweep 'gp-*' 'agentic-*' 'voicebot-*' '*'; do
      for f in "$JOBS_DIR"/$pat.yaml; do
        [[ -f $f ]] || continue
        j=$(basename "$f" .yaml)
        [[ $seen == *" $j "* ]] || { RUNS+=("$j"$'\t'"$j"$'\t1\t1\t{}'); seen+="$j "; }
      done
    done
  fi
fi
((${#RUNS[@]})) || die "nothing to run in $JOBS_DIR"

# render <job> <template> <repeat> <vars>: rules, then every <...> -> $OUT/<job>.r<repeat>.yaml
render() {
  local j=$1 out=$OUT/$1.r$3.yaml left
  { if [[ -n $SUITE ]]; then python3 lib/bench.py render --job "$2.yaml" --vars "$4" < "$JOBS_DIR/$2.yaml"
    else cat "$JOBS_DIR/$2.yaml"; fi; } > "$out.tmp" || die "$j: could not fill in $JOBS_DIR/$2.yaml"
  sed -E \
    -e "s|<http://GATEWAY_IP>|$ENDPOINT|; s|<JOB>|$j|g" \
    -e "s|^([[:space:]]*(static_)?model_name:[[:space:]]*)[^[:space:]]+|\1$MODEL_NAME|" \
    -e "s|gs://[^[:space:]]+([[:space:]]+/data/tokenizer)|$MODEL_GCS_URI\1|" \
    -e "s|^([[:space:]]*path:[[:space:]]*)<folder>/.*\{timestamp\}.*|\1inference-perf/$SLUG/$PLAN/$RUN_DATE/$j/{timestamp}|" \
    -e "s|^([[:space:]]*serviceAccountName:[[:space:]]*)[^[:space:]]+|\1$SERVICE_ACCOUNT|" \
    -e "s|<bucket>|$BENCH_BUCKET|g; s|<namespace>|$NAMESPACE|g; s|<deployment-name>|$NAME|g" \
    -e "s|<DOWNLOADER_IMAGE>|$DOWNLOADER|; s|<INFERENCE_PERF_IMAGE>|$INFERENCE_PERF_IMAGE|" "$out.tmp" > "$out"
  rm -f "$out.tmp"
  # anything still to fill in, outside comments?
  left=$(sed -E 's/(^|[[:space:]])#.*//' "$out" | grep -nE '<[A-Za-z_:/.-]+>|\$\{\{' || true)
  [[ -z $left ]] || die "$j: placeholders left in $out: $left"
  grep -q "inference-perf/$SLUG/$PLAN/$RUN_DATE/$j/{timestamp}" "$out" || die "$j: no '<folder>/...{timestamp}' storage path to fill in"
}

reset() {
  if [[ $RESET == pods ]]; then
    log "reset: restart the pods of $NAME"
    kubectl delete pod -n "$NAMESPACE" -l "llm-d.ai/deployment=$NAME" --wait >&2
    kubectl rollout restart "deployment/$NAME-epp" -n "$NAMESPACE" >&2 || log "WARNING: no deployment/$NAME-epp to restart: the router keeps its prefix index"
    until pods_exist; do sleep 5; done
    kubectl wait pod -n "$NAMESPACE" -l "llm-d.ai/deployment=$NAME" --for=condition=Ready --timeout="${WAIT_TIMEOUT:-60m}" >&2
    kubectl rollout status "deployment/$NAME-epp" -n "$NAMESPACE" --timeout=10m >&2 || true
  else
    log "reset: redeploy $NAME"
    ./deploy.sh "$PROFILE" --delete
    kubectl wait pod -n "$NAMESPACE" -l "llm-d.ai/deployment=$NAME" --for=delete --timeout=15m
    ./deploy.sh "$PROFILE"
  fi
}

# run_job <job> <rendered file> <log>: apply, wait for Complete or Failed, save the log. Prints done | failed | timeout
run_job() {
  local j=$1 t0=$SECONDS st=
  kubectl delete job "$j" -n "$NAMESPACE" --ignore-not-found --wait >&2
  kubectl apply -n "$NAMESPACE" -f "$2" >&2 || { echo failed; return; }   # no errexit inside $(run_job): without this, a refused job is polled until the timeout
  while :; do
    st=$(kubectl get job "$j" -n "$NAMESPACE" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}' 2>&1) ||
      { [[ $st != *NotFound* ]] || { st=gone; break; }; st=; }    # deleted under us (a second run of this script?): do not poll until the timeout
    case " $st " in *" Complete "*) st=done; break ;; *" Failed "*) st=failed; break ;; esac
    ((SECONDS - t0 < TIMEOUT)) || { st=timeout; break; }
    sleep 30
  done
  kubectl logs -n "$NAMESPACE" "job/$j" --all-containers > "$3" 2>&1 || true
  kubectl delete job "$j" -n "$NAMESPACE" --ignore-not-found --wait=false >&2
  echo "$st"
}

# record <file>...: what a run was measured with, next to its results
NO_GCLOUD=
record() {
  [[ -z $NO_GCLOUD ]] || return 0
  command -v gcloud >/dev/null || { NO_GCLOUD=1; log "WARNING: no gcloud here: job files and logs stay in $OUT only"; return 0; }
  # bounded, and tried once: a host that cannot reach GCS would otherwise hang here after every job
  local t; t=$(command -v timeout || true)
  ${t:+$t 120} gcloud storage cp "$@" "$GCS/_run/" >/dev/null 2>&1 </dev/null ||
    { NO_GCLOUD=1; log "WARNING: could not copy $(basename "$1") to $GCS/_run/ from this host: job files and logs stay in $OUT only"; }
}

# status <job> <repeat>: one line of --status, from the .done files, summary.tsv and the "running" file of the run loop
status() {
  local j=$1 rep=r$2 at= st= took= cj= cr= pid= since=
  IFS=$'\t' read -r at _ _ st took < <(awk -F'\t' -v j="$j" -v r="$rep" '$2 == j && $3 == r' "$OUT/summary.tsv" 2>/dev/null | tail -1) || true
  [[ ! -f $OUT/running ]] || IFS=$'\t' read -r cj cr pid since < "$OUT/running" || true
  if [[ -f $OUT/$j.$rep.done ]]; then st=done
  elif [[ $cj == "$j" && $cr == "$rep" ]]; then
    took=; at=$since; kill -0 "$pid" 2>/dev/null && st=running || st=interrupted    # the script that wrote it is gone
  elif [[ $st == done ]]; then st=; took=; at=                                      # its .done was deleted to run it again
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$j" "$rep" "${st:-pending}" "${took:--}" "${at:--}"
}
if [[ -n $STATUS ]]; then
  s=$(for r in "${RUNS[@]}"; do IFS=$'\t' read -r j tpl rep cold vars <<<"$r"; status "$j" "$rep"; done)
  { printf 'JOB\tRUN\tSTATE\tTOOK\tAT\n'; echo "$s"; } | column -t
  log "$OUT: $(cut -f3 <<<"$s" | sort | uniq -c | awk '{ printf "%s%s %s", (NR > 1 ? ", " : ""), $1, $2 }') of ${#RUNS[@]} runs"
  exit 0
fi

ENDPOINT=$(endpoint)
log "$NAME ($PLAN), model $MODEL_NAME, endpoint $ENDPOINT, ${#RUNS[@]} runs${SUITE:+ (set $SET${NAMED[*]:+, named jobs only})}, reset $RESET"
log "results: $GCS/<job>/; logs: $OUT"
if [[ -n $DRY ]]; then
  for r in "${RUNS[@]}"; do
    IFS=$'\t' read -r j tpl rep cold vars <<<"$r"
    render "$j" "$tpl" "$rep" "$vars"
    printf '%s\tr%s\t%s\n' "$j" "$rep" "$([[ $cold == 1 ]] && echo reset || echo -)"
  done > "$OUT/plan.tsv"
  column -t "$OUT/plan.tsv" >&2
  log "dry run: ${#RUNS[@]} job files written to $OUT"; exit 0
fi

FRESH=; pods_exist || { ./deploy.sh "$PROFILE"; FRESH=1; }
[[ -n $SUITE ]] || FRESH=1                # no suite.yaml: the first job runs on the deployment as it is
bad=0
for r in "${RUNS[@]}"; do
  IFS=$'\t' read -r j tpl rep cold vars <<<"$r"
  [[ ! -f $OUT/$j.r$rep.done ]] || { log "$j (run $rep): already done on $RUN_DATE, skipped"; continue; }
  printf '%s\tr%s\t%s\t%s\n' "$j" "$rep" "$$" "$(date +%FT%T)" > "$OUT/running"     # for --status; left behind if the script dies
  if [[ -z $FRESH && $RESET != none && ( $cold == 1 || $RESET == always ) ]]; then reset; fi
  ENDPOINT=$(endpoint)                    # the Gateway keeps its address, but read it again to be sure
  render "$j" "$tpl" "$rep" "$vars"
  log "$j (run $rep): started"
  t0=$SECONDS; st=$(run_job "$j" "$OUT/$j.r$rep.yaml" "$OUT/$j.r$rep.log"); FRESH=
  printf '%s\t%s\t%s\t%s\t%ss\n' "$(date +%FT%T)" "$j" "r$rep" "$st" "$((SECONDS - t0))" >> "$OUT/summary.tsv"
  [[ $st == done ]] && touch "$OUT/$j.r$rep.done" || bad=$((bad + 1))
  record "$OUT/$j.r$rep.yaml" "$OUT/$j.r$rep.log" $([[ -z $SUITE ]] || echo "$OUT/sizing.txt")
  log "$j (run $rep): $st after $((SECONDS - t0))s (log: $OUT/$j.r$rep.log)"
done
rm -f "$OUT/running"
log "finished: $OUT/summary.tsv"
column -t "$OUT/summary.tsv" >&2
((bad == 0)) || die "$bad run(s) did not finish; rerun with BENCH_RUN_DATE=$RUN_DATE to retry only those"
