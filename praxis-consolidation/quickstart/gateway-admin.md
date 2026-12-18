# AI Gateway Admin — Praxis AI Gateway

**Day-2 admin reference for the consolidated gateway** — the AI gateway
admin persona (models, subscriptions/QoS, budgets, keys, metering). The
platform admin's install guide is
[getting-started.md](getting-started.md); what is real vs
proposed is in [gaps.md](gaps.md). All flows work identically in standalone
and Kubernetes mode; each task shows both.

## 1. AI gateway admin — models, keys, access and metering

### 1.1 Register a model on an external provider

**Standalone** — the config file is the catalog. With the admin API,
registration becomes a REST call; with the CLI:

```bash
praxis models register --name prod/gpt-4o \
  --provider openai --endpoint api.openai.com \
  --credential-env OPENAI_API_KEY --json
praxis models list --json
```

or, static-file edition — the registration lives in `praxis-ai.yaml` (this is
the default config in [getting-started.md §1a](getting-started.md#1a-standalone-no-kubernetes)):

```yaml
      - filter: model_to_provider
        fallback_upstream: openai
        models:
          - model: gpt-4o
            upstream: openai
            target_model: gpt-4o
            paths: ["/v1/chat/completions"]
      - filter: credential_injection
        clusters:
          - name: openai
            header: Authorization
            env_var: OPENAI_API_KEY
            header_prefix: "Bearer "
      - filter: load_balancer
        clusters:
          - name: openai
            endpoints: ["api.openai.com:443"]
            tls: { sni: "api.openai.com" }
```

then reload the config; the model is live without any registration call.

**Kubernetes** — the CRD path.

Create the provider credential secret:

```bash
kubectl create secret generic openai-api-key -n llm --from-file=api-key=key.txt
```

Apply the provider, the model, and the catalog registration as one manifest
(e.g. `external-model.yaml`):

```yaml
apiVersion: gateway.praxis.dev/v1alpha1
kind: ExternalProvider
metadata: { name: openai, namespace: llm }
spec:
  provider: openai
  endpoint: api.openai.com
  auth: { type: apikey, secretRef: { name: openai-api-key } }
---
apiVersion: gateway.praxis.dev/v1alpha1
kind: ExternalModel
metadata: { name: gpt-4o, namespace: llm }
spec:
  externalProviderRefs:
    - ref: { name: openai }
      targetModel: gpt-4o
      apiFormat: openai-chat
      path: /v1/chat/completions
---
apiVersion: gateway.praxis.dev/v1alpha1
kind: MaaSModelRef
metadata: { name: gpt-4o, namespace: llm }
spec:
  modelRef: { kind: ExternalModel, name: gpt-4o }
```

```bash
kubectl apply -f external-model.yaml
kubectl get maasmodelref -n llm     # PHASE → Ready
```

or with the CLI (renders the same CRs):

```bash
praxis models register --kind external --name gpt-4o \
  --provider openai --endpoint api.openai.com \
  --credential-secret openai-api-key \
  --api-format openai-chat --target-model gpt-4o --json
```

The controller compiles this into gateway routes + praxis ExtProc
configuration — provider selection, credential injection, request rewriting.

### 1.2 Register a local model

**Standalone** — run the backend yourself (vLLM, llm-d, llama.cpp, a
simulator), then register the endpoint:

```bash
praxis models register --name prod/llama-3-70b --kind local \
  --endpoint http://llama.internal:11434/v1 --json
praxis models list --json
```

or, static-file edition — the same registration in `praxis-ai.yaml`.
**Single fixed backend** (llama.cpp / vLLM / simulator / one VM):

```yaml
      - filter: model_to_provider
        fallback_upstream: llama-3-70b
        models:
          - model: llama-3-70b
            upstream: llama-3-70b
            target_model: llama-3-70b
            paths: ["/v1/chat/completions"]
      - filter: load_balancer
        clusters:
          - name: llama-3-70b
            endpoints: ["llama.internal:11434"]
```

**llm-d (multiple workers, EPP picks)** — not `load_balancer`: the llm-d
Endpoint Picker makes the worker decision, and praxis calls it through the
`ext_proc` filter (requires the `llmd-ext-proc` build feature), then routes
to the endpoint the picker returns:

```yaml
      - filter: model_to_header
        header: X-Gateway-Model-Name            # gateway-owned, from the body
      - filter: headers
        request_remove:                         # strip client spoof of internal headers
          - x-gateway-base-model-name
          - x-gateway-inference-objective
          - x-llm-d-inference-objective
          - x-gateway-model-name-rewrite
          - x-llm-d-model-name-rewrite
      - filter: ext_proc                        # the llm-d EPP
        target: "http://epp.llm-d.svc:9001"
        defer_request_processing: true
        endpoint_picker_protocol: true
        message_timeout_ms: 5000
        processing_mode:
          request_body_mode: full_duplex_streamed
          response_header_mode: send
          response_body_mode: full_duplex_streamed
      - filter: endpoint_selector
        source_header: x-gateway-destination-endpoint
        required: true
        status_on_required_failure: 503
        strip_header: true
```

The picker sees the inference headers (`X-Gateway-Model-Name`, objective /
rewrite headers, request metadata) and returns the worker endpoint; praxis
forwards there. Worker-level scheduling (KV-cache, locality) belongs to the
EPP, never to praxis. Then reload the config; the model is live without any
registration call.

**Kubernetes** — apply the workload (LLMInferenceService), then the
registration (MaaSModelRef).

Workload (`local-model.yaml`, simulator shown; GPU/vLLM samples are the same
shape with a real model server):

```yaml
apiVersion: serving.kserve.io/v1alpha1
kind: LLMInferenceService
metadata:
  name: simulated
  namespace: llm
spec:
  model:
    uri: hf://placeholder/no-model
    name: facebook/opt-125m
  storageInitializer:
    enabled: false
  replicas: 1
  router:
    route: {}
    gateway:
      refs:
        - name: praxis-default-gateway      # route through the AI gateway
          namespace: openshift-ingress
  template:
    containers:
      - name: main
        image: ghcr.io/llm-d/llm-d-inference-sim:v0.12.0
        args: ["--port", "8000", "--model", "facebook/opt-125m", "--mode", "random"]
```

Registration (`model-ref.yaml`):

```yaml
apiVersion: gateway.praxis.dev/v1alpha1
kind: MaaSModelRef
metadata:
  name: facebook-opt-125m-simulated
  namespace: llm
spec:
  modelRef:
    kind: LLMInferenceService
    name: simulated
```

```bash
kubectl apply -f local-model.yaml            # the workload
kubectl apply -f model-ref.yaml              # registration (manifest above)
kubectl get maasmodelref -n llm -o wide      # PHASE=Ready, ENDPOINT set
```

or with the CLI (same registration):

```bash
praxis models register --kind local --name facebook-opt-125m-simulated \
  --workload llminferenceservice/simulated --namespace llm --json
```

Start the model server with `--enable-force-include-usage`, or token limits
and usage reporting silently degrade.

### 1.3 Subscription: model access and QoS

A subscription binds an owner (group or user set) to models with **QoS
limits** — token-per-window rate limits that keep noisy neighbors fair. Not
a budget: nothing here denominates spend; for dollar-denominated limits see
[§1.5 Setting budgets](#15-setting-budgets).

**Standalone** — QoS rules live in the config (`token_rate_limit` filter,
per-identity/per-model rules); with the admin API, they become addressable
state:

```bash
praxis subscriptions create prod/team-a-inference \
  --owner org:0f1b2c3e --model gpt-4o --token-limit "1M/24h" --json
praxis subscriptions list --json
```

**Kubernetes** — group→model binding + per-group rate limits, from your CRs
(`subscription.yaml`, `auth-policy.yaml`):

```yaml
apiVersion: gateway.praxis.dev/v1alpha1
kind: MaaSSubscription
metadata:
  name: team-a-simulator
  namespace: praxis-gateway
spec:
  owner:
    groups: [{ name: team-a }]
  modelRefs:
    - name: facebook-opt-125m-simulated
      namespace: llm
      tokenRateLimits:
        - { limit: 1000, window: 1m }
  priority: 10
---
apiVersion: gateway.praxis.dev/v1alpha1
kind: MaaSAuthPolicy
metadata:
  name: team-a-simulator-access
  namespace: praxis-gateway
spec:
  modelRefs:
    - name: facebook-opt-125m-simulated
      namespace: llm
  subjects:
    groups: [{ name: team-a }]
```

```bash
kubectl apply -f subscription.yaml -f auth-policy.yaml
kubectl get maassubscription,tokenratelimitpolicy,authpolicy -A
```

or with the CLI (renders the same pair of CRs):

```bash
praxis subscriptions create prod/team-a-simulator \
  --group team-a --model facebook-opt-125m-simulated \
  --token-limit "1000/1m" --priority 10 --allow-group team-a --json
```

Spend budgets are metered admission control — see [§1.4](#14-metering-and-budgets), and set one in [§1.5](#15-setting-budgets).

### 1.4 Metering and budgets

Token limits stop abuse; metered admission stops spend (see [§1.5](#15-setting-budgets) to set one). Metering is a
first-class praxis component: a service (gateway books usage into it, budgets
are enforced against it), an admin UI, and CLI/REST access. The install differs
by mode; everything after wiring is identical.

**Standalone**

**1. Start it** — same pattern as the gateway: a thin runtime wrapper, not an
installer (Postgres keeps the append-only ledger; skip if you already run one):

```bash
praxis metering run    # runtime detect → pull image → start metering + UI, wait healthy
```

Under the hood it is the equivalent of:

```bash
podman run -d --name praxis-metering \
  --publish 127.0.0.1:9090:9090 \
  --publish 127.0.0.1:3000:3000 \
  -e METERING_DATABASE_URL=postgres://metering:metering@host.containers.internal:5432/metering \
  -e METERING_BOOTSTRAP_TOKEN=$(openssl rand -hex 32) \
  ghcr.io/praxis-proxy/praxis-metering:<version>
```

The bootstrap token is for first login only (create your admin principal from
it in the UI, then it is dead). Schema is provisioned on first start against
an empty database.

**2. Nothing to opt in to** — metering is global once the bundle is
installed (ADR decision: no per-tenant switch). The bundle gives the gateway
what it needs: a Redis read endpoint (admission flags, read-only shared
credential) and an OTEL collector endpoint for usage logs. `praxis init` /
`praxis run` pick these up automatically when the bundle is on the same
host; otherwise point the gateway at them:

```bash
praxis metering attach --redis redis://127.0.0.1:6379 --collector http://127.0.0.1:4318 --json
```

(Kubernetes: the operator sets both in the gateway config — the CLI never
touches the ConfigMap, and there is no filter to write: the admission read
is inside praxis via the admission crate.)

**3. Verify** — metering is answering and the budget shows up:

```bash
praxis quota me --json
```

**Kubernetes**

**1. Install it** — metering ships **inside the platform bundle** (installed
by the same operator as the gateway, not via the CLI, not a one-off helm you
babysit; proposal-shape flag — see gaps.md):

```bash
./scripts/deploy.sh --with-metering        # RHOAI, operator-based
kubectl get pods -n praxis-metering        # metering API + UI, created by the operator
```

**2. No opt-in** — metering is global: every tenant of the bundle is metered;
there is no per-tenant switch. The operator renders the metering wiring into
the gateway config, exactly as it renders model routes — the CLI never
touches the ConfigMap. Per-tenant annotations may only override failure
policy and timeout.

**3. Verify** — with the CLI pointed at the gateway (quickstart §1b):

```bash
praxis quota me --json
```

**The request flow, either mode** (ADR pipeline):

1. **Admission** — Praxis resolves identity (user/groups/org/tenant), then
   reads the admission flags from Redis via the admission crate — one bulk
   read, folded most-restrictive. No meter in the hot path. Hard deny →
   HTTP 429; soft over → the request proceeds with `x-praxis-over-budget: true`.
2. **Usage emit** — after the response, praxis emits an OTEL Log with
   identity, resource and usage keys. The OTEL Collector forwards it to Loki
   (audit) and to the Metering Service as a CloudEvent (idempotent by
   event `id`).
3. **Accounting** — the Metering Service prices the event against the rate
   valid at `event.time`, writes the ledger (`usage` + per-charge
   `usage_charges`, `ON CONFLICT DO NOTHING`), recomputes the admission
   flags for affected identities, and writes Redis (only on change).
   Wallet/ledger truth stays in the Metering Service — Praxis enforces
   flags, it never evaluates policies or balances.

**Failure modes:** the metering plane is cost control, not a security
boundary — default failure policy is **fail-open** (an outage must not take
down inference) with alerting on flag staleness and event lag; set
`fail_open: false` only if you want budgets treated as hard denies. Unknown
provider pricing → usage booked at $0 into a quarantine ledger, visible in
the UI under "unpriced"; hard deny → 429; token limit hit first → 429 as
usual (token limits are enforced in the gateway, independent of metering).

**UI** — `http://localhost:3000` standalone; `https://metering.<cluster-domain>`
in Kubernetes behind the cluster's SSO boundary. What lives there: per-tenant
spend vs budget (burn-down), spend by model, top consumers, per-key usage,
ledger search by request id, the pricing-table view, and read-only share
links for finance. Budget edits happen in the UI or via `praxis budget`;
every change lands in the audit log.

---

### 1.5 Setting budgets

Budgets are denominated in **Budget Units (BU)** — a currency-agnostic unit;
raters/providers price tokens in BU, and a currency view lives in the reports,
not in the ledger. A budget is a ledger object; a **budget policy** binds a
subject to a budget with a rate. Budgets attach to identities, not catalog
objects: `tenant` (shared pool, the default), `group` (team-shared), `user`
(individual), `organization`. Identical in both modes:

```bash
# Tenant scope (the default) — shared pool for everything the tenant owns
praxis budget set --tenant acme-corp --limit 500 --period P1M --json

# Group scope — a shared pool for a team (org-qualified name restricts to one org)
praxis budget set --group research/data-scientists --limit 100 --period P1M --json

# User scope — an individual allowance under that group/tenant
praxis budget set --user alice --limit 25 --period P1M --json

praxis budget get --tenant acme-corp --json   # limit + spend this period
praxis quota me --json                        # what *you* have left
```

Composition: praxis bulk-reads the flags for every applicable identity
(user, groups, org, tenant) and applies the most restrictive outcome —
`deny` > `over` > `allow`. Subjects with no policy are allowed (set the
tenant catch-all if you want default-deny). Subscription QoS (token/window,
§1.3) is orthogonal and always on. Note: a BudgetPolicy↔Subscription link is
an open ADR question — today, scope budgets by subject, not by subscription.

At 100% of the binding scope the next request is denied before provider
dispatch: HTTP 429. Soft budgets forward with `x-praxis-over-budget: true`
(the `over` flag). Retune anytime with `praxis budget set`
(takes effect on the next flag recompute, no restart).

**Check spend** — CLI or UI, identical in both modes:

```bash
praxis usage report --tenant acme-corp --since 7d --json   # spend, tokens, top models
praxis quota me --json                             # your remaining budget
```

---

## 2. The `praxis` CLI — one tool, both modes

The CLI is a separate binary from the gateway and the admin surface for
both deployments: same commands, same `praxis` admin API underneath, same
`--json` output. Mode comes from a context (`praxis config use-context`) —
`server` + credential for standalone, kubeconfig-derived routing for
Kubernetes. (Shape reference, not an equivalent: [enmaas-cli](https://github.com/redhat-et/enmaas-cli).) Platform lifecycle is **not** in the CLI: standalone is
`praxis init` + `praxis run` (thin wrappers over the container runtime,
§1a of the quickstart); Kubernetes is the operator/OLM.

| Command | Standalone | Kubernetes |
|---|---|---|
| `praxis init` / `praxis run` | runtime detect → default config + context → pinned-digest `podman run`, wait ready | not applicable — OLM/operator owns lifecycle |
| `praxis metering run` | same wrapper for the metering + redis bundles (+ UI port) | not applicable — bundled in the platform install |
| `praxis metering attach` | point gateway at Redis + OTEL collector (or auto-detect with `praxis init`) | not applicable — the operator wires the gateway config |
| `praxis health` · `praxis ready` | `GET /health` · `GET /ready` on the private admin listener (`:8443`) | same endpoints on the gateway admin listener; coarse signal: CR status |
| `praxis models list` | `GET /admin/v1/catalog` — everything registered, either mode | same endpoint on the gateway admin listener; `MaaSModelRef` phase alongside for registration health |
| `praxis models register --kind external …` | `POST /admin/v1/catalog` + write-only credential API | `ExternalProvider` + `ExternalModel` + `MaaSModelRef` CRs; applied via the gateway's config push |
| `praxis models register --kind local …` | `POST /admin/v1/catalog` | KServe `LLMInferenceService` (workload) + praxis CR `MaaSModelRef` (registration) |
| `praxis subscriptions create/list` | `/admin/v1/subscriptions*` (access + QoS limits) | praxis CRs: `MaaSSubscription` + `MaaSAuthPolicy`; applied via the gateway's config push |
| `praxis keys create/list/revoke/validate` | `/admin/v1/keys*` | `/admin/v1/keys*` (key ↔ one subscription) |
| `praxis quota me` | metering API `/usage/me` (self-scoped) | metering API `/usage/me` |
| `praxis guardrails attach …` | guardrail config + reload — standalone chains | the `AIGuardrail` attachment CRs, rendered by the CLI |
| `praxis mcp register …` / `virtual-server create` | MCP broker stanzas in the config file + reload | the MCP CRs (`MCPServerRegistration`, `MCPVirtualServer`), rendered by the CLI |
| `praxis budget get/set` | metering API `/budgets*` (budget + budget-policy) | metering API `/budgets*` |
| `praxis usage report` | metering API `/usage*` | metering API `/usage*` |

## 3. Operations — upgrade and rollback (short)

- **Upgrade the gateway**: standalone — bump the image digest in the run
  command (one line) and restart; k8s — the operator/OLM channel bumps the
  operand, never hand-applied. Config reload is atomic; an invalid config is
  rejected at validation (non-zero exit, never applied), the last-good
  pipeline keeps serving. In-flight streaming requests complete on the old
  pipeline.
- **Upgrade metering**: the Metering Service migrates its schema on start
  (additive changes only; `usage` is append-only, so rollback never touches
  ledger data). Snapshot the metering Postgres before a version bump;
  re-deploy the previous image if migration fails; the admission plane
  degrades to fail-open (or fail-closed, if you set it), never to corruption.
- **Rollback**: standalone — revert the digest (and `git revert` the config,
  reload). K8s — pin the CR/operand to the previous version; the operator
  reports progress on the CR status. Budgets and usage need no rollback:
  flags recompute from the ledger on reconnect; event redelivery is
  idempotent by `cloud_event_id`.
- **Blast radius**: config mistakes are scoped per tenant in k8s (the
  controller renders per-tenant routes); standalone — everything is one
  config file, so validate in CI (`praxis-ai --validate`) before reload.

---

*Admin reference, 2026-02-19. Proposed — see [gaps.md](gaps.md).*
