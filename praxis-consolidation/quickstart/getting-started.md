# Getting Started — Praxis AI Gateway

**Status: proposed quick start for the consolidated gateway.** The flow is
aspirational — this describes the target experience, not a shipped
binary — but every step is grounded in something that already works today
(the upstream container image, the AI gateway CRDs, the key and
metering services, and an admin-CLI pattern proven in the field). What
does not hold yet is listed in [gaps.md](gaps.md) — not sprinkled through
this page.

**Core model:** one config model, two modes (standalone container; Kubernetes
via the operator) · CRDs for deployment lifecycle · business state via REST
(wrapped by a CLI) · consumer surface is OpenAI-compatible `/v1/*`.

Two personas live here: the **platform admin** (installs and wires the
gateway — §0–§1, the admin listener, network), and the **gateway admin**
(day-2: models, subscriptions/QoS, budgets, keys, metering — see
[gateway-admin.md](gateway-admin.md)). The AI engineer lives in §2.

The `praxis` CLI is a separate binary from the gateway — install it first
([§0](#0-install-the-cli)). The per-mode mapping between CLI, admin API and
CRs is in
[gateway-admin.md](gateway-admin.md#2-the-praxis-cli--one-tool-both-modes).
Naming is mapped onto today's upstream in [gaps.md](gaps.md#naming).

---

## 0. Install the CLI

Everywhere below, `praxis <verb> …` is the admin CLI — a thin, scriptable
wrapper over the gateway's admin REST API, working identically in standalone
and Kubernetes mode. Install it like any other CLI (it is a **separate
binary** from the gateway, with no dependency on it):

```bash
brew install praxis-proxy/tap/praxis        # macOS / Linuxbrew
# or grab the release binary for your platform from the praxis-ai releases page
praxis version
```

The CLI talks to the instance through a named context (server + credential):

```bash
praxis config use-context default   # created by `praxis init`, or by hand:
praxis config set-context default --server https://gateway.<domain> --ca-file ca.pem
```

---

## 1. Platform admin — configure and deploy it

### 1a. Standalone (no Kubernetes)

**1. Generate a config and start the gateway** — `praxis init` detects the
container runtime (podman or docker), writes a default `praxis-ai.yaml` and a
CLI context, then:

```bash
export OPENAI_API_KEY=sk-…
praxis init                    # writes praxis-ai.yaml + registers context "default"
praxis run                     # pulls the image, starts the gateway, waits for ready
praxis ready                   # hydrated ≥ 1 generation — safe to serve traffic
```

`praxis run` is a deliberate thin wrapper over `podman run` / `docker run`:
pinned image digest, the generated config mounted read-only, ports published
(consumer on `:8080`, private admin listener on `:8443`), `--env` pass-through.
Stop/upgrade/logs are the container runtime's own commands — the CLI does not
re-implement them.

`praxis run` starts **only the gateway container**. Core gateway standalone
has no metering or OTel Collector dependency: metering is an optional,
separate bundle (`praxis metering run`), wired afterwards with
`praxis metering attach`
([gateway-admin.md §1.4](gateway-admin.md#14-metering-and-budgets)).

`praxis init` writes a default `praxis-ai.yaml` — OpenAI-compatible routing,
the upstream key from the environment, no client-side credentials — which you
can then edit (reload is atomic for a running gateway; `praxis run` after
an edit picks the change up on restart):

```yaml
listeners:
  - name: ai                      # consumer surface (:8080)
    address: "0.0.0.0:8080"
    filter_chains: [gateway]
  - name: admin                   # admin/metrics surface (:8443, keep private)
    address: "0.0.0.0:8443"
    filter_chains: [admin]

filter_chains:
  - name: gateway
    filters:
      - filter: ai_operation
      - filter: model_to_provider        # client model id → upstream cluster
        fallback_upstream: openai
        models:
          - model: gpt-4o
            upstream: openai
            target_model: gpt-4o
            paths: ["/v1/chat/completions"]
      - filter: credential_injection      # gateway-side key; clients send none
        clusters:
          - name: openai
            header: Authorization
            env_var: OPENAI_API_KEY
            header_prefix: "Bearer "
      - filter: headers
        request_set: [{ name: Host, value: api.openai.com }]
      - filter: load_balancer
        clusters:
          - name: openai
            endpoints: ["api.openai.com:443"]
            tls: { sni: "api.openai.com" }
```

**2. First-run checks** — verify backends before touching anything else:

```bash
praxis health          # gateway backends reachable (metering only if attached)?
```

**3. State storage.** Chat completions need nothing. Add Postgres (or SQLite)
when you enable stateful features (Responses/Conversations) or want key and
budget state to survive restarts; without it, everything except those
features lives in the config file.

### 1a bis. Standalone in Kubernetes

The same standalone gateway also runs in Kubernetes as a plain Deployment —
gitops and restart semantics, no CRDs, no operator:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: praxis-ai
spec:
  replicas: 1
  selector: { matchLabels: { app: praxis-ai } }
  template:
    metadata: { labels: { app: praxis-ai } }
    spec:
      containers:
        - name: praxis-ai
          image: ghcr.io/praxis-proxy/ai:<version>   # linux/amd64
          args: ["-c", "/etc/praxis/praxis-ai.yaml"]
          env: [{ name: OPENAI_API_KEY, valueFrom: { secretKeyRef: { name: openai-key, key: key } } }]
          ports: [{ containerPort: 8080 }, { containerPort: 8443 }]   # consumer, admin
          readinessProbe: { httpGet: { path: /health, port: 8443 } }
          livenessProbe:  { httpGet: { path: /health, port: 8443 } }
          volumeMounts: [{ name: config, mountPath: /etc/praxis, readOnly: true }]
      volumes:
        - name: config
          configMap: { name: praxis-ai-config }
---
apiVersion: v1
kind: Service
metadata: { name: praxis-ai }
spec:
  selector: { app: praxis-ai }
  ports: [{ name: consumer, port: 8080, targetPort: 8080 }]
```

Config lives in `praxis-ai-config` (the `praxis-ai.yaml` from §1a); upstream
keys in Secrets. The admin listener is deliberately ClusterIP-only — reach it
with `kubectl port-forward svc/praxis-ai 8443` or publish it behind an mTLS
Ingress, then:

```bash
praxis config set-context k8s-standalone --server https://127.0.0.1:8443 --ca-file ca.pem
praxis config use-context k8s-standalone
praxis ready
```

The Deployment stays **single-container**: the metering bundle and its OTel
Collector are never injected as gateway sidecars
([gateway-admin.md §1.4](gateway-admin.md#14-metering-and-budgets)).

What this profile is **not**: no CRDs, no reconciliation, no status
conditions, no k8s RBAC/OIDC on the admin or consumer plane (static
credentials only — cluster-native authn means manual `identity/jwt` wiring,
not shipped behavior), no key issuance. It is the standalone gateway with
Kubernetes as its process supervisor — nothing more. Want CRDs and
SA-token auth? That is §1b.

---

### 1b. Kubernetes

**1. Install the platform** — the platform lifecycle is owned by the
operator (OLM/helm); the CLI deliberately does **not** install it. In the
reworked architecture praxis *is* the gateway — a Gateway API/Envoy layer is
optional, not required (praxis is not an ExtProc sidecar anymore). Install,
then point the CLI at the gateway it gave you:

```bash
# add --with-metering to either command to deploy the optional metering
# bundle (incl. its OTel Collector); the gateway Deployment stays
# single-container
./scripts/deploy.sh                 # RHOAI, operator-based (recommended)
./scripts/deploy.sh --operator-type odh
kubectl get aitenant praxis -n ai-tenants
kubectl get maastenantconfig default-tenant -n praxis-gateway
kubectl get gateway -n openshift-ingress praxis-default-gateway

CLUSTER_DOMAIN=$(kubectl get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
praxis config set-context gateway --server "https://gateway.${CLUSTER_DOMAIN}" --ca-file /path/to/ca.pem
praxis config use-context gateway
praxis ready                        # gateway hydrated and serving
```

**2. Scope a tenant** — the gateway configuration object for a team:

```yaml
apiVersion: gateway.praxis.dev/v1alpha1
kind: AITenant
metadata:
  name: team-a
---
apiVersion: gateway.praxis.dev/v1alpha1
kind: MaasTenantConfig
metadata:
  name: default-tenant
  namespace: ai-tenant-team-a
spec:
  apiTranslation:
    enabled: true    # required for Anthropic/Azure-style bindings
```

or with the CLI (renders the same CRs):

```bash
praxis tenants create team-a --api-translation --json
```

Models deployed into the tenant's namespace are served by the tenant's
gateway. Business state flows through the same shapes in both modes: the CRs
(and the key/catalog REST API in Kubernetes), the admin REST API (wrapped by
`praxis …`) in standalone. No praxis-specific lifecycle CRD — Kubernetes
mode is the same binary with controllers reconciling CRs into it.

Admin tasks continue in
[gateway-admin.md](gateway-admin.md) — models, subscriptions (access and QoS), metering.

---

## 2. AI engineer — get a key, call the gateway

**1. Get an API key.**

```bash
praxis keys create --name my-key --expires-in 90d --owner user:jdoe --json
# ✓ one-time display — write it to an owner-only file (0600), never logs
# the key is bound to your subscription; list/revoke/validate: praxis keys list|revoke|validate
```

**2. See what you can reach, then call it** (export the one-time key from step 1 as `KEY`):

```bash
curl -s "$GATEWAY/v1/models" \
  -H "Authorization: Bearer $KEY" | jq -r '.data[] | select(.ready==true).id'

curl -sS "$GATEWAY/v1/chat/completions" \
  -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"Summarize this RFC.\"}]}"
```

OpenAI SDKs work unchanged — point `base_url` at the gateway. Check your
usage/quota with `praxis quota me`.

**Errors:** `401` missing/expired key · `403` not entitled · `429` budget
exhausted · `503` not ready/hydrated · empty model list → registration not
`Ready`.

---

*Proposed 2026-02-19. This page describes the target experience;
[gaps.md](gaps.md) maps it onto what ships today. Anchor images, API groups
and CRD shapes to specific versions before shipping this doc.*
