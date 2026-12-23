# 🧪 AI Sandbox

Isolated sandboxes for AI agents, compatible with the E2B SDK. Off by default; the installer adds it
after the workers when `enable_install_sandbox: true`.

## Before you install

On every worker that will run sandboxes:

1. **A sandbox runtime.** Install gVisor and create the RuntimeClass `gvisor`. Templates that use Kata
   also need the RuntimeClass `kata-clh`, on nodes with `/dev/kvm`.
2. **Wildcard DNS**: `*.<sandbox_domain>` pointing at the worker's ingress load balancer.
3. **Wildcard certificate** for `*.<sandbox_domain>`, as a TLS Secret named `wildcard-sandbox-tls` in the
   namespace `agent-sandbox-system`. Create that namespace first if it does not exist. Let's Encrypt
   issues wildcards only over DNS-01.
4. **API server reachable from the controller cluster.** If the worker's kubeconfig points at a local
   address (`127.0.0.1`), set `api_server`.
5. **More inotify instances on every node.** Sandboxes use many, and at the Linux default of 128 the NSM
   manager crashes with "too many open files". The installer warns about nodes set below 512. On each:
   `echo 'fs.inotify.max_user_instances = 512' | sudo tee /etc/sysctl.d/99-egs-sandbox-inotify.conf && sudo sysctl --system`

The machine running the installer needs `openssl`, and access to GitHub for the agent-sandbox manifest
(or point `agent_sandbox_manifest` at a local copy).

## Configure

```yaml
enable_install_sandbox: true
egs_sandbox:
  agent_sandbox_manifest: "https://github.com/kubernetes-sigs/agent-sandbox/releases/download/v1.0.15/sandbox-with-extensions.yaml"
  workers:
    - name: "worker-1"                          # as in kubeslice_worker_egs
      sandbox_domain: "sandbox.worker-1.example.com"
      tolerations:
        - {key: kubeslice.io/egs, operator: Exists, effect: NoSchedule}
```

`egs-installer-config.yaml` lists every field.

- **EGS nodes are tainted.** The toleration above lets sandboxes run on them, so CPU sandboxes can then
  share nodes with GPU workloads. Remove it to keep sandboxes on untainted nodes.
- **Limits.** CPU and memory limits set on a workspace in EGS take precedence. GPUs and warm-pool size
  come from `manager.inline_values.config.quotas`.
- **Usage data** goes to the KubeTally PostgreSQL. The table is created automatically.

## What gets installed

| Where | What |
|---|---|
| Worker, `agent-sandbox-system` | agent-sandbox (if missing), sandbox router and its ingress |
| Worker, `egs-sandboxes` | Envoy egress gateway, and the sandboxes themselves |
| Worker, `egs-sandbox-gateways` | One gateway per workspace whose templates list in-cluster services (created by the manager) |
| Controller, `kubeslice-controller` | Sandbox Manager (release `egs-sandbox-manager`) |

The API gateway gets the Sandbox Manager's address and token when the installer also installs the UI
(`enable_install_ui: true`).

## Reaching models and services in a workspace

Sandboxes are not on the workspace's slice. To let one reach a service, add the service's name to the
template's egress allowlist, with the port unless it is 80 or 443:

- `llm.models.svc.cluster.local:8000`: a service in one of the workspace's namespaces on this cluster
- `llm.models.svc.slice.local:8000`: a service exported on the workspace's slice (single-network only)

Calls go through a gateway that serves only that workspace, over HTTP(S) and the proxy variables set in
the sandbox. If namespace isolation is on for the workspace, `svc.cluster.local` names return 503 until
you add `egs-sandbox-gateways` to the workspace's allowed namespaces. `svc.slice.local` names work
either way, because isolation does not cover the slice network.

## Check

```bash
kubectl -n kubeslice-controller get pods -l app=egs-sandbox-manager
kubectl -n agent-sandbox-system get pods,ingress
kubectl -n egs-sandboxes get pods
```

## Upgrade and uninstall

Run the installer again to upgrade; running sandboxes and tokens are kept. `egs-uninstall.sh` removes
the manager and the worker pieces, **including every running sandbox**. It leaves agent-sandbox and the
saved templates in place.
