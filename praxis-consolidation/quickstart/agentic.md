# Agentic API — Responses, MCP tools, Guardrails

**Status: proposed quick start for the agentic surface of the consolidated
Praxis AI Gateway.** Same instance as the rest of the gateway — no separate
deployment, same two modes (standalone container / Kubernetes via the API
gateway platform). Commands are aspirational; what doesn't exist yet is
listed in [gaps.md](gaps.md).

**What this gets you, in one gateway:**

- `/v1/responses` — the Responses API with managed conversation state,
  tool loops, and hosted tool dispatch (web/file search) in one request.
- `/v1/conversations` — local, OpenAI-compatible Conversations (never
  forwarded upstream).
- `/mcp` — the MCP broker: federate upstream MCP servers behind one tool
  catalogue, with per-tool authorization.
- Guardrails at three phases: request (pre), response (post), and **tool
  results** (screen a tool's output before it can re-enter the next
  inference round) — the phase that matters for agents.
- Kubernetes mode adds cluster-wide MCP governance via the in-bundle MCP
  gateway and additive guardrail attachment CRs.

Persona: the **AI gateway admin** — day-2 admin, same as
[gateway-admin.md](gateway-admin.md). Engineers get their keys from the same
page and call `/v1/responses` like `/v1/chat/completions`.

---

## 1. Standalone — enable the agentic surface

The agentic surface is one extra set of filters in the gateway config; the
runtime is the same `praxis run` as [§1a](getting-started.md) of the
quickstart.

`praxis init --agentic` writes a default `agentic.yaml` (you can add the
stanzas to `praxis-ai.yaml` by hand instead):

```yaml
listeners:
  - name: ai
    address: "0.0.0.0:8080"
    filter_chains: [agentic]

filter_chains:
  - name: agentic
    filters:
      - filter: ai_operation
      - filter: state_owner               # single_tenant for one-user trials;
        mode: single_tenant               # authenticated scoping for shared use
        tenant_id: local-lab
      - filter: openai_responses_request
        on_invalid: reject
      - filter: openai_tool_parse
      - filter: openai_responses_store    # managed state; Postgres or SQLite
        backend: sqlite
        database_url: "sqlite:///var/lib/praxis/agentic.db?mode=rwc"
        responses_table: openai_responses
        conversations_table: openai_conversations
      - filter: openai_conversations      # served locally, never proxied
      - filter: openai_responses_rehydrate
      - filter: iterative_request_router
        initial_step: inference
        max_iterations: 4
        steps:
          - name: inference
            filters:
              - filter: openai_stream_events
              - filter: openai_mcp_connector        # executes tools for the loop
                max_calls_per_round: 4
              - filter: ai_guardrails               # screen tool results before
                provider:                           # they re-enter the model
                  type: nemo
                  endpoint: "http://127.0.0.1:3002/v1/checks"
                  timeout_ms: 5000
                phase: { tool_results: true }
              - filter: openai_agentic_loop
                max_infer_iters: 3
              - filter: openai_responses_proxy      # owns the continuation
              - filter: router
                routes:
                  - path_prefix: "/"
                    cluster: openai
              - filter: credential_injection        # as in the quickstart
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

```bash
export OPENAI_API_KEY=sk-…
praxis run -c agentic.yaml          # or: edit praxis-ai.yaml, then `praxis run`
praxis health
```

Requirements: build with the agentic features (`openai-mcp-tools`,
`openai-agentic-loop` — experimental, off in default images). Conversations
and the stores need Postgres or SQLite; chat completions need nothing.

## 2. Standalone — register MCP servers

Two shapes, pick per tool:

**A. In-process broker** — the gateway is the MCP broker itself; no new
component. Add the MCP servers as clusters and the broker picks per tool:

```yaml
      - filter: mcp                   # classifier + broker config
        protocol_profile: stateless   # or: session for stateful servers
        path: /mcp
        servers:
          - cluster: weather-mcp
            prefix: weather
            tools: [get_forecast]
```

**B. Remote connectors** — the model may call MCP *server_url* tools directly;
lock it down to brokered connectors so the model cannot reach arbitrary
endpoints — requires the broker path (recommended for production):

```yaml
              - filter: openai_mcp_connector
                require_connector: true   # client server_url tools are rejected
                outbound_chain:
                  name: mcp-outbound
                  filters:
                    - filter: mcp           # classify: publishes mcp.method/name
                      protocol_profile: stateless
                    - filter: policy        # allow/deny by broker tool name
                      config_path: agentic-egress.ppe.yaml
                    - filter: mcp           # broker: fronts server_url → cluster
                      protocol_profile: stateless
                      servers:
                        - cluster: weather-mcp
                          prefix: weather
```

`/mcp` is also served externally if you want MCP clients to reach the broker
directly (separate listener; treat it like the consumer surface — behind
your auth boundary).

## 3. Standalone — guardrails

Guardrails evaluate request, response, or tool results. NeMo is built in;
other providers (e.g. Lakera) via a generic `http_callout`:

```yaml
# NeMo, screen tool results inside the loop (the phase agents actually need):
              - filter: ai_guardrails
                provider:
                  type: nemo
                  endpoint: "http://127.0.0.1:3002/v1/checks"
                  timeout_ms: 5000
                phase: { tool_results: true }

# Lakera via generic HTTP callout (request or response phase):
      - filter: http_callout
        url: "http://127.0.0.1:3003/v1/prod/responses"
        # … request/response phase rules; see the Lakera example config
```

Hard tool-call policy (who may call what) is the `policy` filter — MCP tool
names, argument redaction, human approval via OIDC — e.g. a Cedar rule that
allows `get_forecast` and denies `delete_customer`:

```yaml
      - filter: mcp          # classify first; policy needs mcp.name
        protocol_profile: stateless
      - filter: policy
        config_path: agentic-egress.ppe.yaml
```

A denied call never reaches an MCP server — the model receives a tool error
and continues or stops.

## 4. Kubernetes — the same thing, cluster-wide

**1. Install** is unchanged (quickstart §1b) — the agentic filters ride in
the same gateway bundle. Nothing else to deploy for the common path
(Responses + conversations + local guardrails).

**2. Attach guardrails** with the additive scope CRs — a `MaaSModelRef` with
guardrail checks composes with anything set at subscription/tenant scope;
nothing subtracts. The gateway admin attaches checks to the scopes they own:

```yaml
apiVersion: gateway.praxis.dev/v1alpha1
kind: MaaSSubscription
metadata:
  name: team-a-agentic
  namespace: praxis-gateway
spec:
  owner: { groups: [{ name: team-a }] }
  modelRefs:
    - name: facebook-opt-125m-simulated
      namespace: llm
      tokenRateLimits: [{ limit: 1000, window: 1m }]
      guardrails:
        - phase: Input
          check: nemo-pii
```

or with the CLI (renders the same CR):

```bash
praxis guardrails attach --subscription team-a-agentic \
  --model facebook-opt-125m-simulated --phase Input --check nemo-pii --json
```

**3. Cluster-wide MCP** — the MCP gateway ships in the same platform bundle;
use it for anything organization-wide (a tenant's tools federated behind one
catalogue, org-scoped authz and accounting):

```yaml
apiVersion: gateway.praxis.dev/v1alpha1
kind: MCPServerRegistration
metadata:
  name: weather
  namespace: llm
spec:
  targetRef: { group: gateway.networking.k8s.io, kind: HTTPRoute, name: weather-mcp }
  prefix: weather                # broker prefix; tools federate as weather/get_forecast
  credentialRef: weather-mcp-oauth
---
apiVersion: gateway.praxis.dev/v1alpha1
kind: MCPVirtualServer
metadata:
  name: agent-tools
  namespace: llm
spec:
  tools: [weather/get_forecast]  # allowlist; authz via AuthPolicy on tool-name headers
```

or with the CLI (renders the same CRs):

```bash
praxis mcp register --name weather --http-route weather-mcp \
  --prefix weather --credential-secret weather-mcp-oauth --json
praxis mcp virtual-server create agent-tools --tool weather/get_forecast --json
praxis mcp list --json
```

Enforcement via the platform's `AuthPolicy` (tool-name authz; unrelated to the deprecated MaaSAuthPolicy CRD in the inference path) and
`RateLimitPolicy`. The MCP Gateway never sees `tools/call` credentials —
upstream tokens live in the broker, not the client.

## 5. First agentic request

```bash
KEY=$(praxis keys create --name my-agent --expires-in 7d --json | jq -r .key)

curl -sS "http://127.0.0.1:8080/v1/responses" \
  -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -d '{
    "model": "gpt-4o",
    "input": "What is the weather in Paris?",
    "tools": [{
      "type": "mcp",
      "server_label": "weather",
      "connector_id": "weather",
      "authorization": "weather-token",
      "require_approval": "never"
    }]
  }' | jq '.output[] | select(.type=="mcp_call")'

# Guardrail tripped (PII in a tool result): 403 with the check id, or the
# result is rewritten per the NeMo config's deny/mask action.
# Streaming: add "stream": true — SSE events replay from the store on read.
```

SDKs work the same (`client.responses.create(...)`), tools included. Check
step-by-step traces in the store, or with `praxis usage report`.

**What you don't get:** customer-managed approvals UI, MCP directory/catalog,
per-tool billing attribution. See [gaps.md](gaps.md).

---

## Troubleshooting

| Symptom | Cause |
|---|---|
| `unknown filter type: ai_guardrails` | Image built without `openai-agentic-loop` / guardrail features |
| MCP tool call hangs | Broker can't reach the server cluster — check `load_balancer` endpoints and `tools/list` manually |
| Guardrail never fires | Guardrail placed on the outer chain, not inside the IRR step — tool results only exist there |
| `guardrail_unavailable` (k8s) | Selected AIGuardrail didn't resolve — check the referenced objects at each scope |
| Agent loops forever | `max_infer_iters` too high — lower it; the loop stops on `stop` or max rounds |
| `require_connector` rejection | Client sent `server_url` directly — clients must use the broker connector |

*Proposed 2026-02-19. Verified against `clones/ai` (configs, filters,
llmd-integration-testing, docs/features.md), `clones/mcp-gateway` (design/overview,
CRDs, guides) and `clones/models-as-a-service` (guardrail composition, apiTranslation).*
