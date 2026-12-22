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

**Kubernetes** — group→model binding + per-group rate limits, from one CR
(`subscription.yaml`). One subscription binds the group to the model and is the
sole authorization source — the separate `MaaSAuthPolicy` is deprecated
([ODH ADR-MAAS-0002](https://github.com/opendatahub-io/architecture-decision-records/pull/178)):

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
```

```bash
kubectl apply -f subscription.yaml
kubectl get maassubscription -A
```

or with the CLI (renders the same CR):

```bash
praxis subscriptions create prod/team-a-simulator \
  --group team-a --model facebook-opt-125m-simulated \
  --token-limit "1000/1m" --priority 10 --allow-group team-a --json
```

Spend budgets are metered admission control — see [§1.4](#14-metering-and-budgets), and set one in [§1.5](#15-setting-budgets).

### 1.4 Metering and budgets

Token limits stop abuse; metered admission stops spend (see [§1.5](#15-setting-budgets) to set one). Metering is a
first-class praxis component: the accounting system of record (the gateway
books usage into it, budgets are enforced against it), an admin UI, and
CLI/REST access. The install differs by mode; everything after wiring is
identical.

**Standalone**

**1. Start it** — same pattern as the gateway: a thin runtime wrapper, not an
installer. `praxis metering run` starts the optional metering bundle as
separate processes/containers: the metering API + UI, the OTel Collector, and
PostgreSQL/Redis unless you point it at configured connections:

```bash
praxis metering run    # runtime detect → pull image → start bundle, wait healthy
                       # API :9090 · UI :3000 · OTLP :4318
```

Under the hood it is the equivalent of (abridged; Postgres/Redis containers
are added when no connection URLs are configured):

```bash
podman run -d --name praxis-metering \
  --publish 127.0.0.1:9090:9090 \
  --publish 127.0.0.1:3000:3000 \
  -e METERING_DATABASE_URL=postgres://metering:metering@praxis-metering-db:5432/metering \
  -e METERING_REDIS_URL=redis://praxis-metering-redis:6379 \
  -e METERING_BOOTSTRAP_TOKEN=$(openssl rand -hex 32) \
  ghcr.io/praxis-proxy/praxis-metering:<version>

podman run -d --name praxis-metering-collector \
  --publish 127.0.0.1:4318:4318 \
  -v praxis-metering-queue:/var/lib/otelcol \
  ghcr.io/praxis-proxy/praxis-metering:<version> \
  /usr/local/bin/praxis-otelcol --config /etc/praxis-metering/collector.yaml
```

The collector is a **separate process/container**, never embedded in the
metering binary; reusing the same image with a different entrypoint is fine.
It is also never a gateway sidecar. The bootstrap token is for first login
only (create your admin principal from it in the UI, then it is dead). Schema
is provisioned on first start against an empty database.

**2. Wire the gateway** — metering is global once the bundle is installed
(ADR decision: no per-tenant switch). `praxis metering attach` writes the
only two gateway-side settings: one OTLP usage endpoint (the collector) and
the Redis admission read (read-only shared credential):

```bash
praxis metering attach --collector http://127.0.0.1:4318 --redis redis://127.0.0.1:6379 --json
```

`praxis run` does not discover or depend on the bundle; it starts only the
gateway. There is no gateway Loki endpoint and no direct CloudEvent export.
(Kubernetes: the operator sets the same two values in the gateway config —
the CLI never touches the ConfigMap, and there is no filter to write: the
admission read is inside praxis via the admission crate.)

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
kubectl get pods -n praxis-metering        # metering API + UI + OTel Collector
```

`--with-metering` deploys the metering bundle **including the OTel
Collector**, which runs as its own Deployment/process with a durable queue
volume (PVC). The collector is never embedded in the metering binary and
never injected into the gateway: the gateway Deployment remains
single-container.

**2. No opt-in** — metering is global: every tenant of the bundle is metered;
there is no per-tenant switch. The operator wires only two things into the
gateway config: the OTLP usage endpoint and the Redis admission read
credential. There are no EnvoyFilters, no Envoy access-log pipeline, and no
`external_metering` filter. Per-tenant annotations may only override failure
policy and timeout.

Tenant identity must survive the collector hop. Preserve per-tenant collector
identity/credentials where isolation requires it; a shared collector is only
acceptable with authenticated tenant derivation from the OTLP request/resource
— it is not equivalent to per-tenant collectors by default.

**3. Verify** — with the CLI pointed at the gateway (quickstart §1b):

```bash
praxis quota me --json
```

**The request flow, either mode** (single-write proposal; see the ADR-delta
note below):

Praxis → collector durable intake → CloudEvent → Metering Service →
PostgreSQL commit → post-commit audit projection → collector audit pipeline →
Loki.

1. **Admission** — Praxis resolves identity (user/groups/org/tenant), then
   reads the admission flags from Redis via the admission crate — one bulk
   read, folded most-restrictive. No meter in the hot path. Hard deny →
   HTTP 429; soft over → the request proceeds with `x-praxis-over-budget: true`.
2. **Usage emit** — after the response, praxis emits **exactly one** OTLP
   usage record per completed request to the configured collector endpoint. There is no direct
   `external_metering` CloudEvent path and no direct Loki exporter in the
   gateway.
3. **Durable intake + accounting** — the collector durably enqueues the
   record, then delivers it to the Metering Service as a CloudEvent. The
   Metering Service is the accounting system of record: it prices the event
   against the rate valid at `event.time`, commits the ledger in PostgreSQL
   (`usage` + per-charge `usage_charges`, `ON CONFLICT DO NOTHING`),
   recomputes the admission flags for affected identities, and writes Redis
   (only on change). Stable event IDs make redelivery idempotent.
   Wallet/ledger truth stays in the Metering Service — Praxis enforces
   flags, it never evaluates policies or balances.
4. **Post-commit audit projection** — only after the PostgreSQL commit does
   the Metering Service expose the audit projection; the collector's audit
   pipeline reads that projection and writes Loki. There is **no independent
   pre-commit collector-to-Loki fan-out**. The audit stream is replayable
   from the committed ledger/projection. Metering and Loki are not atomic:
   metering can commit while Loki lags; there is no both-or-neither guarantee
   across the two.

**ADR delta:** this single-write ordering and the collector packaging above
are proposals, not claims about what the approved Tokenomics ADR already
says. They require an ADR erratum before they can be treated as approved
design; see [gaps.md](gaps.md#metering--budgets).

**Failure modes:** the metering plane is cost control, not a security
boundary — default failure policy is **fail-open** (an outage must not take
down inference) with alerting on flag staleness and event lag; set
`fail_open: false` only if you want budgets treated as hard denies.

- **Metering down** — the collector buffers usage in its durable queue; there
  is no PostgreSQL commit and therefore no Loki audit; inference continues
  and admission flags go stale (alert on both).
- **Loki down** — metering still commits and updates flags; the post-commit
  audit projection retries until Loki recovers.
- **Collector down** — no usage ingestion and no audit; inference continues.
  There is no direct fallback path from the gateway.
- **Redis down** — apply the configured fail-open/fail-closed policy; flags
  reconcile from the ledger after recovery.
- Unknown provider pricing → usage booked at $0 into a quarantine ledger,
  visible in the UI under "unpriced"; hard deny → 429; token limit hit first
  → 429 as usual (token limits are enforced in the gateway, independent of
  metering).

The collector's intake queue must be durable (a durable volume/PVC in
Kubernetes); alert on queue depth/oldest-entry age, commit lag and audit lag.
Never run the legacy `external_metering` path alongside OTLP usage emission —
that would double-count. `external_metering` is present-day legacy, not the
target design ([gaps.md](gaps.md#metering--budgets)).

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
| `praxis metering run` | starts metering API/UI + OTel Collector + Postgres/Redis (or configured connections) as separate processes/containers | not applicable — bundled by `--with-metering` |
| `praxis metering attach` | writes the one OTLP usage endpoint + Redis admission read; no gateway Loki/CloudEvent path | not applicable — the operator wires only the OTLP endpoint + Redis read credential |
| `praxis health` · `praxis ready` | `GET /health` · `GET /ready` on the private admin listener (`:8443`) | same endpoints on the gateway admin listener; coarse signal: CR status |
| `praxis models list` | `GET /admin/v1/catalog` — everything registered, either mode | same endpoint on the gateway admin listener; `MaaSModelRef` phase alongside for registration health |
| `praxis models register --kind external …` | `POST /admin/v1/catalog` + write-only credential API | `ExternalProvider` + `ExternalModel` + `MaaSModelRef` CRs; applied via the gateway's config push |
| `praxis models register --kind local …` | `POST /admin/v1/catalog` | KServe `LLMInferenceService` (workload) + praxis CR `MaaSModelRef` (registration) |
| `praxis subscriptions create/list` | `/admin/v1/subscriptions*` (access + QoS limits) | praxis CR: `MaaSSubscription` (sole authz source; MaaSAuthPolicy deprecated); applied via the gateway's config push |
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
  ledger data). Drain the collector's durable queue before the upgrade
  (pause intake, wait for commit + audit projection), keep the queue PVC, and
  resume after the new version is healthy. Snapshot the metering Postgres
  before a version bump; re-deploy the previous image if migration fails;
  the admission plane degrades to fail-open (or fail-closed, if you set it),
  never to corruption.
- **Rollback**: standalone — revert the digest (and `git revert` the config,
  reload). K8s — pin the CR/operand to the previous version; the operator
  reports progress on the CR status. Budgets and usage need no rollback:
  flags recompute from the ledger on reconnect; event redelivery is
  idempotent by the stable event `id` (`cloud_event_id`).
- **Blast radius**: config mistakes are scoped per tenant in k8s (the
  controller renders per-tenant routes); standalone — everything is one
  config file, so validate in CI (`praxis-ai --validate`) before reload.

---

*Admin reference, 2026-02-19. Proposed — see [gaps.md](gaps.md).*
