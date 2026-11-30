# 08. Benchmark without llm-d (direct baseline)

Expose a deployed model server without the llm-d router (EPP), so the same benchmark can run with and without llm-d through the same Gateway. The example uses `gemma-4-31b-it-g4-384-vllm` from `profiles/gemma-4-31b-g4-384-gke.yaml` in namespace `llm-d`. For another deployment, swap in its name, namespace and Gateway.

| Path | Route | Picks the pod |
| --- | --- | --- |
| llm-d | `http://<gw-ip>/` → HTTPRoute → InferencePool → EPP | EPP (prefix cache, load, KV usage) |
| direct | `http://<gw-ip>/direct/` → HTTPRoute → Service | GKE load balancer |

Both paths go through the same Gateway proxy, so the difference you measure comes from the routing, not the proxy hop.

Nothing here changes the llm-d deployment. The direct resources sit beside it and you can remove them at any time.

## 1. Create a Service for the vLLM pods

The rendered deployment has no plain Service. The `<name>-ips-<hash>` Service you may see belongs to the InferencePool: the gateway controller owns it, it is probably headless, and it goes away with the pool. Don't benchmark against it.

```bash
NS=llm-d
kubectl -n $NS expose deployment gemma-4-31b-it-g4-384-vllm \
  --name gemma-4-31b-it-g4-384-vllm-direct --port 8000 --target-port 8000

# all replicas should be listed
kubectl -n $NS get endpointslices -l kubernetes.io/service-name=gemma-4-31b-it-g4-384-vllm-direct
```

`kubectl expose` copies the Deployment's selector, so the Service covers every replica and only sends traffic to Ready pods.

## 2. Route `/direct` on the same Gateway

The existing llm-d route matches `PathPrefix /`. Gateway API picks the longest matching prefix, so `/direct/...` goes to this route and everything else still goes to the InferencePool. The `URLRewrite` filter strips `/direct`, so vLLM receives `/v1/...`.

On GKE the Service backend also needs the two policies the pipeline renders for the pool:

- **HealthCheckPolicy:** without it the load balancer probes `/`. vLLM answers 404, so the backends are marked unhealthy and every request returns 503.
- **GCPBackendPolicy:** the default 30s backend timeout cuts off long generations. 900 matches the profile's `gateway.timeoutSec`.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: gemma-4-31b-it-g4-384-vllm-direct
  namespace: llm-d
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: llm-d-gemma-g4-384-gateway
      namespace: llm-d
  rules:
    - matches:
        - path: { type: PathPrefix, value: /direct }
      filters:
        - type: URLRewrite
          urlRewrite:
            path: { type: ReplacePrefixMatch, replacePrefixMatch: / }
      backendRefs:
        - name: gemma-4-31b-it-g4-384-vllm-direct
          port: 8000
---
apiVersion: networking.gke.io/v1
kind: HealthCheckPolicy
metadata:
  name: gemma-4-31b-it-g4-384-vllm-direct
  namespace: llm-d
spec:
  default:
    config:
      type: HTTP
      httpHealthCheck: { port: 8000, requestPath: /health }
  targetRef: { group: "", kind: Service, name: gemma-4-31b-it-g4-384-vllm-direct }
---
apiVersion: networking.gke.io/v1
kind: GCPBackendPolicy
metadata:
  name: gemma-4-31b-it-g4-384-vllm-direct
  namespace: llm-d
spec:
  default:
    timeoutSec: 900
  targetRef: { group: "", kind: Service, name: gemma-4-31b-it-g4-384-vllm-direct }
```

Save this as `direct.yaml` and apply it with `kubectl apply -f direct.yaml`. Other gateway providers (Istio, agentgateway) need only the HTTPRoute.

## 3. Verify

```bash
GW=$(kubectl -n $NS get gateway llm-d-gemma-g4-384-gateway -o jsonpath='{.status.addresses[0].value}')

# expect Accepted=True and ResolvedRefs=True
kubectl -n $NS get httproute gemma-4-31b-it-g4-384-vllm-direct -o jsonpath='{.status.parents[*].conditions}'

curl -s http://$GW/direct/v1/models    # direct: lists google/gemma-4-31B-it
curl -s http://$GW/v1/models           # llm-d: still served through EPP
```

The GKE load balancer can take a few minutes to program the new route and pass its health checks. Expect 404s or 503s until it does.

## 4. Point the benchmark at each path

Use the same inference-perf config for both runs and change only `server.base_url`:

| Run | `base_url` |
| --- | --- |
| llm-d | `http://<gw-ip>` |
| direct | `http://<gw-ip>/direct` |

The model name is `google/gemma-4-31B-it`, because the deployment doesn't set `--served-model-name`.

Rules for a fair comparison:

- **Run the client inside the cluster.** A client outside the cluster adds network latency to TTFT.
- **Don't use `kubectl port-forward`.** It sends every request to one pod.
- **Check that the direct path spreads load evenly.** The GKE load balancer balances with its own mode, not per request. Look at per-pod `vllm:num_requests_running` during a run, because one hot pod makes the direct baseline look worse than it should.
- **Start both runs from a cold prefix cache**, or both from a warm one. A warm cache from the llm-d run makes the direct run look better. Restart the pods, or run direct first.

## 5. Remove

```bash
kubectl -n $NS delete -f direct.yaml
kubectl -n $NS delete svc gemma-4-31b-it-g4-384-vllm-direct
```
