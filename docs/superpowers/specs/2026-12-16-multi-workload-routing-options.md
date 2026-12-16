# Serving several workloads of one model behind one endpoint: strategy options

Date: 2026-12-16
Status: options, no decision yet

## Problem

One model, several deployments with different serving configs (for example a
voice-bot config tuned for low latency and a standard config tuned for
throughput). Clients should call a single endpoint and model name, and a
request header should decide which deployment serves the request.

## Sources

Facts below were read from `llm-d/llm-d` docs and `llm-d/llm-d-router` source
on `main` on 2026-12-16. The two plugin source files used here
(`header_profile_handler.go`, `bylabel/selector.go`) exist in tags `v0.11.0`
through `v1.1.0`; parameters were read on `main`, not per tag. Nothing in this
document has been applied to a cluster.

## Option A: split at the gateway (two pools, two EPPs)

- Each deployment gets its own `InferencePool` (scoped with
  `modelServers.matchLabels`) and its own EPP running a single default
  scheduling profile.
- One Gateway and one `HTTPRoute` with header-match rules; each rule's
  `backendRef` points at a different `InferencePool`.
- The gateway does the dispatch. An EPP can be bound to only one
  `InferencePool`.

Pros:

- Matches the intent of `InferencePool`: pods that share compute and server
  config.
- Each workload has its own saturation signal, scorers, autoscaling and
  metrics.
- Full isolation: overload in one workload cannot queue or slow the other.
- Each EPP keeps the default `single-profile-handler`; no profile-selection
  plugin to configure.
- The gateway can derive the routing header from caller identity, so clients
  need not be trusted to choose their own workload.

Cons:

- Routing rules live on the gateway, which this project wants to avoid.
- Two EPPs and two pools to deploy, configure and monitor.
- Priority cannot cross pools, so one workload can never preempt the other.
- Idle capacity in one pool cannot absorb a burst in the other.

Fits when: workloads have dedicated GPUs and should scale and be observed
independently.

## Option B: split in the EPP (one pool, one EPP, header-selected profiles)

- Both deployments join one `InferencePool`, with different pod labels (for
  example `workload: voice`, `workload: standard`).
- The gateway is plain: one `HTTPRoute`, one `backendRef`, no header matches
  and no policies.
- The EPP config defines one scheduling profile per workload. Each profile
  starts with a `label-selector-filter` for its pods, followed by its own
  scorers. `header-profile-handler` picks the profile from a request header.

Pros:

- No controls on the gateway: one `HTTPRoute`, one `backendRef`.
- One EPP and one pool to run.
- Each profile still has its own scorers and weights.
- Adding a workload is a config change: a pod label, a filter and a profile.
- Existing plugins work with custom profile names (see Plugin compatibility).

Cons:

- Callers choose their own profile; nothing verifies the header (see Risks).
- An unknown header value returns 429 instead of 400, which reads as overload
  to the client.
- `defaultProfile` must be set; the built-in default `decode` does not exist
  in this layout.
- One pool holds pods with different serving configs, which is outside the
  stated intent of `InferencePool`.
- Autoscaling and metrics are per pool, so per-workload views need label-based
  breakdowns.
- No queueing or priority between workloads without flow control (Option C).
- Both workloads depend on the same EPP deployment, so an EPP fault or bad
  config change affects both.

Fits when: no controls are wanted on the gateway, callers are trusted, and
workloads do not need to preempt each other.

### Verified plugin parameters

`header-profile-handler`

| Parameter | Default | Meaning |
| --- | --- | --- |
| `headerName` | `x-llm-d-epp-profile` | Header whose value names the profile. The header name is case-insensitive. |
| `defaultProfile` | `decode` | Profile used when the header is missing or blank. |
| `prefillProfile`, `prefillProfileName`, `reportPrefillRank` | empty / `false` | Disaggregation only; leave unset. |

- The header value must equal `schedulingProfiles[].name` exactly
  (case-sensitive).
- An unknown header value runs no profile and the client receives 429, not 400.
- `defaultProfile` must be set to a profile that exists. The default `decode`
  would not exist in this layout, and headerless calls such as `GET /models`
  rely on it.

`label-selector-filter` takes a standard Kubernetes `metav1.LabelSelector`:
`matchLabels` (all pairs must match) and `matchExpressions` (`key`,
`operator` of `In`, `NotIn`, `Exists`, `DoesNotExist`, and `values`).

### Config sketch

```yaml
apiVersion: llm-d.ai/v1
kind: EndpointPickerConfig
plugins:
- type: header-profile-handler
  parameters:
    defaultProfile: standard
- name: voice-pods
  type: label-selector-filter
  parameters:
    matchLabels:
      workload: voice
- name: standard-pods
  type: label-selector-filter
  parameters:
    matchLabels:
      workload: standard
schedulingProfiles:
- name: voice
  plugins:
  - pluginRef: voice-pods
  # voice scorers here
- name: standard
  plugins:
  - pluginRef: standard-pods
  # standard scorers here
```

## Option C: Option B plus flow control (priority and fairness in the EPP)

Flow control is a queueing layer inside the EPP that runs before scheduling.
It is off by default and enabled with the `flowControl` feature gate.

How it works:

1. Each request gets a `FlowKey` of `(FairnessID, Priority)`. `FairnessID`
   comes from the `x-llm-d-inference-fairness-id` header (default
   `default-flow`). `Priority` comes from the `InferenceObjective` named by the
   `x-llm-d-inference-objective` header.
2. Each `FlowKey` has its own in-memory queue. Queues with the same priority
   form a priority band.
3. A saturation detector watches the pool. While the pool is saturated,
   requests stay queued.
4. Dispatch chooses in three tiers: highest priority band first (strict, not
   pluggable), then a flow within the band (fairness policy), then a request
   within the flow (ordering policy).
5. `maxRequests` and `maxBytes` apply globally and per band; exceeding them
   returns 429. `defaultRequestTTL` expires requests that wait too long.

Client headers in this option:

| Header | Selects |
| --- | --- |
| `x-llm-d-epp-profile` | scheduling profile, so which deployment |
| `x-llm-d-inference-objective` | `InferenceObjective`, so the priority band |
| `x-llm-d-inference-fairness-id` | the queue within the band |

Extra objects: one `InferenceObjective` per workload with `poolRefs` to the
pool, for example `voice` at `priority: 100` and `standard` at `priority: 0`.
Negative priority marks requests as sheddable.

```yaml
featureGates:
- flowControl
plugins:
- type: round-robin-fairness-policy
- type: fcfs-ordering-policy
- type: concurrency-detector
  parameters:
    maxConcurrency: 15
    concurrencyMode: requests
flowControl:
  saturationDetector:
    pluginRef: concurrency-detector
  priorityBands:
  - priority: 100
    maxRequests: 500
    fairnessPolicyRef: round-robin-fairness-policy
  - priority: 0
    maxRequests: 200
    fairnessPolicyRef: round-robin-fairness-policy
```

### Saturation is pool-wide

With flow control on, both detectors compute one figure for the whole pool:

- `concurrency-detector`: aggregate in-flight load divided by aggregate pool
  capacity.
- `utilization-detector`: average of per-endpoint scores.

Flow control dispatches while that figure is below 1. With workloads pinned to
separate pods, idle voice pods can hide full standard pods, and full standard
pods raise the figure for voice. The detectors' scheduling-filter role is per
endpoint and still protects each pod; with the default `failOpen: true` it
returns all candidates when every one is over its limit.
`concurrency-detector` supports `endpointOverrides` matched on pod labels, so
voice and standard pods can have different `maxConcurrency`.

### Pros and cons

Pros:

- Everything in Option B, with the gateway still plain.
- Requests queue under saturation instead of piling onto model servers.
- Strict priority between bands: higher-priority requests dispatch first.
- Per-tenant fairness within a band, keyed on the fairness ID.
- Bounded queues with 429 shedding and a request TTL.
- `endpointOverrides` gives each workload's pods their own capacity limit.

Cons:

- Everything in Option B.
- Saturation is pool-wide, so one workload's load distorts the signal for the
  other (above).
- Three caller-set headers instead of one; a caller can claim the
  high-priority objective.
- More to tune: band limits, detector thresholds, fairness and ordering
  policies.
- `flowControl` is a feature gate, listed in the API reference as
  experimental.
- `concurrency-detector` does not observe engine telemetry such as KV cache
  pressure; `utilization-detector` reacts only after scraped metrics show
  load.
- Queues are in memory in the EPP.

Fits when: workloads share GPUs and one must be served ahead of the other.
With dedicated pods per workload it adds per-tenant fairness and 429
shedding, but little cross-workload benefit.

## Plugin compatibility with Options B and C

- Scorers, filters and pickers work per profile and see only the pods that
  pass that profile's label filter.
- Data producers and request-handling plugins (prefix cache, in-flight load,
  predicted latency, session affinity, header stamp) read the profile that ran
  through `PrimaryProfileName`, which `header-profile-handler` sets to the
  selected profile. Custom profile names are fine.
- Flow control policies run before scheduling and are unaware of profiles.
- Only one profile handler is allowed, so `disagg-profile-handler` and
  `single-profile-handler` cannot be combined with `header-profile-handler`.
- Prefill-aware behaviour stays inert without a prefill profile.

## Comparison

| | A: gateway split | B: EPP profiles | C: B + flow control |
| --- | --- | --- | --- |
| Routing decision | `HTTPRoute` header match | EPP profile handler | EPP profile handler |
| Controls on gateway | yes | none | none |
| Pools / EPPs | 2 / 2 | 1 / 1 | 1 / 1 |
| Saturation signal | per workload | n/a | pool-wide |
| Cross-workload priority | no | no | yes |
| Autoscaling and metrics | per pool | shared pool | shared pool |

## Risks

- In Options B and C every control header is set by the caller. With nothing
  on the gateway to stamp or strip them, any client can claim the voice profile
  or the high-priority objective. This is acceptable only when all callers are
  trusted internal services.
- The pool-wide saturation signal in Option C (above).

## Open items

- Whether one stateful plugin instance referenced by both profiles (for
  example a prefix-cache scorer) behaves correctly, or needs one named
  instance per profile.
- Behaviour on the specific llm-d release to be deployed; parameters were read
  on `main`.
- None of the configs have been applied or load-tested.
