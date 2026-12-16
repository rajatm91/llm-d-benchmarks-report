# Serving several workloads of one model behind one endpoint: strategy options

Date: 2026-12-16
Status: options, no decision yet
Gateway: agentgateway v1.8.0

## Problem

One model, several deployments with different serving configs (for example a
voice-bot config and a standard config). Clients call a single endpoint and
model name, and a request header decides which deployment serves the request.
The project prefers no controls on the gateway.

## How to read this document

- Every factual claim carries an evidence tag such as [R3]. The tag points to
  a file and line range in the Evidence section.
- Lines marked **Derived** are reasoning from the cited evidence, not
  statements found in a source.
- Lines marked **Not verified** have no source yet.
- Everything was read from source and documentation. Nothing here has been
  applied to a cluster or load-tested.

## agentgateway facts

- llm-d documents agentgateway as an inference gateway, and calls its recipe
  "the preferred self-installed inference gateway recipe in llm-d" [L1].
- The agentgateway controller needs inference extension support switched on:
  Helm value `inferenceExtension.enabled`, default `false` [A1]. The llm-d
  guide installs with `--set inferenceExtension.enabled=true` [L1].
- The llm-d gateway recipe is a `Gateway` with
  `gatewayClassName: agentgateway` [L2].
- agentgateway translates an `InferencePool` into an `inferenceRouting`
  backend policy that carries the pool's endpoint picker and failure mode
  [A2].
- The data plane calls the endpoint picker over ext_proc for that policy
  [A3]. Request headers are sent to the ext_proc service by default [A4], so
  the EPP receives the client's routing headers.
- agentgateway translates `HTTPRoute` header matches of type `Exact` and
  `RegularExpression` [A5].
- llm-d's three-EPP guide dispatches on a header with one `HTTPRoute` whose
  rules point at different `InferencePool`s [L4], and lists `agentgateway` as
  a provider option for that variant [L5].
- agentgateway traffic policies have a `PreRouting` phase, "typically used
  only when a policy needs to influence the routing decision". It can only
  target a `Gateway` or `ListenerSet` and allows `transformation` and
  `jwtAuthentication` among others [A6]. A
  transformation can set request headers from CEL expressions [A7], and CEL
  exposes verified JWT claims as `jwt` [A8].
- This project runs agentgateway `v1.8.0`. All agentgateway evidence [A1-A9]
  was read at that tag.
- llm-d's tested-versions table for its `v0.10.0` release lists AgentGateway
  `v1.4.x` [L6], and its agentgateway guide pins
  `AGENTGATEWAY_VERSION=v1.1.0` [L1]. **Not verified**: that llm-d has been
  tested against agentgateway `v1.8.0`.
- An agentgateway design proposal (status: proposed) states that a route
  pointing directly at an `InferencePool` "continues to bypass AI policy
  behavior" [A9]. agentgateway AI policies are therefore not assumed
  available in any option below.

## Option A: split at the gateway (two pools, two EPPs)

- Each deployment gets its own `InferencePool`, scoped with
  `modelServers.matchLabels`, and its own EPP running a single `default`
  profile [L3].
- One `HTTPRoute` with header-match rules; each rule's `backendRef` points at
  a different `InferencePool` [L4].
- The gateway does the dispatch: "The Gateway's `HTTPRoute`, not the EPP,
  sends each `x-llm-d-epp-profile` value to the right role's InferencePool"
  [L3].
- An EPP "can only be associated with a single InferencePool, though an
  HTTPRoute may reference multiple InferencePools as backendRefs" [G1].

Pros:

- Matches the definition of `InferencePool`: pods "share the same compute
  configuration, accelerator type, base language model, and model server"
  [G1].
- Each EPP uses the chart's default `single-profile-handler` and "needs no
  profile-selection plugin or custom image" [L3].
- Documented by llm-d as a working topology, with agentgateway listed as a
  provider [L3][L5].
- **Derived** from [G1]: each pool has its own EPP, so each workload has its
  own saturation signal and scheduling state.

Cons:

- Routing rules live on the gateway, which this project prefers to avoid.
- Two EPPs and two pools [L3].
- The routing header is "a plain client-controllable HTTP header, not a trust
  boundary", and "there is no portable Gateway API mechanism to strip or
  verify it before routing decisions are made" [L7].
- **Derived** from [G1] and [L9]: priority is defined between requests "in
  the same pool", so priority cannot order requests across the two pools.

## Option B: split in the EPP (one pool, one EPP, header-selected profiles)

- llm-d documents this topology: one EPP and one `InferencePool`, with the
  EPP running one scheduling profile per call, selected by the
  `x-llm-d-epp-profile` header through `header-profile-handler`; each profile
  filters the shared pool down to its own pods [L3].
- The gateway is one `HTTPRoute` with one `backendRef`. **Derived**: no
  header matches are needed because the EPP makes the choice [L3].
- This needs the EPP to see the header; agentgateway sends request headers to
  the endpoint picker by default [A4].

### Verified plugin parameters

`header-profile-handler` [R1]

| Parameter | Default | Meaning |
| --- | --- | --- |
| `headerName` | `x-llm-d-epp-profile` | Header whose value names the profile. The header name is matched case-insensitively. |
| `defaultProfile` | `decode` | Profile run when the header is missing or blank and more than one profile is configured. |

- The header value is "matched verbatim against `schedulingProfiles[].name`"
  [R1].
- With more than one profile and a header naming an unconfigured profile, no
  profile runs and the EPP returns 429; the README calls this "misleading"
  and says 400 would be accurate [R1].
- With the header missing or blank, `defaultProfile` runs [R1]. Its default
  is `decode` [R1]. **Derived**: this layout has no `decode` profile, so
  `defaultProfile` must be set to an existing profile.

`label-selector-filter` [R2]: parameters are `matchLabels` (all pairs must
match) and `matchExpressions` (`key`, `operator`, optional `values`). The
factory decodes them into a `metav1.LabelSelector` [R3].

### Config sketch

Assembled from the documented parameters [R1][R2]; not applied anywhere.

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
- name: standard
  plugins:
  - pluginRef: standard-pods
```

Pros:

- No routing rules on the gateway [L3].
- One EPP and one pool [L3].
- Each profile has its own plugin list [L8].
- `header-profile-handler` is a documented llm-d plugin with a documented
  default header [R1].

Cons:

- The header is client-controllable and not a trust boundary [L7].
- An unknown header value returns 429 instead of 400 [R1].
- `defaultProfile` must be overridden (see above) [R1].
- The pool no longer matches the `InferencePool` definition of pods sharing
  the same compute configuration and model server [G1].
- The latency predictor "assumes a homogeneous inference pool — every pod in
  the pool must share the same GPU type, model weights, and serving
  configuration"; "heterogeneous pools are not yet modeled" [L10].
  **Derived**: predicted-latency plugins are unsuitable in this layout.
- llm-d-router review guidance is to "scope each pool and EPP to one
  homogeneous base model and role"; mixing "breaks capacity accounting,
  KV-cache compatibility, and scheduling assumptions" [R7]. The workloads
  here share a base model. **Not verified** whether differing serving configs
  trigger the same problems.

## Option C: Option B plus flow control (priority and fairness in the EPP)

Flow control is enabled with the `flowControl` feature gate; feature gates
cover "experimental or optional features (such as Flow Control)" [L11].

How it works:

1. Every request is assigned a `FlowKey`, a tuple of
   `(FairnessID, Priority)`. `FairnessID` comes from the
   `x-llm-d-inference-fairness-id` header; `Priority` is derived from the
   `InferenceObjective` [L12]. If the fairness header is omitted the EPP uses
   `default-flow` [L13].
2. The `x-llm-d-inference-objective` header names the `InferenceObjective`
   [L13].
3. Each unique `FlowKey` maps to its own in-memory queue. Queues sharing a
   priority form a priority band [L12].
4. When the pool is saturated, as determined by the saturation detector,
   requests are held in the queue until capacity frees up [L11].
5. Dispatch runs in three tiers: highest-priority band first ("hardcoded and
   not pluggable"), then the fairness policy picks a flow, then the ordering
   policy picks a request [L12].
6. A request that would exceed `maxBytes` or `maxRequests` is rejected with
   HTTP 429; each band can have its own limits [L14].
7. `defaultRequestTTL` defaults to 60s; a request still queued after it is
   rejected with HTTP 429 [L15].

`InferenceObjective.priority`: higher values mean higher priority, negative
values mark requests as sheddable, unset is `0`, and "fairness is enforced
only between requests of the same priority" [L9].

Client headers in this option:

| Header | Selects | Evidence |
| --- | --- | --- |
| `x-llm-d-epp-profile` | scheduling profile | [R1] |
| `x-llm-d-inference-objective` | `InferenceObjective`, so the priority band | [L13] |
| `x-llm-d-inference-fairness-id` | the queue within the band | [L12][L13] |

Config sketch, adapted from the llm-d flow control example [L16]; not applied
anywhere:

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
    maxRequests: "500"
    fairnessPolicyRef: round-robin-fairness-policy
    orderingPolicyRef: fcfs-ordering-policy
  - priority: 0
    maxRequests: "200"
    fairnessPolicyRef: round-robin-fairness-policy
    orderingPolicyRef: fcfs-ordering-policy
```

### Saturation is computed over the pool

- `concurrency-detector`: `PoolSaturation = Aggregate Inflight Load /
  Aggregate Pool Capacity`; reservations "are pool-wide" [R4].
- `utilization-detector`: `PoolSaturation = Average(EndpointScore)`; it is
  the default detector when flow control is enabled [R5].
- Flow control "releases a request when pool saturation, computed from
  current load, is below 1" [R4].
- **Derived** from the three points above: with workloads pinned to separate
  pods, idle pods of one workload lower the pool figure while the other
  workload's pods are full, and full pods of one workload raise it for the
  other.
- Both detectors also act as a scheduling filter per endpoint. If all
  candidates are filtered out, the filter returns the original list
  (fail-open) [R4][R5].
- `concurrency-detector` supports `endpointOverrides`, matched on pod labels,
  for "pools that mix hardware classes" [R4].

Pros:

- Everything in Option B.
- Requests are held in a queue while the pool is saturated [L11].
- Strict priority between bands [L12][L9].
- Fairness between flows within a band [L12].
- Bounded queues with HTTP 429 rejection, and a queue-wait TTL [L14][L15].
- Per-band limits give "memory isolation between bands" [L14].
- Per-label capacity through `endpointOverrides` [R4].

Cons:

- Everything in Option B.
- Saturation is one figure for the pool (above) [R4][R5].
- Three headers instead of one [R1][L13]. **Derived** from [L7]: the
  objective and fairness headers are ordinary request headers too, so a
  caller can name the higher-priority objective.
- Flow control sits behind a feature gate described as covering experimental
  or optional features [L11].
- `concurrency-detector` is "completely blind to actual hardware telemetry"
  and "cannot observe true engine memory pressure" [R4].
- `utilization-detector` "only signals saturation after the inference engine
  is already under physical duress" and its view "is perpetually delayed"
  [R5].
- Queues are in memory [L11][L12].

## Plugin compatibility with Options B and C

- Each scheduling profile lists its own plugins by `pluginRef` [L8].
- `header-profile-handler` reports the selected profile as
  `PrimaryProfileName` [R6]. These plugins read their result through
  `PrimaryProfileName`, not a fixed profile name: `no-hit-lru` scorer,
  session affinity, approximate prefix producer, predicted latency hooks,
  header stamp, topology stamp, `selectivekv` [R6].
- `FlowKey` is `(FairnessID, Priority)`; the scheduling profile is not part
  of it [L12].
- "Only one profile handler plugin is allowed in the configuration", and the
  default `single-profile-handler` does not support multiple profiles [L8].
- Predicted latency is excluded by the homogeneous-pool assumption [L10].
- **Not verified**: whether a stateful plugin instance referenced by both
  profiles behaves correctly, or needs one named instance per profile.

## Comparison

| | A: gateway split | B: EPP profiles | C: B + flow control |
| --- | --- | --- | --- |
| Routing decision | `HTTPRoute` header match [L4] | EPP profile handler [L3] | EPP profile handler [L3] |
| Routing rules on gateway | yes [L4] | no [L3] | no [L3] |
| Pools / EPPs | one per workload [L3] | 1 / 1 [L3] | 1 / 1 [L3] |
| Fits `InferencePool` definition | yes [G1] | no [G1] | no [G1] |
| Cross-workload priority | no (derived, [L9]) | no | yes [L12] |
| Header trusted | no [L7] | no [L7] | no [L7] |

## Risks

- All three options route on a client-controllable header [L7]. llm-d's own
  guidance: do not expose such a gateway to untrusted clients "without adding
  network-level isolation (mTLS peer identity, `NetworkPolicy`) or a
  provider-specific ingress-level header strip" [L7].
- agentgateway offers a provider-specific control point: a `PreRouting`
  traffic policy on the `Gateway` with `transformation` and
  `jwtAuthentication` [A6][A7][A8]. **Not verified**: that these combine to
  overwrite the routing headers from verified claims before route selection
  and before the EPP call. Using it would also put a control on the gateway.
- Pool-wide saturation in Option C (above).

## Open items

- llm-d has no documented test against agentgateway `v1.8.0` ([L1], [L6]).
- Behaviour on the llm-d release to be deployed; sources were read on `main`.
  The files for `header-profile-handler` and `label-selector-filter` exist in
  `llm-d-router` tags `v0.11.0` through `v1.1.0`; their parameters were not
  compared per tag.
- Stateful plugin instances shared across profiles.
- The agentgateway `PreRouting` header-stamping path.
- None of the configs have been applied or load-tested.

## Evidence

Sources were read on 2026-12-16 at these commits:

| Key | Repository | Commit |
| --- | --- | --- |
| L | `llm-d/llm-d` | `f50a8202f27f` |
| R | `llm-d/llm-d-router` | `3aa8d0935f39` |
| A | `agentgateway/agentgateway` | tag `v1.8.0`, `131238ca6035` |
| G | `kubernetes-sigs/gateway-api-inference-extension` | `main`, HEAD `89409d7b9dbe` when fetched |

| Tag | File and lines |
| --- | --- |
| L1 | `docs/infrastructure/gateway/agentgateway.md:3-6, 24-42, 68` |
| L2 | `guides/recipes/gateway/agentgateway/gateway.yaml` |
| L3 | `guides/coord-disaggregation/README.md:85-95, 388-392` |
| L4 | `guides/coord-disaggregation/router/httproute-3-epp/base/httproute.yaml:20-35` |
| L5 | `guides/coord-disaggregation/README.md:421` |
| L6 | `docs/api-reference/artifacts.md:137-143` |
| L7 | `guides/coord-disaggregation/README.md:363-372`; `guides/coord-disaggregation/router/httproute-3-epp/base/httproute.yaml:1-10` |
| L8 | `docs/architecture/router/configuration.md:466` and the multi-profile example above it |
| L9 | `docs/api-reference/inferenceobjective.md:26` |
| L10 | `docs/architecture/router/latency-predictor.md:70` |
| L11 | `docs/architecture/router/configuration.md:33, 146, 255` |
| L12 | `docs/architecture/router/flow-control.md:29-40` |
| L13 | `docs/api-reference/epp-http-headers.md:11-12` |
| L14 | `docs/architecture/router/flow-control.md:250-251` |
| L15 | `docs/architecture/router/configuration.md:276, 306` |
| L16 | `docs/architecture/router/flow-control.md:202-233` |
| R1 | `pkg/epp/framework/plugins/scheduling/profilehandler/headerprofile/README.md:15-37, 65-66` |
| R2 | `pkg/epp/framework/plugins/scheduling/filter/bylabel/README.md:11-36` |
| R3 | `pkg/epp/framework/plugins/scheduling/filter/bylabel/selector.go` (`SelectorFactory`) |
| R4 | `pkg/epp/framework/plugins/flowcontrol/saturationdetector/concurrency/README.md:14, 20, 22, 29, 41, 43, 61, 78-79` |
| R5 | `pkg/epp/framework/plugins/flowcontrol/saturationdetector/utilization/README.md:8, 19, 23, 71, 98-99` |
| R6 | `pkg/epp/framework/plugins/scheduling/profilehandler/headerprofile/header_profile_handler.go:270`; readers: `scorer/nohitlru/no_hit_lru.go:350`, `scheduling/util/sessionaffinity/session_id.go:434`, `requesthandling/dataproducer/approximateprefix/plugin.go:671`, `requesthandling/dataproducer/predictedlatency/requestcontrol_hooks.go:54`, `requesthandling/headerstamp/plugin.go:159`, `requesthandling/responsereceived/topologystamp/stamp.go:123`, `requesthandling/selectivekv/plugin.go:404` |
| R7 | `docs/review_playbook.md:164-168` |
| A1 | `controller/install/helm/agentgateway/values.yaml:228-231`; `controller/install/helm/agentgateway/templates/deployment.yaml:178-180` |
| A2 | `controller/pkg/agentgateway/plugins/inference_plugin.go:70-119` |
| A3 | `crates/agentgateway/src/http/ext_proc.rs:188-221, 240-262` |
| A4 | `crates/agentgateway/src/http/ext_proc/processing.rs:80-83, 128-133` (default `request_header_mode` is `Send`); `crates/agentgateway/src/http/ext_proc.rs:200-219` (inference routing uses the defaults), `999, 1017-1022` |
| A5 | `controller/pkg/agentgateway/translator/agw.go:123-147` |
| A6 | `controller/api/v1alpha1/agentgateway/agentgateway_policy_types.go:70, 1049-1054` |
| A7 | `controller/api/v1alpha1/agentgateway/agentgateway_policy_types.go:2961-2969, 3032-3037` |
| A8 | `schema/cel.md:48-50` |
| A9 | `design/288-inferencepool-ai-policies.md:6, 14, 315` |
| G1 | `site-src/api-types/inferencepool.md:9-11` |
