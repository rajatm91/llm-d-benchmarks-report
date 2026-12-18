#!/usr/bin/env bash
# Runs the inference-perf jobs of a folder one after another against one deployment.
#
#   ./run-benchmarks.sh -e <env> <profile> <plan> <jobs dir> [--set pricing|compare] [job ...]
#   ./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-tiered-g4-384-gke.yaml tiered ../benchmarks/generic
#   ./run-benchmarks.sh -e dev profiles/qwen3.6-35b-a3b-g4-384-gke.yaml epp ../benchmarks/generic --set compare
#   ./run-benchmarks.sh ... shape-1024x256 gp-chat    # only these jobs
#   ./run-benchmarks.sh ... --dry-run                 # only write the filled-in job files (no cluster needed)
#   ./run-benchmarks.sh ... --recalc                  # rebuild the capacity file after a profile change
#
# <plan> is a short label for the strategy (tiered, epp, direct, pd, ...): it names the results folder.
#   "direct" also sends the load to <Gateway>/direct (its Service and HTTPRoute must exist already:
#   docs/guides/08-direct-baseline.md).
#
# A folder with a suite.yaml (benchmarks/generic): sizes are worked out from the profile, see
# docs/benchmarking.md. Without job names the "pricing" set runs: every workload once, then the jobs that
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
#   BENCH_TPOT              decode seconds per token at saturation; default: measured once on the deployment
#   BENCH_TPOT_FACTOR       default 1.8: idle-to-saturation ratio applied to the measured value
#   BENCH_RATE_SCALE        default 1: multiplies every computed rate and user count (a knee outside the stages)
#   BENCH_WORKLOAD_CONTEXT  default the context length: sizes gp-heavy-tail and agentic-replay as for this one
#   BENCH_CAPACITY_FILE     default .build/bench/<deployment>/capacity.json. Give the pricing deployment's file
#                           to run another strategy on exactly the same stages (a comparison)
#
# Results: gs://$BENCH_BUCKET/inference-perf/<model>/<plan>/<run date>/<job>/{timestamp}
#   <model> = the last part of the model name in lower case (Qwen/Qwen3.6-35B-A3B -> qwen3.6-35b-a3b).
#   The filled-in job files, logs and capacity.json are copied to .../<run date>/_run/ (needs gcloud).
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
DRY=; RECALC=; SET=; ARGS=()
while (($#)); do
  case $1 in
    --dry-run) DRY=1 ;;
    --recalc)  RECALC=--recalc ;;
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
CAP=${BENCH_CAPACITY_FILE:-$ROOT/.build/bench/$NAME/capacity.json}
SUITE=; [[ ! -f $JOBS_DIR/suite.yaml ]] || SUITE=$OUT/suite.json
mkdir -p "$OUT"
export B_RATE_SCALE=${BENCH_RATE_SCALE:-1}
SFX=; [[ $B_RATE_SCALE == 1 ]] || SFX=-x$B_RATE_SCALE     # in file names and done markers: a rerun at another scale is not "already done"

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

# measure_tpot: decode seconds per token at low load, from the time 201 tokens take over 1 token (medians of 3)
measure_tpot() {
  local out t
  log "measuring decode speed on $ENDPOINT (set BENCH_TPOT to skip this)"
  out=$(kubectl run "tpot-$NAME" --rm -i --restart=Never -n "$NAMESPACE" --image="$SMOKE_IMAGE" --command -- sh -c "
    for n in 1 201 1 201 1 201; do
      curl -fsS -o /dev/null -m 300 -w \"tpot \$n %{time_total}\n\" '$ENDPOINT/v1/completions' -H 'Content-Type: application/json' \
        -d '{\"model\":\"$MODEL_NAME\",\"prompt\":\"Write a long story about a river.\",\"max_tokens\":'\$n',\"ignore_eos\":true}'
    done") || die "the decode-speed probe failed: set BENCH_TPOT yourself (seconds per output token at saturation)"
  t=$(tpot_from_probe <<<"$out")
  awk -v t="$t" 'BEGIN { exit !(t >= 0.002 && t <= 1) }' || die "the decode-speed probe gave '$t' s/token, outside 0.002 to 1 (probe output: $out): set BENCH_TPOT yourself"
  B_TPOT=$(awk -v t="$t" -v f="${BENCH_TPOT_FACTOR:-1.8}" 'BEGIN { printf "%.5f", t * f }')
  B_TPOT_SOURCE="probe t=$t x ${BENCH_TPOT_FACTOR:-1.8}"
  log "decode: $t s/token idle, $B_TPOT at saturation"
}
# "tpot <max_tokens> <seconds>" lines -> (median of 201 - median of 1) / 200
tpot_from_probe() {
  grep '^tpot ' | sort -k2,2n -k3,3n | awk '{ n[$2]++; v[$2, n[$2]] = $3 }
    END { a = v[1, int((n[1] + 1) / 2)]; b = v[201, int((n[201] + 1) / 2)]; printf "%.5f", (b - a) / 200 }'
}

capacity() {
  local ms=.build/$NAME/modelserver.yaml router=.build/$NAME/router.yaml rc=0
  ./deploy.sh "$PROFILE" --dry-run >/dev/null 2>"$OUT/render.err" || { cat "$OUT/render.err" >&2; die "the profile does not render"; }
  ! grep -q 'llm-d.ai/role: *prefill' "$ms" ||
    die "$NAME is a P/D or wide-EP deployment: its limits need per-pool sizing, which this version does not have (docs/benchmarking.md)"
  if [[ -n ${BENCH_CAPACITY_FILE:-} ]]; then      # another deployment's stages, as they are: both arms get the same load
    [[ -f $CAP ]] || die "BENCH_CAPACITY_FILE=$CAP not found: run the deployment it belongs to first"
    log "capacity: $CAP (given with BENCH_CAPACITY_FILE; this profile's own limits are not used)"; return
  fi
  # a dry run never writes the shared capacity file: a guessed BENCH_TPOT must not size the real runs
  if [[ -n $DRY && ( ! -f $CAP || -n $RECALC ) ]]; then CAP=$OUT/capacity.dry-run.json; RECALC=--recalc; fi
  export B_CTX B_PODS B_KV_TOKENS=$KV_GPU_TOKENS B_KV_BYTES=$KV_BYTES_PER_TOKEN B_CPU_BYTES B_MAX_SEQS B_PREFILL_TPS \
         B_WORKLOAD_CTX=${BENCH_WORKLOAD_CONTEXT:-} B_TPOT=${BENCH_TPOT:-} B_TPOT_SOURCE=BENCH_TPOT
  B_CTX=$(arg max-model-len); B_MAX_SEQS=$(arg max-num-seqs)
  B_PODS=${MS_REPLICAS:-$(yq -N 'select(.kind == "Deployment") | .spec.replicas' "$ms" | head -1)}
  B_CPU_BYTES=$(grep -oE 'cpu_bytes_to_use[^0-9$]*(\$\{[A-Za-z_][A-Za-z0-9_]*:-)?[0-9]+' "$ms" | grep -oE '[0-9]+$' | sort -n | tail -1 || true)
  B_PREFILL_TPS=$(grep -oE 'peakPrefillThroughput: *[0-9]+' "$router" | grep -oE '[0-9]+$' | head -1 || true)
  python3 lib/bench.py capacity --out "$CAP" $RECALC || rc=$?
  if ((rc == 3)); then
    [[ -z $DRY ]] || die "BENCH_TPOT is not set and there is no capacity file for $NAME yet: a dry run cannot measure decode speed. Set BENCH_TPOT (seconds per output token at saturation, e.g. 0.02)"
    pods_exist || { ./deploy.sh "$PROFILE"; FRESH=1; }
    ENDPOINT=$(endpoint); measure_tpot
    python3 lib/bench.py capacity --out "$CAP" $RECALC || die "could not build $CAP"
  elif ((rc)); then exit 1; fi
  log "capacity: $CAP ($(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); i=d["inputs"]; print("context %s, %s pods, %s GPU KV tokens, %s CPU-tier tokens, prefill %s tok/s, tpot %s" % (i["ctx"], i["pods"], i["kv_tokens"], d["derived"]["cpu_tokens"], i["prefill_tps"], d["tpot"]))' "$CAP"))"
}

# ---- run list: "job <tab> template <tab> repeat <tab> cold <tab> vars" ----
FRESH=; RUNS=()
if [[ -n $SUITE ]]; then
  capacity
  yq -o=json "$JOBS_DIR/suite.yaml" > "$SUITE"
  SET=${SET:-pricing}
  REPEATS=${BENCH_REPEATS:-$([[ $SET == pricing && ${#NAMED[@]} == 0 ]] && echo 3 || echo 1)}
  files=$(cd "$JOBS_DIR" && ls ./*.yaml | sed -E 's|^\./||; s|\.yaml$||' | grep -vx suite | tr '\n' ' ')
  plan=$(python3 lib/bench.py plan --capacity "$CAP" --suite "$SUITE" --files "$files" --set "$SET" --repeats "$REPEATS" \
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
  local j=$1 out=$OUT/$1.r$3$SFX.yaml left
  { if [[ -n $SUITE ]]; then python3 lib/bench.py render --capacity "$CAP" --job "$2.yaml" --repeat "$3" --vars "$4" < "$JOBS_DIR/$2.yaml"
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
    st=$(kubectl get job "$j" -n "$NAMESPACE" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}' 2>/dev/null || true)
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
  gcloud storage cp "$@" "$GCS/_run/" >/dev/null 2>&1 || log "WARNING: could not copy $(basename "$1") to $GCS/_run/"
}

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

pods_exist || { ./deploy.sh "$PROFILE"; FRESH=1; }
[[ -n $SUITE ]] || FRESH=1                # no suite.yaml: the first job runs on the deployment as it is
bad=0
for r in "${RUNS[@]}"; do
  IFS=$'\t' read -r j tpl rep cold vars <<<"$r"
  [[ ! -f $OUT/$j.r$rep$SFX.done ]] || { log "$j (run $rep): already done on $RUN_DATE, skipped"; continue; }
  if [[ -z $FRESH && $RESET != none && ( $cold == 1 || $RESET == always ) ]]; then reset; fi
  ENDPOINT=$(endpoint)                    # the Gateway keeps its address, but read it again to be sure
  render "$j" "$tpl" "$rep" "$vars"
  log "$j (run $rep): started"
  t0=$SECONDS; st=$(run_job "$j" "$OUT/$j.r$rep$SFX.yaml" "$OUT/$j.r$rep$SFX.log"); FRESH=
  printf '%s\t%s\t%s\t%s\t%ss\n' "$(date +%FT%T)" "$j" "r$rep$SFX" "$st" "$((SECONDS - t0))" >> "$OUT/summary.tsv"
  [[ $st == done ]] && touch "$OUT/$j.r$rep$SFX.done" || bad=$((bad + 1))
  record "$OUT/$j.r$rep$SFX.yaml" "$OUT/$j.r$rep$SFX.log" $([[ -z $SUITE ]] || echo "$CAP")
  log "$j (run $rep): $st after $((SECONDS - t0))s (log: $OUT/$j.r$rep$SFX.log)"
done
log "finished: $OUT/summary.tsv"
column -t "$OUT/summary.tsv" >&2
((bad == 0)) || die "$bad run(s) did not finish; rerun with BENCH_RUN_DATE=$RUN_DATE to retry only those"
