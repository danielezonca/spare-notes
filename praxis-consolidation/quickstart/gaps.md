# Gaps — Praxis AI Gateway proposal

**What this proposal assumes that does not exist yet** — kept out of the
walkthrough ([getting-started.md](getting-started.md)) and
the admin reference ([gateway-admin.md](gateway-admin.md)). This file is
the single, self-contained list of open items.

## Naming

This proposal uses Praxis AI gateway naming throughout — API group
`gateway.praxis.dev/v1alpha1`, resources (`praxis-default-gateway`,
`praxis-gateway` namespace, `praxis` default tenant), the `praxis-api`
key/catalog path, and the `praxis-system/` sample layout. CRD kinds keep
today's names for clarity (`MaaSModelRef`, `MaaSSubscription`,
`MaasTenantConfig`, `AITenant`, `ExternalProvider`,
`ExternalModel`; upstream `MaaSAuthPolicy` is deprecated in favor of
`MaaSSubscription`
([ODH-ADR-MAAS-0002](https://github.com/opendatahub-io/architecture-decision-records/pull/178)),
and the proposal follows that consolidation). Renames are the proposal's prerogative: upstream today
these live under `maas.opendatahub.io` / `inference.opendatahub.io`, as
`maas-default-gateway`, the `models-as-a-service` namespace, and
`/maas-api/v1/*`.

## How to read this page

Each gap is tagged: **`[unbuilt]`** — nothing exists today · **`[partial]`** —
exists but experimental/forked/transition-only · **`[open]`** — semantics
undecided. Priority: **P0** = directly retires the product↔EnMaaS split-brain
(logic moves into praxis core) · **P1** = needed for the consolidated
experience to ship · **P2** = valuable, not blocking. Delivery order is out of
scope for this file.

Effort tags are **relative** (mirroring the plan's PR-sized breakdown), not
time estimates:

| Tag | Meaning | Rule of thumb | Examples in this file |
|---|---|---|---|
| **S** | one focused PR, no cross-team review | fits in a single review cycle; nothing blocked by it | bootstrap credential, `/v1/tenants` |
| **M** | one substantial PR or a small, well-understood change | single PR, normal review, no one-way doors | standalone key lane, Loki proxy hardening |
| **L** | multiple chained PRs *or* one PR carrying a one-way door / security gate | review cycle(s) with explicit gate | entity CRUD write path, catalog/secrets write API |
| **XL** | a phase or cross-phase program (multi-PR, multi-repo) | spans several PRs and at least one review/sequencing gate | metering pipeline, entitlement types+evaluator, EnMaaS cutover |

## Gaps

### Platform & tooling

- `[P1 · L] [unbuilt]` The `praxis` CLI itself — including `init` and the standalone-scoped
  `run` (a thin runtime wrapper, deliberately not a general installer).
  Kubernetes install stays with the operator/OLM; there is no `praxis deploy`
  in the proposal. Shape reference, not an equivalent:
  [enmaas-cli](https://github.com/redhat-et/enmaas-cli) (it wraps the MaaS
  key service + PriceTag metering, knows nothing of this gateway).
- `[P1 · M] [unbuilt]` The admin listener as sketched (`:8443`, `/health`, `/ready`, a
  `praxis` health CLI). Today's config has an `admin:` block serving `/healthy`,
  `/ready`, `/metrics` (metrics on its own port); there is no admin REST API
  at all yet.
- `[P0 · XL] [unbuilt]` The admin REST API (authn, CRUD, generation push, secrets) and the `praxis` CLI contract
  ([admin table](gateway-admin.md#2-the-praxis-cli--one-tool-both-modes)
  is the contract sketch).
- `[P0 · M] [unbuilt]` The standalone key lane — issue/expire/revoke (`sk-oai-*` in
  Kubernetes via the key/catalog service today).
- `[P1 · S] [unbuilt]` Hydration-gated readiness and the one-time bootstrap
  credential.
- `[P0 · M] [unbuilt]` Fork QoS retirement (`cb-glm`-style filter deleted,
  replaced by core praxis configuration — plan decision C6).
- `[P0 · L] [unbuilt]` Usage-logs OTel re-homing: the target is exactly one
  OTLP usage record from Praxis into the metering bundle's collector — no
  EnvoyFilters, no Envoy access-log pipeline, no direct Loki exporter, and no
  direct `external_metering` CloudEvent path. Present-day `external_metering`
  is legacy only (see [Metering & budgets](#metering--budgets)).
- `[P1 · M] [unbuilt]` Loki proxy trust-boundary + authz hardening.
- `[P1 · M] [unbuilt]` Full key-management surface (search, labels, ephemeral,
  retention, bulk revoke).
- `[P1 · S] [unbuilt]` `/v1/tenants` endpoint.
- `[P1 · L] [unbuilt]` `/v1/me`, generation-push writes for whole-set state sync,
  and a unified state flow across both deployment modes.

### Deploy & lifecycle

- `[P0 · XL] [unbuilt]` EnMaaS data migration (keys from the maas-api ledger,
  subscriptions/catalog from CRs, key→subscription bindings) with rehearsal
  and rollback — the actual split-brain-retirement event for the internal
  instance.
- `[P1 · M] [unbuilt]` Migration runbook / sequencing (one admission-path
  change per window; rollback gates).
- `[P1 · S] [open]` Key-hashing compatibility decision for existing keys
  (migrate vs re-issue).
- `[P1 · XL] [unbuilt]` `./scripts/deploy.sh --with-metering`, the
  `praxis-metering` image/namespace, the bundle layout, and the metering UI
  (port 3000) are proposal-shape — nothing equivalent ships. Metering, Redis,
  Postgres and the OTel Collector packaging in the OLM bundle is unbuilt; the
  collector must be a separate process/container in the metering bundle
  (never embedded in the metering binary, never a gateway sidecar), and the
  gateway Deployment stays single-container (ADR: metering install should
  add no new customer steps, mechanism TBD).
- `[P1 · XL] [partial]` Walking the k8s path end-to-end as written: the rework makes
  praxis the gateway itself (Envoy/Gateway API optional, praxis no longer an
  ExtProc sidecar); CRDs, the operator↔praxis wiring and status reporting all
  change with it — treat the YAML examples as the *current* platform's
  shapes, not the reworked one's.
- `[P2 · L] [unbuilt]` Cluster-native authn/authz for the standalone admin and
  consumer listeners (TokenReview, k8s RBAC, OIDC) — possible only by
  manually wiring the `identity/jwt` policy filter at the cluster issuer; not
  shipped. The Deployment recipe (getting-started.md §1a bis) gets process
  supervision, not identity.

### State & catalog

- `[P0 · XL] [partial]` Praxis-native subscriptions/entitlements behind an
  off-by-default flag; today: AI gateway CRs (Kubernetes) or the experimental
  `token_rate_limit` filter (standalone).
- `[P0 · L] [partial]` The consumer catalog (`GET /v1/models`, per-principal filtered)
  and the key ledger are served today by the key/catalog service
  (transition-only) in Kubernetes, not by the gateway; this guide treats the
  gateway as the single front door, and this closes when the key/catalog
  service is retired from the request path.
- `[P0 · L] [unbuilt]` A unified catalog/secret write path (`/admin/v1/catalog`,
  write-only secrets); today: config file (standalone),
  `ExternalProvider`/`ExternalModel` + Secrets (Kubernetes).
- `[P0 · L] [partial]` Unified guardrail attachment API; today: praxis filter config
  or AI gateway guardrail CRs.

### Metering & budgets

- `[P0 · XL] [unbuilt]` The metering pipeline
  ([metering](gateway-admin.md#14-metering-and-budgets) +
  [budgets](gateway-admin.md#15-setting-budgets)): upstream today ships none
  of it — there is no Metering Service image, no admission crate, no Redis
  layout, no `/budgets`, no entitlement machinery. Today budgets exist only
  as the internal distribution's quota hook (429 on policy denial), not as a
  budget API. The BudgetPolicy↔MaaSSubscription link remains an open ADR
  question.
- `[P0 · XL] [unbuilt]` Collector packaging in the optional metering bundle
  (`praxis metering run` standalone; `--with-metering` on Kubernetes),
  including its durable intake queue/PVC, queue drain on upgrade, and
  queue-depth/lag alerts. The collector is a separate process/container —
  never embedded in the metering binary, never a gateway sidecar.
- `[P0 · L] [unbuilt]` Stable event IDs and end-to-end idempotency: the
  gateway's single OTLP usage record must carry a stable event `id` so
  collector retries, CloudEvent redelivery and ledger writes
  (`ON CONFLICT DO NOTHING`) are idempotent.
- `[P0 · XL] [unbuilt]` Commit-gated audit projection: Metering Service
  PostgreSQL commit → post-commit audit projection → collector audit
  pipeline → Loki, with replay from the committed ledger/projection. There is
  no independent pre-commit collector-to-Loki fan-out, and no atomic
  both-or-neither guarantee across Metering and Loki.
- `[P1 · M] [unbuilt]` ADR erratum for the single-write flow and collector
  packaging. The approved Tokenomics ADR does not, by itself, approve these
  deltas; until the erratum lands, the quickstart is a proposal, not a
  restatement of the approved ADR.
- `[P0 · M] [partial]` Legacy `external_metering` — present-day behavior
  only, not the target design. The fork only adds v2 wire fields to it. The
  target is exactly one OTLP usage record from Praxis; never run
  `external_metering` alongside OTLP (double-counting), and do not describe
  it as the future CloudEvent path.
- `[P2 · M] [open]` Metering UI access in Kubernetes: "behind admin SSO" is the
  intent — the exact mechanism (Authorino OIDC on the ingress vs
  OAuth-proxy vs console plugin), the group mapping (`cluster-admins` vs a
  dedicated `metering-admins` group), and who can edit budgets vs read-only
  audit are all unspecified here and unimplemented.

### Agentic & MCP

- `[P2 · L] [partial]` The agentic surface ([agentic.md](agentic.md)): praxis-ai has the
  Responses pipeline, Conversations, the MCP broker and NeMo tool-result
  guardrails today, but they are experimental and behind off-by-default cargo
  features (`openai-agentic-loop`, `openai-mcp-tools`); the default
  published image does not contain them. The managed state store needs
  Postgres/SQLite and the loop has no customer-facing approvals UI.
- `[P2 · M] [partial]` The MCP gateway components (`MCPGatewayExtension`,
  `MCPServerRegistration`, `MCPVirtualServer`) shown in agentic.md §4 ship
  inside the platform bundle under `gateway.praxis.dev` in the proposal.
  Today they exist upstream under `mcp.kuadrant.io` (v1, early preview;
  per-tool rate limiting not yet available; A2A experimental) and are not
  integrated with the models-as-a-service operator at all.
- `[P0 · L] [partial]` AIGuardrail provider-backed execution: the MaaS guardrail
  attachment scopes (tenant/subscription/model) and additive composition
  exist, but the provider-backed path (NeMo pre/post) is **proposed** (see
  `docs/architecture-internals/proposals/guardrails-responses/` in
  models-as-a-service) — the phases implemented today are Input/Output only
  in the CRD path, and `tool_results` screening comes from praxis's
  `ai_guardrails` filter, not from MaaS CRs. Unscoped "agentic guardrails" is
  not a real thing yet.
- `[P2 · M] [open]` Cross-boundary composition — one check enforced for both
  Responses tool results and the MCP call path. Does not exist anywhere yet.
- `[P2 · L] [unbuilt]` MCP tool governance at parity with inference (entitlements,
  dollar budgets per tool, per-tool rate limits).

---

*Proposed 2026-02-19. This describes the target experience;
this page maps it onto what ships today. Anchor images, API groups and CRD
shapes to specific versions before shipping this doc.*
