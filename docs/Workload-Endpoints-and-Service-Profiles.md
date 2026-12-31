# Workload endpoints, service profiles and AI gateway: setup

What a cluster needs, beyond the installer defaults, before these work:

- **Workload endpoints**: the HTTPS URL and API key each deployed workload gets.
- **Service profiles**: a vLLM model deployed at one site (Business standard) or two sites
  (Business critical) behind one endpoint, with a router in front.
- **AI gateway**: a LiteLLM gateway that models can be linked to.

The installer does not create the endpoint ingress, its certificate or DNS: do steps 1 to 3 once
per environment. On OpenShift it reads the values of step 5 from the clusters, so nothing has to be
typed into the config. On other Kubernetes set them in the config; the installer can also create the
Ingress for the auth server (step 3).

Before it installs anything, the installer checks these values and the ingress class on every
worker cluster, and stops with a list of what is missing (step 5, "Preflight checks").

Status of this guide: steps 1 to 4 describe what runs on the OpenShift development clusters, where
the features were tested end to end. Other Kubernetes (step 1, option B) was run on LKE with 1.19.0:
external-dns, cert-manager, a wildcard certificate and an ingress-nginx not installed with the
command in step 1, with the auth server Ingress created by hand. The installer option for that
Ingress (`inference_auth_ingress`, step 3) creates the same Ingress; it was tested against a local
cluster only. The bundled ingress controller (`ingress-nginx.enabled` in the worker chart) was not
tested.

## Names used below

| Placeholder | Meaning | Example |
|---|---|---|
| `<endpoint-domain>` | Base domain of the workload endpoints on one worker cluster. Every endpoint is `<id>.<endpoint-domain>` | `inference.edge1.example.com` |
| `<auth-host>` | Host name of the inference auth server on the controller cluster | `egs-auth.apps.ctrl.example.com` |
| `<project-ns>` | Project namespace on the controller cluster | `kubeslice-avesha` |

Each worker cluster has its own `<endpoint-domain>` unless one wildcard domain is routed to all of
them.

On OpenShift, use these names and the installer finds them without any setting (step 5):

| Name | Use | For a cluster whose apps domain is `apps.edge1.example.com` |
|---|---|---|
| `<endpoint-domain>` | `inference.` in place of `apps.` | `inference.edge1.example.com` |
| `<auth-host>` | `egs-auth.` in front of the apps domain of the controller cluster | `egs-auth.apps.edge1.example.com` |

```bash
# the apps domain of a cluster
oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}{"\n"}'
```

Other names work too: the installer reads the domain from the wildcard route of step 1 and the
host from the route of step 3 when they exist.

## 1. Endpoint ingress on every worker cluster

Workload endpoints are served by an ingress-nginx controller with ingress class `nginx`.

```bash
helm upgrade --install ingress-nginx ingress-nginx \
  --repo https://kubernetes.github.io/ingress-nginx --version 4.15.1 \
  --namespace nginx-system --create-namespace \
  --set controller.ingressClass=nginx \
  --set controller.ingressClassResource.name=nginx \
  --set controller.ingressClassResource.default=false \
  --set controller.allowSnippetAnnotations=true \
  --set controller.config.annotations-risk-level=Critical \
  --set-string controller.config.limit-req-status-code=429 \
  --set controller.extraArgs.default-ssl-certificate=nginx-system/nginx-tls \
  --set controller.publishService.enabled=false \
  --set controller.service.type=ClusterIP
```

The endpoint Ingresses carry a request rate limit. `limit-req-status-code=429` makes the
controller answer requests over the limit with 429 Too Many Requests instead of ingress-nginx's
default, 503 Service Unavailable, which clients and monitoring would read as an outage.

**A. OpenShift** (tested). The controller sits behind the OpenShift router through a passthrough
wildcard route:

```bash
# let the controller's ServiceAccount run
oc adm policy add-scc-to-user nonroot-v2 -z ingress-nginx -n nginx-system

# allow wildcard routes on the default ingress controller (once per cluster)
oc -n openshift-ingress-operator patch ingresscontroller/default --type=merge \
  -p '{"spec":{"routeAdmission":{"wildcardPolicy":"WildcardsAllowed"}}}'

# send *.<endpoint-domain> to ingress-nginx, TLS untouched
oc -n nginx-system create route passthrough inference-wildcard \
  --service=ingress-nginx-controller --port=https \
  --hostname=wildcard.<endpoint-domain> --wildcard-policy=Subdomain
```

DNS: a wildcard record `*.<endpoint-domain>` pointing at the OpenShift router of that cluster.

**B. Other Kubernetes** (EKS, GKE, AKS, LKE, on-premises). Install ingress-nginx with a load
balancer in front: in the command above use `controller.service.type=LoadBalancer` instead of
`ClusterIP`, and `controller.publishService.enabled=true` instead of `false` (every Ingress then
reports the load balancer address, which external-dns reads).

```bash
# the load balancer address that DNS points at
kubectl -n nginx-system get svc ingress-nginx-controller \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}{"\n"}'
```

DNS, one of:

- a wildcard record `*.<endpoint-domain>` pointing at that address, or
- [external-dns](https://github.com/kubernetes-sigs/external-dns) watching Ingresses: it creates a
  record for every endpoint host as the endpoint is created, and for `<auth-host>` (step 3).

Check that the IngressClass is there (the installer stops when it is missing):

```bash
kubectl get ingressclass nginx
```

## 2. Certificate for the endpoint domain

One wildcard certificate per `<endpoint-domain>`, stored where the controller looks for its default
certificate:

```bash
kubectl -n nginx-system create secret tls nginx-tls \
  --cert=wildcard-endpoint.crt --key=wildcard-endpoint.key
```

The certificate must cover `*.<endpoint-domain>`. Without the secret the controller serves its own
self-signed certificate and clients cannot verify the endpoints.

With [cert-manager](https://cert-manager.io), let it write that secret. A wildcard certificate needs
an issuer that solves DNS-01 challenges:

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: nginx-tls
  namespace: nginx-system
spec:
  secretName: nginx-tls
  dnsNames:
    - "*.<endpoint-domain>"
  issuerRef:
    kind: ClusterIssuer
    name: <dns01-cluster-issuer>
```

**If the certificate is signed by a private CA**, two platform components on the controller cluster
must trust that CA. Put the CA certificate (PEM, all CAs in one file if the worker clusters use
different ones) in a ConfigMap:

```bash
kubectl create namespace kubeslice-controller   # only before the first install
kubectl -n kubeslice-controller create configmap egs-endpoint-ca --from-file=ca.crt=endpoint-ca.crt
```

The installer finds a ConfigMap with this name and sets the values of step 5
(`endpointCAConfigMap`) itself. With another name, set them by hand. With a publicly trusted
certificate skip this and leave those values empty.

| Without the CA configured | Effect |
|---|---|
| api-gw (`kubeslice.apigw.vllmRouter.endpointCAConfigMap`) | A model row shows the number of sites but no "ready" count |
| gpr-manager (`egs.gprManager.endpointCAConfigMap`) | A model linked to an AI gateway stays Pending: "gateway unreachable" |

## 3. Inference auth server URL

The endpoint ingress on every worker cluster checks each API key by calling the inference auth
server, which runs on the controller cluster (`egs-inference-auth-server` in
`kubeslice-controller`, port `http`). It must be reachable from every worker cluster.

OpenShift (tested):

```bash
oc -n kubeslice-controller create route edge egs-inference-auth \
  --service=egs-inference-auth-server --port=http --hostname=<auth-host>
```

The Service exists once the controller is installed, so create the route after the first run of
the installer. The installer prints this command with the host name filled in while the route is
missing. The workers can be installed before the route exists; endpoints answer once it is there.

Other Kubernetes: expose the same Service through an Ingress. `<auth-host>` must resolve to the
ingress controller of the controller cluster from every worker cluster (a DNS record, or
external-dns), with a certificate for it. Either let the installer create the Ingress, in
`egs-installer-config.yaml`:

```yaml
kubeslice_controller_egs:
  inference_auth_ingress:
    enabled: true
    host: "<auth-host>"
    ingress_class: "nginx"                         # IngressClass on the controller cluster
    tls_secret: ""                                 # empty: the ingress controller's default certificate
    annotations: {}                                # e.g. cert-manager.io/cluster-issuer: <issuer>
```

It creates Ingress `egs-inference-auth` after installing the controller, and sets
`aiops.predictorAuthUrl` of every worker to `https://<auth-host>/validate` where it is not set. The
Ingress routes `/validate` only (`pathType: Exact`): the workers call nothing else on the auth
server, so nothing else of it is exposed. Name a `tls_secret` when the default certificate does not
cover `<auth-host>`; with a cert-manager annotation, cert-manager creates that secret. Or create the
same Ingress yourself once the controller is installed:

```bash
kubectl -n kubeslice-controller create ingress egs-inference-auth --class=nginx \
  --rule="<auth-host>/validate=egs-inference-auth-server:http,tls=<tls-secret>"
```

(leave out `,tls=<tls-secret>` when the default certificate covers `<auth-host>`; without a `*`
after the path, the path type is `Exact`).

Use one Ingress per auth host. Before you enable `inference_auth_ingress`, delete an Ingress you
created by hand for `<auth-host>`: ingress-nginx refuses a second Ingress with the same host and
path, and the preflight check stops the run while another Ingress has rules for that host.

The URL the workers use is `https://<auth-host>/validate`.

## 4. Continuum groups (optional)

A service profile spreads a model over the clusters of the workspace, one cluster per continuum
group first, in the order Far Edge, Near Edge, Core, then any other group, then clusters without a
group. Without groups it still works and takes clusters by name.

Set the group of a cluster in the UI when registering or editing it, or on the controller cluster:

```bash
kubectl -n <project-ns> annotate clusters.controller.kubeslice.io <cluster> \
  kubeslice.io/continuum-group="Far Edge" --overwrite

kubectl -n <project-ns> get clusters.controller.kubeslice.io \
  -o custom-columns='NAME:.metadata.name,GROUP:.metadata.annotations.kubeslice\.io/continuum-group'
```

The group name is free text; a name containing "Far Edge", "Near Edge" or "Core" (any case,
spaces, hyphens or underscores) is recognised.

## 5. Installer values

The keys are in `egs-installer-config.yaml`, `egs-only-config.yaml` and
`multi-cluster-example.yaml`. They ship with placeholders (`inference.example.com`,
`egs-auth.example.com`).

**OpenShift: leave them as shipped.** At the start of a run the installer fills in every value
that is empty or still a placeholder, writes it into the config file and prints what it used:

| Value | Taken from |
|---|---|
| `aiops.predictorIngressDomain` (each worker) | The wildcard route to ingress-nginx on that cluster (step 1). Without one: `inference.` in place of `apps.` in the cluster's apps domain |
| `aiops.predictorAuthUrl` (each worker) | The route to `egs-inference-auth-server` on the controller cluster (step 3). Without one: `https://egs-auth.<apps domain>/validate` |
| `kubeslice.apigw.workloadEndpointDomain` | The domain of the worker on the controller cluster, or else of the first worker |
| `endpointCAConfigMap`, `endpointCAKey` (api-gw and gpr-manager) | A ConfigMap named `egs-endpoint-ca` in the controller namespace, when there is one (step 2) |

A value you set yourself is never changed. The installer also lists what is still missing (a
wildcard route, the auth route) at the start and again in the summary at the end of the run.

**Other Kubernetes: set them by hand.** The api-gw domain is still taken from the workers, so only
the worker values are needed, and `aiops.predictorAuthUrl` is set for you when the installer creates
the auth server Ingress (step 3).

| Section | Value | Set to |
|---|---|---|
| `kubeslice_ui_egs.inline_values` | `kubeslice.apigw.workloadEndpointDomain` | `<endpoint-domain>` of the worker cluster the AI gateways run on |
| `kubeslice_ui_egs.inline_values` | `kubeslice.apigw.vllmRouter.endpointCAConfigMap`, `endpointCAKey` | `egs-endpoint-ca`, `ca.crt` (private CA only) |
| `kubeslice_controller_egs.inline_values` | `egs.gprManager.endpointCAConfigMap` | `egs-endpoint-ca` (private CA only) |
| each `kubeslice_worker_egs[].inline_values` | `aiops.predictorIngressDomain` | that cluster's `<endpoint-domain>` |
| each `kubeslice_worker_egs[].inline_values` | `aiops.predictorAuthUrl` | `https://<auth-host>/validate` |

The quick installer (`install-egs.sh`) runs the same installer, so on OpenShift it needs nothing
extra. To set values by hand with it, run it with `--generate-config` first, edit the generated
`egs-installer-config.yaml`, then run it again with `--preserve-config` instead of
`--generate-config`. Without `--preserve-config` the config is generated again and the edits are lost.

An existing installation is changed the same way: edit the values and run the installer again; it
upgrades the releases in place.

**Preflight checks.** After filling in what it can, and before installing anything, the installer
stops with a list of what is missing:

| Check | When |
|---|---|
| Every cluster the run works on answers | No answer to one request within `EGS_CONNECT_TIMEOUT` (default `10s`), the cluster does not accept the credentials, or its kubeconfig or context in the config does not work. Cannot be skipped |
| `aiops.predictorIngressDomain` and `aiops.predictorAuthUrl` of every worker it installs, and `kubeslice.apigw.workloadEndpointDomain` | Empty or still the `example.com` placeholder |
| IngressClass `nginx` on every worker cluster it installs | Missing, unless that worker sets `ingress-nginx.enabled: true` (the worker chart then installs it) |
| `inference_auth_ingress` (step 3), when enabled | Host name not valid, its IngressClass missing on the controller cluster, or another Ingress there already has rules for the host |
| Secret `egs-license-file` in the controller namespace, when the run installs the controller, creates projects or registers clusters | Missing: the message gives the cluster fingerprint to request a license with |

To install without workload endpoints, run with `--skip-endpoint-check` (both installers): the
endpoint checks are skipped and the endpoints do not work until the values are set.
`egs-installer.sh --skip-license-check` skips the license check, and
`egs-installer.sh --input-yaml <config> --preflight-only` runs the checks without installing.

## 6. What a service profile deploys

For a model named `llm` whose manifest runs a vLLM engine on a GPU:

| Profile | Replicas | Placed on | Router on |
|---|---|---|---|
| Business standard | 1 | The nearest group that has a GPU fitting the request | The same cluster |
| Business critical | 2 | Two clusters, one per group, nearest first | The cluster of the second replica |

- The model has one endpoint URL and one API key; requests go to the router, which spreads them
  over the replicas and leaves out a replica that fails its health check.
- A cluster whose GPUs do not fit the request gets no replica. A workspace with fewer fitting
  clusters than the profile needs is refused.
- Only GPU memory and count are checked when choosing a cluster. A node without enough free CPU or
  memory for the engine leaves that replica Pending; the tiles reserve 1 CPU (limit 4).
- A workload that is not a vLLM engine can only use Business standard and gets no router. A vLLM
  engine installed by a Helm step is not recognised as one.
- Namespaces: every namespace the model names gets the replica number as a suffix, `-r1` at the
  first site and `-r2` at the second. The router runs in the namespace of the replica on its own
  cluster. A model whose manifests use namespace `llm` runs in `llm-r1` (and `llm-r2`).
- Because the router shares that namespace, a request is refused when one of its objects has a
  router object's name (`<name>-router`, `<name>-router-config`, `<name>-router-service`,
  `<name>-deployment-router` and the like), when a Service selects only labels the router's pods
  carry, or when a Helm release is named like the model.
- The model is listed as one entry. It shows the model's steps followed by the router's, the GPU
  request, and one cluster row per site with its GPU request (GPR).

Linked to an AI gateway, the model keeps its router and its own endpoint; the gateway calls the
router. The served model name is read from the manifest, and the gateway model name defaults to it.

## 7. Outbound access the clusters need

| What | From | Where |
|---|---|---|
| Router Helm chart `vllm/vllm-stack` 0.1.14 | worker clusters | `https://vllm-project.github.io/production-stack` |
| Router image `harbor.saas1.smart-scaler.io/smartscaler/egs-ai-gateway-poc:lmstack-router-v0.1.14-egs-failover1-202612140829` (`lmcache/lmstack-router` v0.1.14 with request failover) | worker clusters | `harbor.saas1.smart-scaler.io` |
| LiteLLM chart and images (AI gateway) | worker clusters | `ghcr.io/berriai` |
| vLLM engine image `vllm/vllm-openai` | worker clusters | Docker Hub |
| Model weights | worker clusters | Hugging Face |

The router chart and image can be redirected to a mirror with
`kubeslice.apigw.vllmRouter.chart`, `chartVersion`, `repoUrl`, `imageRepository` and `imageTag`, and
the LiteLLM ones with `kubeslice.apigw.aiGateway.*`. The engine image and the model source are part
of each tile or custom manifest.

## 8. Check the setup

```bash
# worker: endpoint ingress and certificate
kubectl get ingressclass nginx
kubectl -n nginx-system get deploy ingress-nginx-controller
kubectl -n nginx-system get secret nginx-tls
kubectl -n kubeslice-system get deploy aiops-operator \
  -o jsonpath='{range .spec.template.spec.containers[*].env[?(@.name=="PREDICTOR_INGRESS_DOMAIN")]}{.value}{"\n"}{end}'

# controller: the auth server Ingress (other Kubernetes)
kubectl -n kubeslice-controller get ingress egs-inference-auth

# controller: domain and CA settings
kubectl -n kubeslice-controller get deploy kubeslice-api-gw \
  -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}' \
  | grep -E 'WORKLOAD_ENDPOINT_DOMAIN|NODE_EXTRA_CA_CERTS'

# from a worker cluster: the auth server answers (401 without a key is the expected result)
curl -s -o /dev/null -w '%{http_code}\n' https://<auth-host>/validate
```

Then deploy a small workload with ingress enabled: its endpoint must become Ready, return 401
without the API key and answer with it.

## Known limits

- The api-gw takes one endpoint domain. When every worker cluster has its own domain, AI gateways
  get a correct URL only on the cluster whose domain is configured: place gateways there, or route
  one wildcard domain to all clusters.
- Linking a running model to an AI gateway, or unlinking it, is not supported; choose the gateway
  when deploying the model.
- Deleting an AI gateway with its database leaves its namespace registered in the workspace, where
  it shows as an inference endpoint in "Provisioning". Delete that row.
- The "ready" count of a model is 0 until its router reports a healthy replica, which on a first
  deploy includes the time to pull the engine image and load the model.
