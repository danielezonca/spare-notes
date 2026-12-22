# Praxis AI Gateway — Quick Start (proposal)

**Status: ASPIRATIONAL — the consolidated gateway does not exist yet.**
This folder is a proposed getting-started for the consolidated Praxis AI
Gateway (one config model, two modes — standalone container and Kubernetes via
the API gateway platform). Every command is aspirational; the parts that
don't exist are called out in [gaps.md](gaps.md), the single source of truth
for "what actually ships today vs. what this proposal assumes".

Nothing here is runnable as-is. Read it as a design document for the
experience we want for platform admins, gateway admins and AI engineers —
grounded wherever possible in what exists today
(upstream container image, MaaS CRs, the Tokenomics ADR).

## Reading order

| # | File | Audience | Contents |
|---|---|---|---|
| 1 | [getting-started.md](getting-started.md) | Platform admin · AI engineer | Install the CLI, deploy standalone or Kubernetes mode, first-request walkthrough; "1a bis" deployment recipe for the standalone gateway inside a k8s Deployment |
| 2 | [gateway-admin.md](gateway-admin.md) | AI gateway (day-2) admin | Admin tasks: models, subscriptions/QoS, metering, budgets, the `praxis` CLI ↔ admin API ↔ CRs mapping, and a short operations page (upgrade/rollback) |
| 3 | [agentic.md](agentic.md) | AI gateway admin · AI engineer | Agentic surface: `/v1/responses` with tool loops, managed Conversations, in-process MCP broker (or the Kuadrant MCP Gateway), guardrails at request/response/tool_results |
| 4 | [gaps.md](gaps.md) | Everyone | What does not exist today vs. what this proposal assumes — naming mapping (proposal vs upstream), per-gap reality check. **Read this before quoting any of the above as fact.** |

## Runnable PoC (the one exception to the banner)

[poc-standalone/README.md](poc-standalone/README.md) is a **PoC-only** demo
harness: a narrow, local slice of the proposed standalone flow that is
runnable today with a **compatible locally built** `praxis` CLI and
`praxis-ai` server. The `praxis` CLI is **not a released product**, and the
demo runs against a stdlib-Python mock upstream, not a real model provider.

For a source build, run `./poc-standalone/build-all.sh` (prerequisites: git,
Rust/cargo, Go, Python, and curl; a container engine is optional and only
needed for `--with-image`). It clones the PoC forks —
[ai](https://github.com/danielezonca/ai/tree/poc/standalone-cli),
[praxis](https://github.com/danielezonca/praxis/tree/poc/identity), and
[models-as-a-service](https://github.com/danielezonca/models-as-a-service/tree/poc/shadow-adapter) —
into private checkouts, builds the CLI/server/shadow-adapter, and writes
`poc-standalone/.build/env.sh`. The demo scripts source that file
automatically; prebuilt-binary users can instead set `PRAXIS_BIN`,
`PRAXIS_AI_BIN`, and optionally `PRAXIS_IMAGE` (or pass `--cli`, `--binary`,
`--image`). See [poc-standalone/README.md](poc-standalone/README.md) for both
paths and artifact locations.

Everything else in this quickstart remains aspirational. The demo does not
imply Kubernetes, streaming, metering, or the full `praxis` CLI surface — see
its non-goals before quoting it. No Rust toolchain is needed for
`./smoke-test.sh --mock-only`; host and container modes need the source-built
or prebuilt binaries described in
[poc-standalone/README.md](poc-standalone/README.md).

## The three personas

- **Platform admin** — installs and wires the gateway (quickstart §0–§1, incl. "1a bis").
- **AI gateway admin** — day-2 operations: models, subscriptions/QoS, budgets, keys, metering (`gateway-admin.md`).
- **AI engineer** — get a key, call the gateway (quickstart §2).

## Provenance and status

- Provenance: praxis-ai, models-as-a-service, the Tokenomics ADR (ODH ADR
  repo). CLI sketch inspired by [enmaas-cli](https://github.com/redhat-et/enmaas-cli) — pattern only, not an equivalent.
- Metering semantics follow the approved Tokenomics ADR
  (`ODH-ADR-0001-Tokenomics`, Open Data Hub ADR repo).
- Adversarial reviews (three rounds, mixed model families) were run against
  this set; reports not reproduced here.
- **Do not treat this as documentation of a shipped gateway.** Anchor images,
  API groups and CRD shapes to specific versions before shipping.

*Proposed 2026-02-19 — maintained as proposal; gaps.md is the only file that
describes present-day reality.*
