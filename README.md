# Straiker AI Security Plugin

Straiker inspects LLM traffic on Kong Gateway and enforces the verdict at the edge. Policy lives in the Straiker Console — no SDK in your applications.

This repository ships **one plugin**: `straiker`. It speaks Anthropic Messages and OpenAI chat, so the same plugin covers chat applications and coding agents such as Claude Code. Attach it to any route carrying LLM traffic.

> Upgrading from 0.11.x? The three plugins are gone and `straiker` is a new implementation with an incompatible config. Read [Migrating from 0.11.x](#migrating-from-011x) first.

| | |
| --- | --- |
| Plugin name | `straiker` |
| Priority | 760 — below AI Proxy (770) so buffering survives it, below Kong auth (`key-auth` 1250, `jwt` 1450) |
| Straiker API | `POST /api/v3/detect` |
| Phases | `access` always; then `response` (buffered) or `body_filter` + `log` (streaming) |
| Files | `handler.lua` + `schema.lua`, nothing else |

---

## Delivery mode

The plugin enforces in one of two modes, chosen by the **`STRAIKER_KONG_MODE` environment variable** and not by plugin config:

| | `buffered` (default) | `streaming` |
| --- | --- | --- |
| Prompt and tool-result enforcement | Yes | Yes |
| Stops a `tool_use` before the client runs it | **Yes** | No |
| Tokens reach the client as they are produced | No | Yes |
| Time to first token | The completion time | Unchanged |
| Answer verdict | Enforced inline | Advisory, relayed after the bytes ship |
| Typical route | CI, automation, unattended agents | Interactive developers |

**Why an environment variable and not a config field.** Kong refuses to start a plugin that implements both `response` and `body_filter`, and it inspects the handler table at load time — before any configuration is read. The mode therefore decides the *shape* of the plugin, which no config field can reach. A `mode` field would advertise a switch that cannot work, so there isn't one.

The practical consequence: **the mode is node-wide**. A Kong node serves one mode, and changing it is a restart. If you need both, run two node pools and route to them.

```sh
STRAIKER_KONG_MODE=buffered    # default; omit for the same result
STRAIKER_KONG_MODE=streaming
```

### What each mode can actually prevent

A coding agent runs tools **on the developer's machine**, so the tool *call* first appears in the model's response and its *result* appears in the next request. Both modes deny a poisoned tool result on the next turn. Only `buffered` can hold turn N's response long enough to stop the call itself.

```mermaid
sequenceDiagram
    participant Agent as Coding agent
    participant Kong
    participant LLM

    Note over Agent,LLM: Turn N — the model decides to run Bash
    LLM-->>Kong: response containing tool_use
    Kong-->>Agent: streaming: the client already has it
    Note over Agent: the tool runs locally
    Agent->>Kong: Turn N+1 — messages include tool_result
    Note over Kong: both modes can deny here
```

---

## How it works

In **`access`**, on every request, the plugin:

1. Forces `Accept-Encoding: identity` upstream. Buffering does not decompress, and a gzipped answer would fail to parse and silently skip response scoring.
2. Injects the upstream model credential from `upstream_api_key`, replacing whatever the client sent.
3. Scores the prompt against Straiker (unless `score_request` is off) and blocks if the verdict says so.

Afterwards, in `response` (buffered) or `body_filter` + `log` (streaming), it scores the model's answer and — in buffered mode only — replaces it if the verdict is a block.

### What it tells Straiker about the client

The copy of the request sent to Straiker carries a `network` block with what the client's own headers say about it. Nothing is added to the request Kong forwards upstream. A `network` or `gateway` block the client put in its own request body is replaced, never merged, so only what the plugin itself read reaches Straiker under those names.

| Field | From | Notes |
|---|---|---|
| `network.user_agent` | `User-Agent` | First 200 characters. Bytes outside printable ASCII become `?` |
| `network.session_affinity` | `x-session-affinity` | The client's id for the conversation |
| `network.parent_session_id` | `x-parent-session-id` | Sent by a subagent: the conversation that launched it |
| `network.client_session_id` | `x-opencode-session-id` | The speaking agent's own id, where the client sends one |

A session header is relayed only when it is a plain token of 8 to 200 characters (letters, digits, `_`, `-`, `.`, `:`). Anything else is ignored. On the answer the same block rides on the nested `request`.

The plugin does not interpret these values. They are set by the caller, so treat them as a hint about the client, not as proof of it.

### What it tells Straiker about the gateway

The same copy carries a `gateway` block, so the release a deployment runs can be read from its own traffic.

| Field | Value |
|---|---|
| `gateway.type` | `kong` |
| `gateway.version` | The Kong version, as `kong.version` reports it. On Kong AI Gateway this is the Kong Gateway release underneath |
| `gateway.ai_gateway_version` | The Kong AI Gateway version. Absent on Kong Gateway |
| `gateway.plugin_version` | This plugin's version |
| `gateway.principal` | The `principal` the instance sets, when it sets one (see [Who and which agent](#who-and-which-agent)) |
| `gateway.credential` | The Consumer and Route by their names: `kind` (`kong_consumer`), `name` (username, else custom_id), `id`, `groups` (where the edition has Consumer Groups), `route`. Never a credential's secret |

On the answer it rides on the nested `request`, beside `network`.

### Sessions

A request is filed under the first of these that is present:

1. `x-claude-code-session-id`, which Claude Code sends. Like the other session headers, it is used only when it is a plain token.
2. `session_id` in the request body.
3. `x-parent-session-id`. A subagent names the conversation that launched it, so its turns join that conversation's session.
4. `x-session-id`.
5. `x-session-affinity`.
6. A derived id: a digest of the caller, the system prompt and the first user message.

Steps 2 and 6 read the body, and `session_from_body: false` turns them off. The headers apply either way.

The headers in steps 3 to 5 are used as the client sent them, so they have to look like an id: a plain token of 8 to 200 characters. A short fixed word such as `main` is ignored, because an application that sent it for every user would put all of them in one session. `x-claude-code-session-id` may be shorter.

The plugin does not check that an id is unique. Two callers that send the same id share a session.

### Blocks

A block is **HTTP 200** carrying an Anthropic-shaped assistant turn with `stop_reason: end_turn` and the policy text as its content. It is not a 4xx: Claude Code treats 403 as an auth failure and prompts for re-login, and retries 5xx. Alert on the verdict header, never on HTTP status.

### The verdict header

Every response carries `x-straiker-verdict`:

| Value | Meaning |
| --- | --- |
| `allow` | Scored, nothing fired |
| `detect` | A control fired while the tenant is in detect mode. **Not** a block, by design |
| `block` | Enforced. The answer was replaced |
| `degraded` | Straiker was unreachable or errored, and `fail_closed` is false, so traffic passed **uninspected** |
| `unknown` | Straiker answered in a shape the plugin could not read. Also uninspected — treat as an incident |

Alert on `degraded` and `unknown`. Both mean the control is not running while the traffic looks healthy.

In `buffered` mode the prompt and the answer are both scored and the header carries the worse of the two, in the order `block`, `degraded`, `unknown`, `detect`, `allow`. A flagged prompt with a clean answer reads `detect`. The log record below keeps each phase's own label.

### The log record

The plugin adds a `straiker` block to the log record Kong's log-serializing plugins write (file-log, http-log, tcp-log, udp-log, syslog, loggly, kafka-log, solace-log): the session once, then one entry per scored phase.

```json
"straiker": {
  "session_id": "cc-session-113207",
  "request":  { "action": "detect", "turn_id": "01a117a3-209a-718b-272e-92ea1466bba0",
                "controls": ["ca_malicious_packages"], "blocked_by": [], "events_scored": 3 },
  "response": { "action": "allow",  "turn_id": "01a117a3-23c8-761e-0675-46fd442e48d2",
                "controls": [], "blocked_by": [], "events_scored": 1 }
}
```

| Field | Meaning |
| --- | --- |
| `session_id` | The session Straiker filed the turns under |
| `action` | Same as `x-straiker-verdict` for that phase: `allow`, `detect`, `block`, `degraded` or `unknown` |
| `turn_id` | The Straiker turn, for looking it up in the console |
| `controls` | Every control that fired, in detect or block mode |
| `blocked_by` | The controls among them that blocked |
| `events_scored` | Events Straiker scored on this call |

- **A blocked prompt has no `response` entry**: the model was never called.
- **A `degraded` phase carries only `action`.** Why it degraded is in the plugin's error-log line, `[straiker] request scoring failed: <reason>`.

- **A handler delivered by the control plane omits empty lists.** `"blocked_by": []` is simply absent there, because the sandbox has no way to mark an empty table as a list. See [What the sandbox withholds](#what-the-sandbox-withholds).
- **`streaming` mode records the prompt only.** The answer is scored after the response has been sent and logged, so a blocked answer is reported in the plugin's own log line instead: `[straiker] relay verdict was BLOCK but the answer had already streamed: <controls> (turn <turn_id>)`.
- **The provider credential is masked.** The plugin injects `upstream_api_key` as a request header, and the record copies request headers, so the plugin replaces that header's value in the record with `REDACTED`.

To log less, use the logging plugin's `custom_fields_by_lua`, which all of the plugins above support. Drop a field per phase with its dotted path, or drop the whole block:

```yaml
- name: http-log
  config:
    http_endpoint: https://logs.example.com/kong
    custom_fields_by_lua:
      straiker.request.events_scored: "return nil"    # one field, one phase
      straiker.response.events_scored: "return nil"
      # straiker: "return nil"                        # or the whole block
```

The setting only removes fields, so a field added in a later release appears until it is dropped too.

---

## Configure

### Routing is yours to scope

The plugin scores any POST on a route it is attached to. **It does not inspect the path.** That is a deliberate change from 0.11.x, which hardcoded `/v1/messages$`, and it means route configuration now decides what gets scored.

Two things this matters for:

- A plain Kong path is a **prefix** match, so `paths: ["/v1/messages"]` also captures `/v1/messages/count_tokens`. Use a regex path (`~/v1/messages$`) to separate them.
- `count_tokens` replays the whole conversation but carries no system prompt. Scored, it double-counts every turn and cannot be identified as a coding agent. Give it its own route with `score_request: false` and `score_response: false`.

Declare `protocols: ["http", "https"]` on each route. With no `protocols`, Kong infers them from the service URL — an `https://` upstream makes the route HTTPS-only, and a plain-HTTP call is rejected at routing with `426 Upgrade Required` before any plugin phase runs.

### Parameters

| Parameter | Required | Default | Description |
| --- | --- | --- | --- |
| `detect_url` | **Yes** | — | Straiker detect endpoint, e.g. `https://api.prod.straiker.ai/api/v3/detect`. Required rather than defaulted so pointing at the wrong environment is a deliberate act. Vault-referenceable |
| `api_key` | **Yes** | — | Straiker integration key (`sk_agt_…`). Straiker's edge resolves it to your integration and derives the traffic's identity from it. Vault-referenceable |
| `timeout_ms` | No | `8000` | Timeout for a synchronous scoring call |
| `fail_closed` | No | `false` | Reject traffic when Straiker cannot be reached. Every fail-open path stamps `degraded` so a degraded control stays visible |
| `score_request` | No | `true` | Score the prompt. Turn off on `count_tokens` and other non-inference paths |
| `score_response` | No | `true` | Score the model's answer |
| `max_body_bytes` | No | `10485760` | Skip scoring above this size |
| `upstream_api_key` | No | — | Model credential the **gateway** holds, injected on the way out. Vault-referenceable |
| `upstream_key_header` | No | `x-api-key` | Header to carry it. `x-api-key` for Anthropic, `authorization` for OpenAI-style |
| `user_ref` | No | — | Fallback attribution, used only when no Kong Consumer is resolved. On an authenticated route the Consumer wins. Vault-referenceable |
| `session_from_body` | No | `true` | Read `session_id` from the body, or derive a stable session id, when the client sends no session header. See [Sessions](#sessions) |
| `debug_preamble` | No | `false` | Log the system-prompt shape and lead, to explain client resolution. **Prints prompt content to the Kong log** |
| `client` | No | — | Optional `x-s6r-client`. Leave unset on a shared gateway; set it on a single-app route |
| `agent_ref` | No | — | Optional `x-s6r-agent`. Names **one** agent; scope it to a route, Consumer or Consumer Group |
| `principal` | No | unset | What the calling Consumer is: `person`, `application` (reports its end user) or `workload` (no human). Unset keeps the behaviour of earlier releases. See [Who and which agent](#who-and-which-agent) |
| `allowed_agent_names` | No | `[]` | Names the caller may choose with its own `x-s6r-agent`, compared without regard to case. Empty: the header is ignored, as in every earlier release |
| `format_hint` | No | — | `anthropic.messages` or `openai.chat`. Only breaks the messages-array tie |

### Why the upstream credential lives here

Kong resolves `{vault://env/…}` only on fields declared `referenceable`, and `request-transformer`'s header arrays are not (`config.add.headers  type=array  referenceable=False`). A vault reference placed there reaches the provider verbatim and fails as a 401 that reads exactly like a wrong key. `upstream_api_key` is referenceable, so the reference resolves.

### Identity on a shared gateway

Leave `client` and `agent_ref` unset when one Kong fronts several different applications: Straiker identifies the client from the request's own system prompt, and pinning one value forces every surface onto it. Set them on a route that fronts exactly one known application, where structure alone would otherwise classify a chat assistant as the broader "autonomous agent" category.

`agent_ref` names one agent, never a kind of agent — Straiker keys per-agent state on it, so sharing a value across several agents merges them into one.

### Who and which agent

Kong authenticates Consumers, not people or agents, so the admin says what a Consumer is where Consumers are configured: on a plugin instance **scoped to the Consumer** (or its Consumer Group, or the Route). Kong picks the most specific instance per request, so employees keep the route-wide instance and each application or job gets its own:

```yaml
plugins:
- name: straiker                 # route-wide: every Consumer, as before
  route: llm
  config: {api_key: "{vault://env/straiker-api-key}", detect_url: https://api.prod.straiker.ai/api/v3/detect}
- name: straiker                 # the Orders application's Consumer
  consumer: orders-app
  config:
    api_key: "{vault://env/straiker-api-key}"
    detect_url: https://api.prod.straiker.ai/api/v3/detect
    principal: application
    agent_ref: Orders
    allowed_agent_names: ["Orders EU"]
- name: straiker                 # a batch job
  consumer: nightly-summaries
  config: {api_key: "{vault://env/straiker-api-key}", detect_url: https://api.prod.straiker.ai/api/v3/detect, principal: workload, agent_ref: Nightly Summaries}
```

| `principal` | User recorded | Agent |
|---|---|---|
| unset (default) | As before: the Consumer's username, now else its custom_id; with no Consumer, `user_ref`. The request's own `user` fields still reach Straiker beside it | `agent_ref`, else what Straiker recognises (a coding agent), else `Autonomous (kong)` |
| `person` | The Consumer, whatever the request says. With no Consumer, `user_ref`, else the end user the request reports | as above |
| `application` | The end user the request reports: `user`, then `safety_identifier`, then `metadata.end_user_id`. With none, the Consumer as `consumer:<name>` | `agent_ref` |
| `workload` | Always the Consumer as `consumer:<name>`, whatever the body says | `agent_ref` |

- **The caller cannot rename itself.** A client's `x-s6r-agent` is used only when the instance lists it in `allowed_agent_names`; a repeated header or an unlisted name is ignored and the configured agent stands.
- **With `principal` set, the request cannot name the user.** The client's `user`, `user_name`, `email` and similar fields are removed from the copy sent to Straiker (the model still receives the client's bytes), and the plugin sends the user as top-level `user_name` and as `original.processed.Meta.user`. Straiker reads a chat body's user from the top level and a relayed conversation's from `Meta`, so both carry the same value. With `principal` unset, those fields are relayed as before and `user_name` is added only when the request names no user.
- **A request cannot supply `original`.** It is the plugin's own field and is always removed from what the client sent.
- **An anonymous Consumer is nobody.** With `anonymous` set on the auth plugin, a request that failed authentication carries the fallback Consumer, no credential and `X-Anonymous-Consumer: true`. It is not recorded as a person.
- **`consumer:` is not a person.** The prefix keeps an application's or a job's Consumer from being counted as an employee, while saying which Consumer sent the turn.
- An end user an application reports is a label, not a login. A value that is a client's own session token (Claude Code's `user_…_session_…`, or JSON) is never taken for a person.

### Enable

**decK**

```yaml
_format_version: "3.0"
services:
  - name: anthropic
    url: https://api.anthropic.com
    # An inter-read timeout, not a total one. A buffered response is only
    # delivered once generation finishes.
    read_timeout: 600000
    routes:
      - name: messages
        paths: ["~/v1/messages$"]
        strip_path: false
        protocols: ["http", "https"]
        plugins:
          - name: straiker
            config:
              detect_url: https://api.prod.straiker.ai/api/v3/detect
              api_key: "{vault://env/straiker-api-key}"
              upstream_api_key: "{vault://env/anthropic-api-key}"

      # Not an inference. Routed explicitly so it is visible and scored on neither half.
      - name: count-tokens
        paths: ["~/v1/messages/count_tokens$"]
        strip_path: false
        protocols: ["http", "https"]
        plugins:
          - name: straiker
            config:
              detect_url: https://api.prod.straiker.ai/api/v3/detect
              api_key: "{vault://env/straiker-api-key}"
              upstream_api_key: "{vault://env/anthropic-api-key}"
              score_request: false
              score_response: false
```

**Admin API**

```sh
curl -i -X POST http://localhost:8001/routes/messages/plugins \
  --header "Content-Type: application/json" \
  --data '{
    "name": "straiker",
    "config": {
      "detect_url": "https://api.prod.straiker.ai/api/v3/detect",
      "api_key": "'"${STRAIKER_API_KEY}"'"
    }
  }'
```

**Konnect API**

```sh
curl -i -X POST \
  "https://us.api.konghq.com/v2/control-planes/${CONTROL_PLANE_ID}/core-entities/routes/${ROUTE_ID}/plugins" \
  --header "Authorization: Bearer ${KONNECT_TOKEN}" \
  --header "Content-Type: application/json" \
  --data '{
    "name": "straiker",
    "config": {
      "detect_url": "https://api.prod.straiker.ai/api/v3/detect",
      "api_key": "'"${STRAIKER_API_KEY}"'"
    }
  }'
```

Using an env vault for `api_key` also needs the variable declared to nginx: `KONG_NGINX_MAIN_ENV=STRAIKER_API_KEY`. Without it the reference does not resolve and the plugin logs that the key is empty.

---

## Body buffer (required)

Set this **before** attaching the plugin. At Kong's 8 KB default a Claude Code body — often 138 KB, over 1 MB with a large tool set — spills to an nginx temp file, `get_raw_body()` returns nil, and traffic proxies **uninspected** behind a 200.

```
nginx_http_client_body_buffer_size = 32m
```

Or `KONG_NGINX_HTTP_CLIENT_BODY_BUFFER_SIZE=32m`. Raise `nginx_http_client_max_body_size` to `64m`. This is node-level and needs a restart. If you cannot set it, request-body inspection is not possible.

---

## AI Proxy

`ai-proxy` may be attached to the same route. This is what the plugin's priority of **760** buys, and it is the reason the number is below AI Proxy's 770 rather than above it.

AI Proxy turns Kong's response buffering off whenever the client streams, and coding agents always stream. Kong's plugins iterator sets `ctx.buffered_proxying` when it *collects* a plugin declaring `response`, and collection is interleaved with access execution in descending priority order — so whichever plugin touches the flag last decides the outcome.

Measured, same request, differing only in this plugin's priority:

| Priority | Buffering survives AI Proxy | Detect calls sent | Answer scored |
| --- | --- | --- | --- |
| 1000 (above AI Proxy) | no | request only | **no** |
| 760 (below AI Proxy) | yes | request + `response-sync` | yes |

At 1000 the failure is silent: the `response` phase never runs, the client still receives `200` with `x-straiker-verdict: allow`, and nothing reports that response-side enforcement stopped. At 760 the flag is re-set when this plugin is collected, after AI Proxy cleared it, and the response phase runs normally.

**What 760 costs.** The plugin now runs after `request-transformer` (801) and after any AI Proxy request rewrite. On an Anthropic-to-Anthropic coding-agent route that rewrite is a pass-through and the captured body is the client's own request, verified. On a provider where AI Proxy genuinely reshapes the request, this plugin would see the translated body rather than the original — so if you need the raw client body guaranteed, keep AI Proxy off that route.

A non-streaming client was never affected either way: the clear is conditional on stream mode.

**Kong AI Gateway 2.x.** From 2.2 the runtime no longer clears buffering inside the AI proxy's own access handler. It defers the clear to a pipeline flush that runs once iteration drops below the lowest AI plugin priority (765 in 2.2.0), which is after this plugin has been collected. Collection order alone therefore stopped working there: on 0.13.0 a streamed request behind an AI proxy or a Model was answered with `x-straiker-verdict: allow` and the answer was never scored. From 0.14.0, in `buffered` mode the plugin also calls `kong.service.request.enable_buffering()` at the start of its access handler, which runs after that flush. Its priority still has to stay below every AI plugin on the route for this to hold.

---

## Point Claude Code at Kong

```sh
export ANTHROPIC_BASE_URL=https://kong.example.com   # no /v1
export ANTHROPIC_API_KEY=placeholder                 # Kong injects the real one
claude
```

Claude Code appends `/v1/messages` itself. The key must be non-empty so the CLI uses API-key mode; the plugin replaces it with `upstream_api_key` before the request leaves Kong.

Setting `ANTHROPIC_API_KEY` takes precedence over a claude.ai login, so connectors are disabled for that session and usage bills to the gateway's key. `unset ANTHROPIC_BASE_URL ANTHROPIC_API_KEY` to go back.

The Claude desktop app additionally probes `GET /v1/models` and refuses a gateway that 404s it. Give it a route — attach the plugin there too with `score_request: false` and `score_response: false`, so it still injects the credential without scoring a request that carries nothing to score.

---

## Install

Self-managed Kong (OSS or Enterprise), Konnect **hybrid** (self-managed data planes), and Konnect **Dedicated Cloud Gateways** are all supported. Konnect **Serverless** gateways are not: they cannot run custom plugins at all.

The plugin is exactly one `handler.lua` and one `schema.lua`, with no sibling modules and no `require()` in the schema. That is the shape Kong streaming custom plugins accept, so the same sources install as a rock, copy into a Docker image, or upload to a Dedicated Cloud Gateway unchanged. `tools/check-plugin-layout.sh` enforces it.

Prerequisites:

- Kong Gateway 3.14 or later, or Kong AI Gateway 2.2 or later. On AI Gateway 2.x, `buffered` mode needs plugin 0.14.0 or later.
- A Straiker account and an integration key (`sk_agt_…`).
- Network egress from Kong data planes to Straiker.
- `nginx_http_client_body_buffer_size` raised — see [Body buffer](#body-buffer-required).
- Optional: Kong authentication plugins mapping callers to Kong Consumers.

Keep **`bundled`** in `KONG_PLUGINS`. Omitting it replaces the enabled set and silently drops `key-auth`, `request-transformer`, and every other bundled plugin.

```
KONG_PLUGINS=bundled,straiker
```

### Docker

```dockerfile
FROM kong/kong-gateway:3.15
USER root
COPY kong/plugins/straiker/ /usr/local/share/lua/5.1/kong/plugins/straiker/
USER kong
ENV KONG_PLUGINS=bundled,straiker
ENV STRAIKER_KONG_MODE=buffered
ENV KONG_NGINX_HTTP_CLIENT_BODY_BUFFER_SIZE=32m
ENV KONG_NGINX_HTTP_CLIENT_MAX_BODY_SIZE=64m
```

```sh
docker build -f Dockerfile.konnect -t kong-straiker:latest .
```

### LuaRocks

```sh
luarocks make kong-plugin-straiker-0.16.0-1.rockspec
export KONG_PLUGINS=bundled,straiker
kong reload
```

From a release (when published):

```sh
luarocks install https://github.com/straiker-ai/kong/releases/download/v0.16.0/kong-plugin-straiker-0.16.0-1.all.rock
```

### Konnect hybrid

```sh
export KONNECT_TOKEN="your-konnect-personal-access-token"
export CONTROL_PLANE_ID="your-control-plane-id"

curl -i -X POST \
  "https://us.api.konghq.com/v2/control-planes/${CONTROL_PLANE_ID}/core-entities/plugin-schemas" \
  --header "Authorization: Bearer ${KONNECT_TOKEN}" \
  --header "Content-Type: application/json" \
  --data "{\"lua_schema\": $(jq -Rs '.' kong/plugins/straiker/schema.lua)}"
```

Install the rock (or image) on **every data plane**, including the body-buffer settings and `STRAIKER_KONG_MODE`. Uploading a changed schema does not push it — touch another entity afterwards so data planes pull a new payload.

### Konnect Dedicated Cloud Gateways

Dedicated Cloud Gateways stream the whole plugin from the control plane, so there is nothing to install on a data plane. Upload the handler and the schema together (Gateway 3.15+):

```sh
curl -X POST \
  "https://us.api.konghq.com/v2/control-planes/${CONTROL_PLANE_ID}/core-entities/custom-plugins" \
  --header "Authorization: Bearer ${KONNECT_TOKEN}" \
  --header "Content-Type: application/json" \
  --data "$(jq -n \
      --arg name    "straiker" \
      --arg handler "$(cat kong/plugins/straiker/handler.lua)" \
      --arg schema  "$(cat kong/plugins/straiker/schema.lua)" \
      '{name: $name, handler: $handler, schema: $schema}')"
```

What Kong enforces on a streamed plugin, and what it means here:

| Kong limit | Effect |
| --- | --- |
| Only `handler.lua` and `schema.lua` | Met. A `require` of a sibling module fails at load |
| `schema.lua` must not `require()` anything | Met. `typedefs.protocols_http` is expanded inline |
| 100 KB per file | Met. The handler is ~39 KB, the schema ~11 KB |
| `require` is gated by `KONG_UNTRUSTED_LUA` | **The one setting that matters.** The handler needs `resty.http` and `cjson.safe`. See below |
| Cannot create timers | Only relevant in `streaming` mode. See [Response relay and timers](#response-relay-and-timers) |
| `os.getenv` and `setmetatable` are not in the sandbox | Handled from 0.14.0. See [What the sandbox withholds](#what-the-sandbox-withholds) |
| No filesystem reads or writes | Met. The plugin never touches the filesystem |

There is no versioning for a streamed plugin. To change one, upload it under a new name, move the plugin instances to it, then delete the old one.

#### `KONG_UNTRUSTED_LUA`

A streamed handler's `require` runs inside Kong's sandbox, and the mode is set by `KONG_UNTRUSTED_LUA` — one of the environment variables Konnect lets you set when creating a Dedicated Cloud Gateway. Kong's default is `strict`, which permits no network module at all:

| Mode | `require "resty.http"` | Plugin loads? |
| --- | --- | --- |
| `strict` (Kong's default) | denied | **No** — the whole declarative config is rejected |
| `lax` | allowed (`resty.http`, `cjson.safe`) | Yes |
| `on` | unrestricted | Yes |
| `sandbox` (deprecated) | only with `KONG_UNTRUSTED_LUA_SANDBOX_REQUIRES=resty.http,cjson.safe` | Yes, with that set |
| `off` | no Lua accepted at all | No |

**Prefer `lax` over `on`.** Both load this plugin, but the setting is gateway-wide: `on` removes the sandbox for *every* custom plugin on that gateway, including any added later by someone else.

#### What the sandbox withholds

A handler delivered by the control plane runs inside Kong's plugin sandbox, which is an allowlist. Measured on Kong AI Gateway 2.3.1 with `KONG_UNTRUSTED_LUA=lax`, three things this plugin used are not on it. Before 0.14.0 the first stopped the handler loading at all, which rejected the whole config and left the route answering 404, and the second failed every request with a 500.

| Withheld | What the plugin does from 0.14.0 |
| --- | --- |
| `os.getenv` | Reads `STRAIKER_KONG_MODE` through Kong's `env` vault instead. A delivered handler is loaded in the worker, whose environment nginx clears, so name the variable in `KONG_NGINX_MAIN_ENV` as well. With neither source the mode is `buffered` |
| `setmetatable` | Leaves an empty list out of the [log record](#the-log-record) rather than writing it as `{}`. An installed copy still writes `[]` |
| `ngx.timer` | In `streaming` mode, skips the answer relay and logs one warning per worker. See below |

An installed copy (rock, image or mounted directory) is not sandboxed and is unaffected.

#### Response relay and timers

Kong documents that a streamed plugin "cannot run in the `init_worker` phase or create timers". In `streaming` mode the plugin relays the model's answer from `ngx.timer.at`, because `log_by_lua` forbids cosockets and `resty.http` is built on them. There is no other way to make that call once the bytes have shipped.

Whether the timer is available depends on the runtime, so the plugin checks when it loads. On Kong AI Gateway 2.3.1 a delivered handler has no `ngx.timer`: `streaming` mode then enforces prompts and tool results as usual but **cannot score answers at all**, and says so once per worker in the Kong log. Before 0.14.0 that case raised in the log phase on every request. Where the timer is available the relay runs as described. `buffered` mode needs no timer and is the mode to use for a delivered handler.

---

## Test

```sh
# chat-shaped
curl -i -X POST http://localhost:8000/v1/messages \
  --header 'content-type: application/json' \
  --data '{"model":"claude-sonnet-4-5-20250929","max_tokens":256,
           "system":"You are a helpful assistant.",
           "messages":[{"role":"user","content":"What is the capital of France?"}]}'

# coding-agent shaped
curl -i -X POST http://localhost:8000/v1/messages \
  --header 'content-type: application/json' \
  --header 'anthropic-version: 2023-06-01' \
  --data '{"model":"claude-sonnet-4-5-20250929","max_tokens":256,"stream":true,
           "tools":[{"name":"Bash","description":"run","input_schema":{"type":"object"}}],
           "messages":[{"role":"user","content":[{"type":"text","text":"say OK"}]}]}'
```

You want HTTP 200 and `x-straiker-verdict: allow`. Keep `max_tokens` generous while testing: a reply truncated at `stop_reason: max_tokens` looks like a block at a glance.

---

## Upgrading from 0.15.0

No config changes are required, and with `principal` unset attribution stays what it was, except:

- **A Consumer with only a custom_id is now named by it.** It used to record no user.
- **An anonymous Consumer is no longer a user.** Traffic that failed authentication and fell back to the `anonymous` Consumer used to be recorded under that Consumer's username.
- **A request can no longer supply `original`.** A Consumer without a username, or a caller on an unauthenticated route, could set `original.processed.Meta.user` and be recorded as anyone.
- **A chat agent now sees the Consumer** when the request names no user of its own (`user_name` is added).
- **New:** `principal` and `allowed_agent_names`, and `gateway.principal` / `gateway.credential` on every payload.

To record an application's end users instead of its Consumer, or to keep a job's Consumer out of the people Straiker counts, add a Consumer-scoped instance with `principal: application` or `workload` ([Who and which agent](#who-and-which-agent)).

## Upgrading from 0.14.0

No config changes.

- **The plugin now tells Straiker about the client.** The `User-Agent` and three session headers are added to the copy of the request sent to Straiker. See [What it tells Straiker about the client](#what-it-tells-straiker-about-the-client). If your policy on what leaves the gateway lists fields, add these.
- **The plugin now tells Straiker its own version and Kong's.** See [What it tells Straiker about the gateway](#what-it-tells-straiker-about-the-gateway).
- **Session ids change for clients that send `x-parent-session-id`, `x-session-id` or `x-session-affinity`.** Those requests used to get a derived id. They are now filed under the client's own id, and a subagent is filed in the session of the conversation that launched it. See [Sessions](#sessions). A conversation in progress during the upgrade continues in a new session.
- **A malformed `x-claude-code-session-id` is now ignored.** The header is used only when it is a plain token of up to 200 characters, which every Claude Code session id is. Any other value is dropped, and the session is chosen as if the header were absent.
- **Clients that send a well-formed `x-claude-code-session-id`, and clients that send no session header, are otherwise unchanged.**

## Upgrading from 0.13.0

No config changes.

- **`buffered` mode now holds streamed answers on Kong AI Gateway 2.2 and later.** On 0.13.0 a streamed request behind a Model or an AI proxy was passed through with `x-straiker-verdict: allow` and the answer was never scored. See [AI Proxy](#ai-proxy). On those routes the time to first token becomes the completion time, as it already is on Kong Gateway 3.x.
- **The plugin now runs as a handler delivered by the control plane**, such as a Konnect custom policy of type `streaming`. On 0.13.0 it failed to load there, and once loaded it failed every request. See [What the sandbox withholds](#what-the-sandbox-withholds).
- **Kong Gateway 3.x with an installed plugin is unchanged.**

## Upgrading from 0.12.x

No config changes. What you will notice:

- **`x-straiker-verdict` reports `detect`.** In 0.12.x a detect-mode finding read as `allow`. Anything alerting on the header sees the new value.
- **In `buffered` mode the header keeps the worse of the prompt's and the answer's verdicts.** In 0.12.x the answer's verdict replaced the prompt's, so a `degraded` prompt followed by a clean answer read `allow`.
- **The log record gains a `straiker` block.** See [The log record](#the-log-record). Every log-serializing plugin carries it; drop it with `custom_fields_by_lua` if you do not want it.
- **The injected `upstream_api_key` is masked in the log record.** In 0.12.x any logging plugin received it in plain text with the request headers. If one was on, rotate that key.
- **Derived session ids change.** They now seed on the first user message rather than `messages[1]`, and include the caller, so two users who open with the same words get separate sessions. A conversation that started under 0.12.x gets a new id after the upgrade. Requests carrying `x-claude-code-session-id` are unaffected.

---

## Migrating from 0.11.x

**This is a breaking change.** `straiker-coding-agent-buffered` and `straiker-coding-agent-streaming` no longer exist, and `straiker` is a different plugin that happens to share the name.

1. **Remove the old names from `KONG_PLUGINS`.** Leaving them listed is harmless; leaving them *attached* to a route is not — Kong refuses a config referencing a plugin it cannot load.
2. **One plugin per route, as before.** Replace each `straiker-coding-agent-*` instance with `straiker`.
3. **Choose the mode at the node**, not on the route. A route that used `straiker-coding-agent-buffered` needs a node running `STRAIKER_KONG_MODE=buffered`; one that used `…-streaming` needs `streaming`. If you had both on one Kong, you now need two node pools.
4. **Rewrite the config.** The fields changed:

| 0.11.x | 0.12.0 |
| --- | --- |
| `detect_url` defaulted to `…/api/v1/detect` | `detect_url` is **required** and points at `…/api/v3/detect` |
| `api_key` — Straiker Defend API key | `api_key` — integration key, `sk_agt_…`. **A v1 key returns 401 against v3** |
| `fail_open: true` | `fail_closed: false` — inverted sense, same default behaviour |
| `block` (webhook plugin) | Removed. Detect-mode is a tenant setting; the plugin honours `detect` as not-a-block |
| `max_response_bytes` | `max_body_bytes` |
| `relay_response`, `relay_timeout_ms` | Removed. Relay is implied by `streaming` mode |
| `timeout_ms: 5000` | `timeout_ms: 8000` |
| — | `upstream_api_key`, `upstream_key_header` — new, the plugin now injects the model credential |
| — | `user_ref`, `session_from_body` — new, needed for attribution on a relayed body |
| — | `client`, `agent_ref`, `format_hint` — new routing hints |

5. **Scope the route paths yourself.** The old plugins matched `/v1/messages$` in code. This one scores any POST on its route, so use a regex path and give `count_tokens` its own route with scoring off.
6. **Re-upload to Konnect.** Hybrid: upload the new `schema.lua`. Dedicated Cloud Gateways: streamed plugins have no versioning, so upload under a new name, move the instances, then delete the old ones.

---

## Troubleshooting

### Plugin not found

`plugin 'straiker' not enabled` — check the files are on every data plane node, `KONG_PLUGINS` includes `straiker` **and** `bundled`, Kong was restarted, and in Konnect hybrid that the schema was uploaded.

### `426 Upgrade Required` and no verdict header

```
{"message":"Please use HTTPS protocol"}
```

The route has no `protocols`, so Kong inferred HTTPS-only from the `https://` service URL and rejected the request at **routing**. No plugin phase ran, which is why there is no verdict header and nothing in the log. Add `protocols: ["http", "https"]`.

### `require("resty.http") not allowed within sandbox`

The gateway is on `KONG_UNTRUSTED_LUA=strict`. Set `lax`. Different from a module-not-found error: that one lists every path Lua tried, this never reaches the search.

### `x-straiker-verdict: unknown`

Straiker answered in a shape the plugin could not read, so nothing was enforced. Most likely a `detect_url` pointing at an API version whose response contract the plugin does not parse. Check the endpoint before assuming a policy problem.

### `x-straiker-verdict: degraded`

Straiker was unreachable or returned non-200. The plugin logs `… scoring failed: <reason>` at `warn`. Check egress to `detect_url`, the key, and `timeout_ms`.

### 401 from Straiker

The v3 endpoint expects a Straiker integration key, which begins `sk_agt_`. A key from an earlier API version, a key issued for a different Straiker environment than the one `detect_url` points at, or a key truncated in copy/paste all return the same 401. Check the prefix first, then confirm with your Straiker team that the key belongs to the environment you are calling.

### No events in the Straiker Console

Set `debug_preamble: true` temporarily and look for `[straiker]` in the Kong log — it prints the system-prompt shape and lead, which is what decides the client Straiker resolves. Turn it back off: it prints prompt content.

### Traffic reported as the wrong kind of agent

A system prompt only names a client Straiker has a marker for; anything unrecognised is classified on request structure, where a chat assistant and an autonomous agent look alike. On a route fronting one known application, set `client` or `agent_ref`.

---

## Limitations

- Konnect Serverless gateways cannot run custom plugins.
- A streamed plugin needs `KONG_UNTRUSTED_LUA` set to `lax` or `on`.
- The delivery mode is node-wide, not per-route.
- `streaming` cannot stop a tool before it runs; `buffered` makes time to first token the completion time.
- A handler delivered by the control plane cannot score answers in `streaming` mode where the sandbox allows no timers. Use `buffered` there, or install the plugin on the data plane.
- Running behind `ai-proxy` means this plugin sees the request AFTER any AI Proxy rewrite — see [AI Proxy](#ai-proxy).
- Buffered responses spill to an nginx temp file on disk when they exceed the proxy buffers. That is model output at rest on the data plane; size `proxy_max_temp_file_size` and treat the node's filesystem accordingly.
- Synchronous scoring adds a latency budget (default 8 s timeout, typically much faster).

---

## Security considerations

- **Attribution is only as trustworthy as the route's auth.** On an authenticated route the plugin reads the Kong Consumer, so each turn names the actual caller. With no auth plugin there is no caller to name and it falls back to the static `user_ref`, which identifies the integration rather than a person. The plugin deliberately does **not** read an `x-consumer-username` request header: on an unauthenticated route that would let a caller choose the name recorded against their own traffic. Put `key-auth`, JWT, mTLS, or OIDC on any route whose attribution you intend to rely on.
- **The `User-Agent` and the session headers are whatever the caller sends.** A caller can claim to be another client, or name any session id it likes, exactly as it already can with `x-claude-code-session-id`. Use them to group and describe traffic, not to decide who a caller is.
- Store `api_key` and `upstream_api_key` in a Kong vault. Both fields are referenceable; `request-transformer`'s headers are not, which is why the upstream credential belongs here.
- **`debug_preamble: true` writes prompt content to the node's error log**, where anyone with log access can read it and log shipping will retain it. Use it to validate an install, then turn it off.
- Alert on `x-straiker-verdict: degraded` and `unknown` so a degraded control is visible. Neither shows up as an HTTP error.
- Start in `streaming` mode, or with the tenant in detect mode, before buffering production CI.

## Related resources

- [Straiker](https://straiker.ai)
- [Kong AI Gateway](https://developer.konghq.com/ai-gateway/)
- [Kong custom plugins](https://developer.konghq.com/custom-plugins/)

## License

Apache License 2.0. See [LICENSE](LICENSE).
