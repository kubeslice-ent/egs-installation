# EGS Upgrade and AI Gateway Runbook

## 1. Overview

This runbook upgrades an existing EGS and EGS Serverless installation, then deploys and tests an AI gateway and a model that runs at two sites behind a model router. The model is deployed from a tile first, which is the quicker way, and then from your own manifests. EGS Serverless runs as the Smart Scaler app, so the commands and Kubernetes objects use the name smart-scaler.

| Item | Value |
|---|---|
| Upgrades | The EGS controller, UI and worker releases, and EGS Serverless (chart `smart-scaler-app` 0.3.0), to the charts in this repository |
| Adds | AI gateway (LiteLLM), and service profiles: a model deployed at one site or two, with a router in front |
| Result | An AI gateway, and a model served from two sites, reachable at its own URL and through the gateway |
| Time | About 30 minutes for the upgrade and about 45 minutes for the tests |
| Validated | dell-poc, OpenShift 4.20.42, 1 December 2026 |

> **IMPORTANT** Proof-of-concept setup: development images and a single MySQL pod without backups. Not for production.

#### What you need

- EGS installed, and EGS Serverless installed as in the [Smart Scaler App Installation Runbook](Smart-Scaler-App-Installation-Runbook.md), with the values file `~/smart-scaler-run/smart-scaler-values.yaml` from that installation.
- A workstation with `oc`, `helm` 3, `git`, `jq` and `curl`.
- A cluster-admin kubeconfig for the EGS controller cluster and for every worker cluster.
- The workload endpoint ingress on every worker cluster, and the route to the inference auth server on the controller cluster. See [Workload endpoints, service profiles and AI gateway: setup](Workload-Endpoints-and-Service-Profiles.md), steps 1 to 3. A cluster on which model endpoints already answer has them.
- Two worker clusters in the workspace, each with a free GPU of at least 16 GB.
- Internet access from the worker clusters to `vllm-project.github.io`, Docker Hub, `ghcr.io` and Hugging Face.

## 2. Upgrade

The steps use `helm upgrade` with the values each release already has. The EGS installer (`egs-installer.sh`) can do the same upgrade from the installer config, but that path is not validated.

### Step 1 – Get the charts

_Where: Workstation, in the egs-installation directory_

```bash
git pull
```

### Step 2 – Collect the values

_Where: Workstation_

| Value | Meaning |
|---|---|
| `<endpoint-domain>` | Base domain of the workload endpoints of one worker cluster, for example `inference.<cluster-domain>`. Every worker cluster has its own |
| `<gateway-endpoint-domain>` | The `<endpoint-domain>` of the worker cluster the AI gateways will run on |
| `<auth-host>` | Host of the route to `egs-inference-auth-server` on the controller cluster, for example `egs-auth.apps.<cluster-domain>` |

To see the values a worker cluster uses now, run this against it:

```bash
export KUBECONFIG=<absolute-path-to-worker-kubeconfig>
oc -n kubeslice-system get deploy aiops-operator -o yaml | grep -A1 PREDICTOR_
```

Expected result: `PREDICTOR_INGRESS_DOMAIN` is the `<endpoint-domain>` of that cluster, and `PREDICTOR_AUTH_URL` is `https://<auth-host>/validate`.

> **WARNING** Pass both values in Step 5 even when they are already set. Without them the worker upgrade sets them back to the chart defaults, and the model endpoints of that cluster stop working.

### Step 3 – Add the endpoint CA

_Where: Workstation, against the EGS controller cluster_

Do this step only if the endpoint certificates are signed by your own certificate authority, which is the case when `curl` needs `-k` to call a model endpoint. `<endpoint-ca.crt>` is the CA certificate in PEM format. With several CAs, put them all in the one file.

```bash
export KUBECONFIG=<absolute-path-to-controller-kubeconfig>
oc -n kubeslice-controller create configmap egs-endpoint-ca --from-file=ca.crt=<endpoint-ca.crt>
```

### Step 4 – Upgrade the EGS controller and UI

_Where: Workstation, against the EGS controller cluster, in the egs-installation directory_

```bash
export KUBECONFIG=<absolute-path-to-controller-kubeconfig>
umask 077
helm get values egs-controller -n kubeslice-controller -o yaml > ~/smart-scaler-run/egs-controller-values.yaml
helm get values egs-ui -n kubeslice-controller -o yaml > ~/smart-scaler-run/egs-ui-values.yaml

helm upgrade egs-controller charts/kubeslice-controller-egs -n kubeslice-controller \
  -f ~/smart-scaler-run/egs-controller-values.yaml \
  --set egs.gprManager.endpointCAConfigMap=egs-endpoint-ca --wait --timeout 10m

helm upgrade egs-ui charts/kubeslice-ui-egs -n kubeslice-controller \
  -f ~/smart-scaler-run/egs-ui-values.yaml \
  --set kubeslice.apigw.workloadEndpointDomain=<gateway-endpoint-domain> \
  --set kubeslice.apigw.vllmRouter.endpointCAConfigMap=egs-endpoint-ca \
  --set kubeslice.apigw.vllmRouter.endpointCAKey=ca.crt --wait --timeout 8m
```

If you skipped Step 3, leave out the three `endpointCA` settings.

Expected result: both commands end with `STATUS: deployed`.

> **TIP** The two values files keep the settings of the installation. Keep them: every later upgrade needs them. Never commit them or share them.

### Step 5 – Upgrade the EGS workers

_Where: Workstation, against each worker cluster in turn, in the egs-installation directory_

Repeat for every worker cluster, each with its own kubeconfig and `<endpoint-domain>`. A worker that is part of the controller cluster is upgraded the same way.

```bash
export KUBECONFIG=<absolute-path-to-worker-kubeconfig>
helm get values egs-worker -n kubeslice-system -o yaml > ~/smart-scaler-run/egs-worker-<cluster>-values.yaml
helm upgrade egs-worker charts/kubeslice-worker-egs -n kubeslice-system \
  -f ~/smart-scaler-run/egs-worker-<cluster>-values.yaml \
  --set aiops.predictorIngressDomain=<endpoint-domain> \
  --set aiops.predictorAuthUrl=https://<auth-host>/validate --wait --timeout 10m
```

Expected result: the command ends with `STATUS: deployed` on every worker cluster.

### Step 6 – Upgrade EGS Serverless

_Where: Workstation, against the EGS controller cluster, in the egs-installation directory_

```bash
export KUBECONFIG=<absolute-path-to-controller-kubeconfig>
helm upgrade smart-scaler charts/egs-saas-charts/smart-scaler-app -n smart-scaler-backend \
  -f ~/smart-scaler-run/smart-scaler-values.yaml --wait --timeout 8m
```

Expected result: the command ends with `STATUS: deployed`.

### Step 7 – Check the upgrade

_Where: Workstation, against the EGS controller cluster_

```bash
export KUBECONFIG=<absolute-path-to-controller-kubeconfig>
oc -n kubeslice-controller get deploy kubeslice-api-gw egs-core-apis egs-gpr-manager \
  -o custom-columns='NAME:.metadata.name,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[0].image'
oc -n smart-scaler-backend get deploy \
  -o custom-columns='NAME:.metadata.name,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[*].image'
```

Expected result: every deployment shows `1` under READY, and the image tags are the ones in the `values.yaml` of the charts. Then sign in to the EGS Serverless UI again: the left menu shows **EGS Serverless → AI Gateways**.

> **IMPORTANT** Models deployed before the upgrade keep running with their old layout. Delete and redeploy a model to give it a service profile and a router.

## 3. AI gateway and model router

This section deploys an AI gateway and a model at two sites, then tests the model router and the gateway. EGS Serverless has two ways to deploy a model. Start with a tile.

| Way to deploy | Use it when |
|---|---|
| A tile under **Models** (Steps 10 to 12) | The model has a tile. You give a name and choose the service profile; the tile holds the manifests |
| **Deploy your own model** (Steps 13 and 14) | The model has no tile, or you need your own settings. You supply the Kubernetes manifests |

Both ways give the model a service profile, a model router, one endpoint and the link to an AI gateway.

| Term | Meaning |
|---|---|
| AI gateway | A LiteLLM gateway with its own database on one worker cluster. Models linked to it are served from one OpenAI-compatible URL |
| Service profile | How resilient a model is. Business standard runs it at one site. Business critical runs it at two sites |
| Model router | Deployed by EGS in front of the model. It spreads the requests over the sites and leaves out a site that fails |

### Step 8 – Set the site of each worker cluster

_Where: Workstation, against the EGS controller cluster_

EGS places a model on one cluster per site, in the order Far Edge, Near Edge, Core. Set the site of each worker cluster of the workspace:

```bash
export KUBECONFIG=<absolute-path-to-controller-kubeconfig>
oc -n kubeslice-avesha get clusters.controller.kubeslice.io
oc -n kubeslice-avesha annotate clusters.controller.kubeslice.io <cluster-1> \
  kubeslice.io/continuum-group="Far Edge" --overwrite
oc -n kubeslice-avesha annotate clusters.controller.kubeslice.io <cluster-2> \
  kubeslice.io/continuum-group="Near Edge" --overwrite
oc -n kubeslice-avesha get clusters.controller.kubeslice.io \
  -o custom-columns='NAME:.metadata.name,SITE:.metadata.annotations.kubeslice\.io/continuum-group'
```

Expected result: the last command lists every cluster with its site.

> **TIP** Without sites, EGS still deploys the model and takes the clusters in name order.

### Step 9 – Deploy an AI gateway

_Where: Browser, EGS Serverless UI_

1. In the left menu, open **EGS Serverless → AI Gateways** and click **Deploy AI gateway**.
2. Fill in the form:

   | Field | Value |
   |---|---|
   | Gateway name | For example `gw-1` (at most 53 characters) |
   | Cluster | The worker cluster of `<gateway-endpoint-domain>` in Step 2 |
   | Reserve a GPU | Not ticked (default). The gateway runs on CPU |

3. Click **Create AI Gateway**.
4. In the dialog **AI gateway gw-1 created**, copy the **Master key** and the **Gateway URL**, then click **Done**.

Expected result: within a few minutes, the **AI Gateways** list shows **Status** **Deployed** and the gateway URL.

> **WARNING** The master key is shown only once. If it is lost, use **Rotate master key** in the list. Applications that use the old key stop working about a minute later.

### Step 10 – Deploy a model from a tile

_Where: Browser, EGS Serverless UI_

1. Open **EGS Serverless → Bring Your Own Model → Inference Endpoints → Custom models** and delete the models that hold a GPU. Business critical needs a free GPU at both sites.
2. Open **Models**. Under **Custom Models**, click the deploy button on the tile **Llama 3.1 8B (AWQ)**.
3. Fill in the form:

   | Field | Value |
   |---|---|
   | Endpoint Name | For example `llama-1` (at most 22 characters) |
   | Service profile | Business critical: two sites with failover |
   | Link to AI gateway | `gw-1` |
   | Gateway model name | `llama` (filled in) |

4. Click **Deploy Model**. The UI opens **Inference Endpoints → Custom models** and the details of the model.

Expected result: within 5 to 10 minutes, **Status** is **Deployed** and the row shows **Business critical, 2 of 2 sites ready** and **Gateway: gw-1**. In the details, **Steps** lists the steps of the model and then of the router, and **Cluster Placement Decisions** shows one entry per cluster with its GPU request.

EGS deploys these parts:

| Part | Where |
|---|---|
| Model, first site | Namespace `llama-1-r1` on the Far Edge cluster |
| Model, second site | Namespace `llama-1-r2` on the Near Edge cluster |
| Model router and endpoint | Namespace `llama-1-r2`, next to the model of the second site |

> **IMPORTANT** Choose the AI gateway when you deploy. A model with a service profile cannot be linked to a gateway, or unlinked from it, later.

### Step 11 – Test the model router

_Where: Workstation_

Click the model name in **Custom models** and copy the **Endpoint URL** and the **API key**. The endpoint is the model router. Send ten requests through it:

```bash
export ENDPOINT=<endpoint-url-without-the-trailing-slash>
read -s -p "API key: " API_KEY; echo
for i in $(seq 1 10); do
  curl -k -s -o /dev/null -w '%{http_code}\n' --request POST --url "$ENDPOINT/v1/chat/completions" \
    --header "Authorization: Bearer $API_KEY" \
    --header 'Content-Type: application/json' \
    --data '{"model":"llama","messages":[{"role":"user","content":"Say hello in one sentence."}],"max_tokens":50}'
done
```

Expected result: ten lines with `200`.

Then ask the router which sites it uses:

```bash
curl -k -s --url "$ENDPOINT/metrics" --header "Authorization: Bearer $API_KEY" | \
  grep -E '^vllm:(healthy_pods_total|request_latency_seconds_count)'
```

Expected result: two `vllm:healthy_pods_total` lines with the value `1.0`, one per site, and two `vllm:request_latency_seconds_count` lines whose values add up to the requests sent.

> **TIP** A site that fails is missing from `vllm:healthy_pods_total`. The router then sends every request to the other site, and the row in the UI shows **1 of 2 sites ready**.

### Step 12 – Test the AI gateway

_Where: Workstation_

Call the same model through the AI gateway, with the gateway URL and the master key from Step 9:

```bash
export GATEWAY=<gateway-url-without-the-trailing-slash>
read -s -p "Master key: " MASTER_KEY; echo
curl -k --request GET --url "$GATEWAY/v1/models" \
  --header "Authorization: Bearer $MASTER_KEY"
curl -k --request POST --url "$GATEWAY/v1/chat/completions" \
  --header "Authorization: Bearer $MASTER_KEY" \
  --header 'Content-Type: application/json' \
  --data '{"model":"llama","messages":[{"role":"user","content":"Say hello in one sentence."}],"max_tokens":50}'
```

Expected result: the first command lists the model `llama`, and the second returns a reply in the `choices` field.

> **TIP** The gateway calls the model router, so requests sent through the gateway are spread over the two sites as well. Repeat the second command of Step 11 to see the counts grow.

### Step 13 – Deploy a custom model

_Where: Browser, EGS Serverless UI_

Use this way for a model that has no tile. You supply the manifests; EGS adds the service profile, the model router and the endpoint. The example deploys TinyLlama at two sites.

1. Open **Inference Endpoints → Custom models** and delete the model from Step 10. Skip this if both sites have another free GPU.
2. In the left menu, open **EGS Serverless → Bring Your Own Model** and click **Deploy your own model**.
3. Fill in the form:

   | Field | Value |
   |---|---|
   | Endpoint Name | For example `tl-1` (at most 22 characters) |
   | Model Framework | Custom Model |
   | GPU Memory | 16GB |
   | Service profile | Business critical: two sites with failover. For one site, keep Business standard: single site |
   | Ingress | Ticked (default) |
   | Link to AI gateway | `gw-1` |
   | Gateway model name | `tinyllama` |

4. Under **Steps**, click **+ Add Step**. Type: **Manifest Resource**. Name: `llama-deployment`. Paste this manifest and click **Save Step**:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: tinyllama
  namespace: llama
  labels:
    app: tinyllama
spec:
  replicas: 1
  selector:
    matchLabels:
      app: tinyllama
  template:
    metadata:
      labels:
        app: tinyllama
    spec:
      containers:
        - name: vllm
          image: vllm/vllm-openai:v0.6.3
          args:
            - "--model=TinyLlama/TinyLlama-1.1B-Chat-v1.0"
            - "--served-model-name=tinyllama"
            - "--host=0.0.0.0"
            - "--port=8000"
            - "--max-model-len=2048"
            - "--gpu-memory-utilization=0.85"
            - "--dtype=half"
          env:
            - name: HF_HOME
              value: /cache
            - name: HOME
              value: /cache
            - name: NUMBA_CACHE_DIR
              value: /cache/numba
            - name: OUTLINES_CACHE_DIR
              value: /cache/outlines
            - name: VLLM_NO_USAGE_STATS
              value: "1"
          ports:
            - name: http
              containerPort: 8000
          readinessProbe:
            httpGet:
              path: /health
              port: 8000
            initialDelaySeconds: 30
            periodSeconds: 10
            failureThreshold: 60
          resources:
            requests:
              cpu: "1"
              memory: 4Gi
            limits:
              cpu: "4"
              memory: 8Gi
              nvidia.com/gpu: 1
          volumeMounts:
            - name: cache
              mountPath: /cache
            - name: shm
              mountPath: /dev/shm
      volumes:
        - name: cache
          emptyDir: {}
        - name: shm
          emptyDir:
            medium: Memory
            sizeLimit: 1Gi
```

5. Click **+ Add Step** again. Type: **Manifest Resource**. Name: `llama-service`. Paste this manifest and click **Save Step**:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: tinyllama
  namespace: llama
spec:
  type: ClusterIP
  selector:
    app: tinyllama
  ports:
    - name: http
      port: 80
      targetPort: 8000
      protocol: TCP
```

6. Click **Create Inference Endpoint**.
7. Open **Inference Endpoints → Custom models**.

Expected result: within 5 to 10 minutes, **Status** is **Deployed** and the row shows **Business critical, 2 of 2 sites ready** and **Gateway: gw-1**.

> **IMPORTANT** Use a new namespace for every custom model (in both manifests), for example `llama-2` for the next one. EGS adds the site number to it: this model runs in `llama-r1` and `llama-r2`. The engine must be a vLLM container in a Deployment or StatefulSet manifest to get a router.

### Step 14 – Test the custom model

_Where: Workstation_

Click the model name in **Custom models** and copy the **Endpoint URL** and the **API key**. Call the model router, then the AI gateway:

```bash
export ENDPOINT=<endpoint-url-without-the-trailing-slash>
read -s -p "API key: " API_KEY; echo
curl -k --request POST --url "$ENDPOINT/v1/chat/completions" \
  --header "Authorization: Bearer $API_KEY" \
  --header 'Content-Type: application/json' \
  --data '{"model":"tinyllama","messages":[{"role":"user","content":"Say hello in one sentence."}],"max_tokens":50}'
curl -k --request POST --url "$GATEWAY/v1/chat/completions" \
  --header "Authorization: Bearer $MASTER_KEY" \
  --header 'Content-Type: application/json' \
  --data '{"model":"tinyllama","messages":[{"role":"user","content":"Say hello in one sentence."}],"max_tokens":50}'
```

Expected result: both commands return a reply in the `choices` field. The router check of Step 11 works for this model too.

> **TIP** `GATEWAY` and `MASTER_KEY` are the ones set in Step 12. The model name in the request is the name the engine serves, `tinyllama` in this manifest (`--served-model-name`).

## 4. After the upgrade

| Task | How |
|---|---|
| Upgrade again after a newer `git pull` | Repeat Steps 4 to 7 |
| Deploy a model at one site | In Step 10 or Step 13, choose **Business standard: single site**. The model and its router run in one namespace on one cluster |
| Delete a model | In **Custom models**, click the delete button of the model. EGS removes the model at every site and the router |
| Rotate the master key of an AI gateway | In **AI Gateways**, click **Rotate master key**. Keys issued by the gateway keep working |
| Delete an AI gateway | In **AI Gateways**, click **Delete AI gateway**. Tick **Also delete data** to remove its database. Otherwise a new gateway of the same name can reconnect to it |

## 5. Troubleshooting

#### Upgrade

| Symptom | Fix |
|---|---|
| `egs-gpr-manager` or `kubeslice-api-gw` stays in ContainerCreating after Step 4 | The ConfigMap `egs-endpoint-ca` does not exist. Do Step 3, or run Step 4 again without the `endpointCA` settings |
| Model endpoints of a cluster stop answering after Step 5 | The worker was upgraded without its two `aiops` values. Run Step 5 again for that cluster with both values |
| A `helm upgrade` ends with a timeout | Run `oc get pods` in the namespace of the release. ImagePullBackOff means the nodes can't reach `harbor.saas1.smart-scaler.io` on port 443. Then run the same command again |
| The left menu has no **AI Gateways** entry | EGS Serverless was not upgraded, or the browser shows a cached page. Do Step 6, then sign in again |

#### AI gateway and model router

Start with `oc -n <namespace>-r1 get pods,events` on the first site and `oc -n <namespace>-r2 get pods,events` on the second. `<namespace>` is the endpoint name for a model deployed from a tile, and the namespace of the manifests for a custom model.

| Symptom | Fix |
|---|---|
| "Service profile business-critical runs the model on 2 clusters, and this workspace has 1 with a GPU that fits the request" | Free a GPU at the second site, or choose Business standard |
| The row stays **Pending** with **0 of 2 sites ready** | The model is still loading. Check the pods at both sites |
| The row shows **2 sites** without a ready count | The EGS API gateway does not trust the endpoint CA. Do Step 3, then Step 4 with the two `vllmRouter.endpointCA` settings |
| The model answers on its own URL, but the AI gateway returns 404 for it | gpr-manager does not trust the endpoint CA. Do Step 3, then Step 4 with `egs.gprManager.endpointCAConfigMap` |
| "configmaps is forbidden" when you create an AI gateway | The `egs-ui` release was not upgraded. Do Step 4 |
| The gateway URL has the wrong domain | Run Step 4 again with the right `<gateway-endpoint-domain>`, then delete and create the gateway again |
| "... name is used by the model's router" | An object in your manifest has the name of a router object. Rename it |
| Model pod **Pending** with the event Insufficient cpu | The GPU node has less than 1 free CPU. Free capacity on that node |
| Model pod **Pending** with the gate `egs.kubeslice.io/no-gprs` | No free GPU at that site yet. Check `oc -n kubeslice-avesha get gpr` |
| The model endpoint or `/metrics` returns 401 | API key missing or wrong. Copy it again from the details of the model |
| The AI gateway returns 401 | Master key missing or wrong. Rotate it in the **AI Gateways** list |

## 6. Reference

#### Service profiles

| Service profile | Sites | What EGS deploys |
|---|---|---|
| Business standard | 1 | One copy of the model and a router, in one namespace on one cluster |
| Business critical | 2 | One copy of the model per site and one router at the second site. A site that fails is left out until it answers again |

A model always has one endpoint URL and one API key. A workload that is not a vLLM engine gets no router and can only use Business standard.

#### Namespaces

| Deployed from | Namespace on the worker cluster |
|---|---|
| A tile under **Models** | The endpoint name with the site number: `<name>-r1`, `<name>-r2` |
| **Deploy your own model** | The namespace written in the manifests with the site number: `<namespace>-r1`, `<namespace>-r2` |
| Model router | The namespace of the model at the last site |
| AI gateway | A namespace of its own on the cluster chosen in Step 9 |

#### Values set in the upgrade

See the [Configuration Reference](Configuration-README.md#workload-endpoint-ai-gateway-and-model-router-values) for every value.

| Value | Meaning |
|---|---|
| `kubeslice.apigw.workloadEndpointDomain` (egs-ui) | Domain the URLs of AI gateways are composed with |
| `kubeslice.apigw.vllmRouter.endpointCAConfigMap`, `endpointCAKey` (egs-ui) | CA the EGS API gateway trusts when it asks a model router how many sites are ready |
| `egs.gprManager.endpointCAConfigMap` (egs-controller) | CA gpr-manager trusts when it registers a model with an AI gateway |
| `aiops.predictorIngressDomain` (egs-worker) | Base domain of the workload endpoints of that worker cluster |
| `aiops.predictorAuthUrl` (egs-worker) | URL the endpoint ingress of that worker cluster calls to check an API key |

## 7. Known limitations

1. **AI gateway link:** a model with a service profile is linked to an AI gateway only when it is deployed.
2. **AI gateway URLs** are composed with one endpoint domain. Deploy the gateways on the worker cluster of that domain.
3. **Deleting an AI gateway with its data** leaves an entry in Provisioning under Inference Endpoints → Inference models. Delete that entry.
4. **Site selection** checks GPU memory and GPU count only. A node without enough free CPU or memory leaves the model Pending.
5. **Catalog tiles:** models deployed from the Llama 3, Mistralai and Qwen tiles are listed under Custom models.
6. **Helm-installed engines:** a vLLM engine installed by a Helm step gets no router and can only use Business standard.
7. **The EGS installer** (`egs-installer.sh`) is not validated for this upgrade. Use the `helm upgrade` commands of section 2.
8. **Validation:** the upgrade and the tests were run on dell-poc only, with one model at two sites.
