# AI gateway request samples

Request bodies for `POST /api/v1/workload-placement/ai-gateway` on the kubeslice-api-gw
(kubeslice-ui-egs chart). The call creates a LiteLLM gateway WorkloadPlacement in the
project namespace, its `<name>-litellm` Secret and a pinned Postgres database, and
exposes the gateway through a workload-endpoint ingress with `ingress.auth: none`.

| File | Variant |
| --- | --- |
| `ai-gateway-request.json` | GPU placement. `gprDetails` is validated like any other workload placement and a GPU provisioning request is created. |
| `ai-gateway-request-cpu.json` | CPU-only placement. Omitting `gprDetails` creates the placement with `workloadComputeType: cpu` (set by the api-gw, not part of the request); no GPU is requested. |

Fields:

- `name`: placement name and Helm release name; lowercase DNS label, at most 53 characters.
- `workspace`: workspace (slice) name. The SaaS backend injects it; the `x-workspace-name` header is the fallback.
- `namespace`: application namespace on the worker cluster where LiteLLM runs.
- `clusterNames`: optional; defaults to the workspace clusters. Every entry must belong to the workspace. The gateway database is provisioned on the first listed cluster, so a single cluster is the expected input.
- `gprDetails`: optional; present for the GPU variant only.

## WORKLOAD_ENDPOINT_DOMAIN

The api-gw builds the gateway's `PROXY_BASE_URL` as `https://<endpoint host>.<domain>`
from `WORKLOAD_ENDPOINT_DOMAIN`. Set `kubeslice.apigw.workloadEndpointDomain` in the
kubeslice-ui-egs chart to the same value as `aiops.predictorIngressDomain`
(`PREDICTOR_INGRESS_DOMAIN`) in the kubeslice-worker-egs chart on the worker clusters.
When it is unset the Secret is created without `PROXY_BASE_URL` and the api-gw logs a warning.
