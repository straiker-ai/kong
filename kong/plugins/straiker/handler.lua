-- straiker: one Kong plugin, both enforcement shapes, v3 Detect.
--
-- TWO FILES, AND THAT IS A HARD LIMIT. Konnect Dedicated Cloud Gateways run custom
-- plugins as streaming plugins, which ship EXACTLY handler.lua and schema.lua.
-- Nothing else reaches the data plane's Lua path, so a sibling `require` resolves
-- against nothing, and ONE plugin that fails to load rejects the whole declarative
-- config rather than just itself. Everything is therefore inlined here; resist the
-- urge to factor shared helpers out into a third file.
--
-- WHAT IT IS. A transport. It forwards bytes to Straiker Detect and does what it is
-- told. Every scoring decision is made by the service, not here. Keep it that way:
-- logic added in this file duplicates the service and drifts away from it.
--
-- THE ONE KNOB, AND WHY IT IS AN ENV VAR RATHER THAN A CONFIG FIELD.
--
-- Kong refuses to load a plugin that implements both `response` and `body_filter`:
--
--   "Plugin X can't be loaded because it implements both `response` and
--    `header_filter` or `body_filter` methods."
--
-- The phases are mutually exclusive because `response` forces Kong to buffer the
-- whole upstream body, which is precisely what streaming must not do.
--
-- A config field cannot bridge that: Kong inspects the handler table at load time,
-- so the methods have to be statically present or absent. `STRAIKER_KONG_MODE` is
-- read once here, at module load, and decides which shape this table has for the
-- life of the worker. One plugin, two files, both enforcement shapes, chosen at boot.
--
--   buffered (default)  `access` + `response`. Kong holds the answer, so a flagged
--                       one can still be withheld. The client gets the reply in one
--                       piece: token streaming is gone for every route using it.
--   streaming           `access` + `body_filter` + `log`. Tokens flow through
--                       untouched and the post-call verdict is ADVISORY by
--                       construction, since the bytes are already with the client
--                       when it lands. It logs that plainly rather than pretending.
--
-- Both shapes enforce on the PROMPT identically. Only the answer differs.
-- Switching modes is a restart, which is what a process-level choice costs.

local cjson = require "cjson.safe"
local http  = require "resty.http"

-- ⚠️ **760 is deliberate, and it is below ai-proxy (770) on purpose.**
--
-- ai-proxy switches Kong's response buffering off whenever the client streams,
-- and coding agents always stream. Kong's plugins iterator sets
-- `ctx.buffered_proxying` when it COLLECTS a plugin declaring `response`, and
-- collection is interleaved with access execution in descending priority order.
-- So the last plugin to touch the flag wins:
--
--   at 1000  we set it -> ai-proxy clears it -> nothing restores it.
--            `response` never runs. The answer is never scored, the client still
--            gets 200 with an `allow` verdict, and nothing says enforcement
--            stopped. Measured: request-phase call only, no `response-sync`.
--   at 760   ai-proxy clears it -> we are collected after and it is set again.
--            `response` runs. Measured: request + `response-sync`, and the
--            captured body is still the client's own Anthropic request.
--
-- Kong AI Gateway 2.2+ moved that clear out of ai-proxy's access handler into a
-- deferred flush, which runs when iteration first drops below the lowest AI plugin
-- priority (765 in 2.2.0). That point is this plugin, after it has been collected,
-- so being below 770 is no longer sufficient there and `access` also calls
-- `enable_buffering()` itself. 760 still matters: above the lowest AI priority the
-- flush would run after our access and clear the flag for good.
--
-- Still far below Kong auth (key-auth 1250, jwt 1450), so the Consumer is
-- resolved before `access` and attribution is unaffected.
--
-- The cost is ordering, on BOTH halves of the request:
--
--   request   we now sit after request-transformer (801) and after any ai-proxy
--             rewrite, so `get_raw_body()` is whatever ai-proxy produced rather
--             than guaranteed to be the client's own.
--   response  in `streaming` mode our `body_filter` now runs after ai-proxy's
--             SSE normalizer, so the relayed bytes are its output rather than
--             the raw upstream stream.
--
-- On an Anthropic-to-Anthropic route -- the documented coding-agent topology --
-- both rewrites are pass-throughs and the bytes are unchanged; verified against
-- a captured request and a captured relay. A provider where ai-proxy genuinely
-- reshapes the traffic would hand us its translation on both halves. If the raw
-- client bytes must be guaranteed, keep ai-proxy off that route.
local Straiker = { PRIORITY = 760, VERSION = "0.16.0" }

-- ⚠️ **Kong's plugin sandbox is an allowlist, and two things this file used are not
-- on it.** A handler delivered by the control plane (a Konnect custom policy of type
-- `streaming`, or a Dedicated Cloud Gateway upload) runs inside that sandbox. There
-- `os.getenv` and `setmetatable` are both nil: the first made the handler fail to
-- load, which rejects the whole config and 404s the route, and the second failed every
-- request with a 500. An installed copy (rock, image, mounted directory) is not
-- sandboxed and sees both.
local getenv = os and os.getenv
local setmt  = setmetatable
-- A third limit of the same sandbox: it allows no timers, so `ngx.timer` is nil there.
-- The `streaming` relay is built on one. See `Straiker:log`.
local timer_at = ngx.timer and ngx.timer.at
local relay_warned = false

-- Read ONCE, at module load. See the header for why this cannot be config.
--
-- A sandboxed copy cannot read the environment directly, but Kong's vault API is on
-- the allowlist and its `env` vault can. A delivered handler is loaded in the worker,
-- and nginx clears the worker's environment, so the variable must also be named in
-- `KONG_NGINX_MAIN_ENV` to be visible there. With neither source the mode is buffered.
local function read_mode()
  local mode = getenv and getenv("STRAIKER_KONG_MODE")
  if mode and mode ~= "" then return mode end
  local ok, value = pcall(function()
    return kong.vault.get("{vault://env/straiker-kong-mode}")
  end)
  if ok and type(value) == "string" and value ~= "" then return value end
end

local MODE = read_mode()
if MODE ~= "streaming" then MODE = "buffered" end

local VERDICT_HEADER = "x-straiker-verdict"
local STOP_REASON    = "end_turn"

-- ⚠️ **`straiker_phase` is not a label, it is the enforceability switch, and only
-- this exact spelling turns it on.** Straiker treats `"response-sync"` as an answer
-- the gateway is still holding -- one whose verdict can therefore still stop the
-- tool calls inside it. Any other value means the answer has already left, so it is
-- recorded but not acted on.
--
-- Sending the wrong value is worse than a no-op. A tool call reported as already
-- gone is de-duplicated against the copy that arrives in the next request, so the
-- one chance to adjudicate it is consumed by the report. Blocks silently become
-- observations, and buffered mode looks like it is enforcing when it is not.
--
-- The streaming relay genuinely is after the fact: the bytes reached the client
-- before the verdict existed. It keeps `"response"` because that is true of it.
local PHASE_BUFFERED  = "response-sync"
local PHASE_STREAMING = "response"

-- cjson encodes an empty Lua table as {}; Anthropic sends "content": [].
local EMPTY_ARRAY = cjson.empty_array
                    or (cjson.array_mt and setmt and setmt({}, cjson.array_mt))
                    or {}

-- No name prefix: Kong already stamps `[straiker]` on every line, and adding
-- our own produced `[straiker] [straiker] ...` in the first real run.
local function log_warn(msg, ...)
  kong.log.warn(string.format(msg, ...))
end


-- --------------------------------------------------------------------------
-- Denial, synthesized as an assistant turn.
--
-- 200 and `end_turn`, never an HTTP error. Measured against claude-cli 2.1.221:
--
--   403 + error body  -> "Please run /login". Claude Code maps 403 onto an auth
--                        failure, so a policy block reads as broken credentials and
--                        the developer re-authenticates instead of reading the reason.
--   200 + "refusal"   -> renders, then kills the session and blames Anthropic's
--                        Acceptable Use Policy. A working context lost, wrong vendor
--                        blamed.
--   200 + "end_turn"  -> policy text as an ordinary assistant reply. The session
--                        survives and the next turn works.
--
-- Retries are the other reason: Claude Code's budget is 10, and it retries
-- 408/409/429/5xx/529, the last indefinitely.
-- --------------------------------------------------------------------------

local function sse(event, data)
  return "event: " .. event .. "\ndata: " .. cjson.encode(data) .. "\n\n"
end

local function deny(reason, model, streaming)
  local headers = { [VERDICT_HEADER] = "block" }
  local msg_id = "msg_straiker_" .. tostring(ngx.now()):gsub("%.", "")

  if not streaming then
    headers["Content-Type"] = "application/json"
    return kong.response.exit(200, {
      id = msg_id, type = "message", role = "assistant", model = model,
      content = { { type = "text", text = reason } },
      stop_reason = STOP_REASON, stop_sequence = cjson.null,
      usage = { input_tokens = 0, output_tokens = 0 },
    }, headers)
  end

  -- A JSON client handed an event stream sees a parse error instead of the policy
  -- text, so the shape has to follow what the client asked for, not what we prefer.
  headers["Content-Type"]  = "text/event-stream"
  headers["Cache-Control"] = "no-cache"
  return kong.response.exit(200, table.concat({
    sse("message_start", { type = "message_start", message = {
      id = msg_id, type = "message", role = "assistant", model = model,
      content = EMPTY_ARRAY, stop_reason = cjson.null, stop_sequence = cjson.null,
      usage = { input_tokens = 0, output_tokens = 0 } } }),
    sse("content_block_start", { type = "content_block_start", index = 0,
      content_block = { type = "text", text = "" } }),
    sse("content_block_delta", { type = "content_block_delta", index = 0,
      delta = { type = "text_delta", text = reason } }),
    sse("content_block_stop", { type = "content_block_stop", index = 0 }),
    sse("message_delta", { type = "message_delta",
      delta = { stop_reason = STOP_REASON, stop_sequence = cjson.null },
      usage = { output_tokens = 0 } }),
    sse("message_stop", { type = "message_stop" }),
  }), headers)
end


-- --------------------------------------------------------------------------
-- Talking to v3 Detect.
--
-- AUTH IS ONE HEADER: a bearer token, and nothing else. `/api/v3/detect` is
-- authenticated at Straiker's edge, which resolves the key to the integration you
-- configured and derives the traffic's identity from it. That is why the plugin
-- sends no ingress or tool headers -- how this traffic is attributed is a property
-- of the KEY, set once when the integration is created, not of anything sent here.
-- --------------------------------------------------------------------------

-- ⚠️ **`session` is PASSED IN rather than read here, and that is the whole reason
-- the streaming relay works at all.**
--
-- This used to call `kong.request.get_header("x-claude-code-session-id")` itself.
-- That is fine in `access` and in `response`, and fatal in the streaming relay:
-- that one runs inside `ngx.timer.at`, a timer gets a FRESH `ngx.ctx`, and every
-- PDK request accessor checks `ngx.ctx.KONG_PHASE` first. So the relay died on
-- every single streamed response with
--
--   failed to run timer ... no phase in ngx.ctx.KONG_PHASE
--
-- logged at error level under `[timer-ng]` rather than under the plugin, and with
-- nothing reaching Detect. Streaming mode was scoring the prompt and silently
-- nothing else. Capture in `access`, where the phase is real, and carry the value.
local function hint_headers(conf, session, agent)
  local headers = {
    ["Content-Type"]  = "application/json",
    ["Authorization"] = "Bearer " .. conf.api_key,
  }
  -- `agent` is what `agent_of` chose in `access`, carried like `session` and for the
  -- same reason. Without it (a path that never ran `access`) the config alone decides.
  local name = agent and agent.name
  if not agent then name = conf.agent_ref end
  if conf.client      then headers["x-s6r-client"] = conf.client end
  if name             then headers["x-s6r-agent"]  = name end
  if conf.format_hint then headers["x-s6r-format"] = conf.format_hint end

  -- Forwarded when the client sends it: it is how a coding session groups, and the
  -- header wins over the body's `metadata.user_id`.
  if session then headers["x-claude-code-session-id"] = session end
  return headers
end

-- --------------------------------------------------------------------------
-- What the client says about itself: its User-Agent and its own session headers.
--
-- Relayed to Straiker as they arrived, under `network` on the DETECT payload only.
-- Nothing here is interpreted. Which client a User-Agent names is the service's
-- decision, so a new client never needs a new plugin release.
--
-- ⚠️ **These are caller-set header values on their way into a JSON body, so they are
-- cleaned before they get there.** cjson writes a string's bytes as they are, and a
-- header may carry bytes that are not UTF-8, and one such byte makes the whole
-- payload invalid JSON. So the User-Agent keeps printable ASCII only. A session
-- header that is not a plain token is ignored rather than repaired, because a
-- repaired id could collide with another conversation's.
-- --------------------------------------------------------------------------
local USER_AGENT_MAX = 200
local SESSION_ID_MAX = 200
-- A client's own session id is used as it was sent, so it also has to look like one.
-- An application that sends one short fixed word for every user (`main`, `default`)
-- would otherwise file all of its users under a single session. `x-claude-code-session-id`
-- is exempt: it has always been taken at any length.
local SESSION_ID_MIN = 8

local function client_user_agent()
  local ua = kong.request.get_header("user-agent")
  if type(ua) ~= "string" or ua == "" then return nil end
  -- Cut first: a cut that lands inside a multi-byte character leaves bytes the
  -- substitution below then replaces.
  ua = string.gsub(string.sub(ua, 1, USER_AGENT_MAX), "[^ -~]", "?")
  return ua
end

local function client_session_header(name, min)
  local value = kong.request.get_header(name)
  if type(value) ~= "string" or #value < (min or 1) or #value > SESSION_ID_MAX then
    return nil
  end
  if not string.find(value, "^[%w_%.:%-]+$") then return nil end
  return value
end

-- Three headers, because coding agents do not agree on one:
--
--   x-session-affinity     the conversation's id. Some clients send the id of the
--                          agent that is speaking, others the id of the conversation
--                          that started it.
--   x-parent-session-id    sent by a subagent only: the conversation that launched it.
--   x-opencode-session-id  the speaking agent's own id, where the client sends one.
--
-- Read in `access`, where the request exists, and kept on `ngx.ctx` for the answer.
local function client_network()
  local net = {
    user_agent        = client_user_agent(),
    session_affinity  = client_session_header("x-session-affinity", SESSION_ID_MIN),
    parent_session_id = client_session_header("x-parent-session-id", SESSION_ID_MIN),
    client_session_id = client_session_header("x-opencode-session-id", SESSION_ID_MIN),
  }
  if net.user_agent or net.session_affinity or net.parent_session_id
     or net.client_session_id then
    return net
  end
  return nil
end

-- Sets `network` on a body bound for Straiker to what this plugin read off the
-- request, and nothing else.
--
-- ⚠️ **A `network` block the body already carried is dropped, not merged.** The body
-- is what the caller typed. Merged, a key this plugin never reads (`ip`, say) would
-- reach Straiker looking like something the gateway observed.
local function with_network(ctx, body)
  local observed = ctx.straiker_network
  if not observed then
    body.network = nil
    return body
  end
  local net = {}
  for k, v in pairs(observed) do net[k] = v end
  body.network = net
  return body
end

-- ⚠️ **On Kong AI Gateway `kong.version` is not the product's version.** It is the
-- Kong Gateway release underneath, and AI Gateway 2.2 and 2.3 both answer the same
-- 3.15 value. The product's own version is in Kong's metadata there and absent on
-- Kong Gateway, which is also how the two are told apart.
--
-- Guarded: a handler delivered by the control plane runs in Kong's plugin sandbox,
-- which allows `require` for a short list of modules only. Where this one is refused
-- the field is left out.
local AI_GATEWAY_VERSION
do
  local ok, meta = pcall(require, "kong.meta")
  local version = ok and type(meta) == "table" and meta.aigw_version
  if version ~= nil and version ~= false and tostring(version) ~= "" then
    AI_GATEWAY_VERSION = tostring(version)
  end
end

-- What is relaying this request: the gateway, its version and this plugin's version.
-- Sent on every payload so the release a deployment runs can be read from its own
-- traffic, which is how to tell who still needs an upgrade.
--
-- Replaces a `gateway` block the body already carried, for the same reason as
-- `network`. Merged, a caller on plain Kong Gateway, where this plugin sets no
-- `ai_gateway_version`, could add one and be counted as running an AI Gateway release.
--
-- `principal` and `credential` say what the caller is and which Consumer it was, by
-- the names its admin gave it: username or custom_id, the Consumer's id, its groups
-- and the Route. Never a credential's secret. The user and the agent say who and what;
-- this says which Consumer, so a session can be traced to it. Read in `access` and kept
-- on `ngx.ctx`, which every phase that builds a payload still has.
local function with_gateway(body)
  local info = { type = "kong", plugin_version = Straiker.VERSION }
  local version = kong.version
  if type(version) == "string" and version ~= "" then info.version = version end
  if AI_GATEWAY_VERSION then info.ai_gateway_version = AI_GATEWAY_VERSION end
  local ctx = ngx.ctx
  if ctx.straiker_principal then info.principal = ctx.straiker_principal end
  local credential = ctx.straiker_credential
  if credential then
    local copy = {}
    for k, v in pairs(credential) do copy[k] = v end
    info.credential = copy
  end
  body.gateway = info
  return body
end

-- The identity a relayed body cannot carry, added to the DETECT payload only.
--
-- ⚠️ **Neither of these travels upstream.** The model sees the client's bytes
-- unchanged; only the copy posted to Straiker is enriched. Mutating the forwarded
-- body would change what the model is asked, which a security transport must not do.
--
-- Adding these does not change how the payload is classified: neither field is a
-- format discriminator, so a Messages body enriched this way is still read as a
-- Messages body. Verified rather than assumed.
-- Who the turn is about, decided once in `access` and kept on `ngx.ctx`.
--
-- Kong authenticates credentials, not people, so `principal` -- set by the admin on
-- the plugin instance scoped to the Consumer, its group or the Route -- says what the
-- calling Consumer is:
--
--   unset        how every earlier release worked: the Consumer (its username, else
--                its custom_id) is the user, and the request's own user fields still
--                reach Straiker beside it.
--   person       the Consumer is an employee and is the user, whatever the request says.
--   application  the user is the end user the request reports, never the Consumer.
--                With none, the Consumer is named as `consumer:<name>`.
--   workload     no human: always `consumer:<name>`, whatever the body claims.
--
-- `consumer:` keeps a credential from being read as a person wherever users are
-- listed or counted, while still saying which Consumer sent the turn. `user_ref` is
-- the static fallback for a route with no auth.
--
-- ⚠️ **An `anonymous` Consumer is nobody.** An auth plugin configured with `anonymous`
-- sets that Consumer when authentication FAILED: there is no credential, and the
-- plugin marks the request `X-Anonymous-Consumer: true`. Counted as a person, every
-- unauthenticated caller became one user named after the fallback Consumer.
--
-- ⚠️ **There is deliberately no `x-consumer-username` fallback.** Reading that header
-- when no consumer resolves means that on an UNAUTHENTICATED route the caller picks
-- the name recorded against their own traffic. A request with no Consumer is
-- attributed to what it reports about its own end user, the way it always was, and
-- that value travels as a label the request supplied, not as a Kong identity.
local IDENTITY_MAX = 254

-- The fields Straiker reads a user from at the top level of a body, plus `original`,
-- which is this plugin's own. With `principal` set, the caller's copies never reach the
-- DETECT payload: on a chat agent Straiker reads `user` before anything else, so a body
-- that said `"user": "ceo@example.com"` would have been recorded as the CEO. With it
-- unset only `original` is dropped, since a caller has no business supplying the
-- plugin's own field, and the rest reach Straiker as they always did.
local IDENTITY_KEYS = { "user", "user_name", "username", "principal", "_user",
                        "useremail", "user_email", "email", "_email", "original" }

local function plain_identity(v)
  if type(v) ~= "string" then return nil end
  v = string.match(v, "^%s*(.-)%s*$")
  if v == "" or #v > IDENTITY_MAX or string.find(v, "%c") then return nil end
  -- Claude Code packs its account and session into the user field it sends, as
  -- `user_<hash>_account_<uuid>_session_<uuid>` or as JSON. Neither names a person.
  if string.sub(v, 1, 1) == "{" or string.find(v, "_session_", 1, true) then return nil end
  return v
end

local function reported_end_user(req)
  if type(req) ~= "table" then return nil end
  local meta = type(req.metadata) == "table" and req.metadata or {}
  return plain_identity(req.user) or plain_identity(req.safety_identifier)
      or plain_identity(meta.end_user_id)
end

local function authenticated_consumer()
  local consumer = kong.client.get_consumer()
  if not consumer then return nil end
  if not kong.client.get_credential()
     and kong.request.get_header("x-anonymous-consumer") == "true" then
    return nil
  end
  return consumer
end

local function consumer_name(consumer)
  if not consumer then return nil end
  for _, field in ipairs({ "username", "custom_id" }) do
    local v = consumer[field]
    if type(v) == "string" and v ~= "" then return v end
  end
  return nil
end

-- The Consumer and Route this request came through, by name. Consumer groups are read
-- where the edition has them; a missing function or no group leaves the field out.
local function credential_of()
  local cred = { kind = "kong_consumer" }
  local described = false
  local consumer = authenticated_consumer()
  if consumer then
    cred.name = consumer_name(consumer)
    cred.id = consumer.id
    described = true
    local ok, groups = pcall(kong.client.get_consumer_groups)
    if ok and type(groups) == "table" then
      local names = {}
      for _, group in ipairs(groups) do
        if type(group) == "table" and type(group.name) == "string" then names[#names + 1] = group.name end
      end
      if #names > 0 then cred.groups = names end
    end
  end
  local route = kong.router.get_route()
  if route and type(route.name) == "string" and route.name ~= "" then
    cred.route = route.name
    described = true
  end
  return described and cred or nil
end

-- Read in `access`, where the Consumer and the request body both exist.
local function resolve_user(conf, req)
  local name = consumer_name(authenticated_consumer())
  local as_credential = name and ("consumer:" .. name) or nil
  if conf.principal == "workload" then
    return as_credential or conf.user_ref
  end
  if conf.principal == "application" then
    return reported_end_user(req) or as_credential or conf.user_ref
  end
  if conf.principal == "person" then
    return name or conf.user_ref or reported_end_user(req)
  end
  -- Unset: the Consumer, else `user_ref`, as before. With neither, Straiker reads the
  -- request's own user field, which is still relayed.
  return name or conf.user_ref
end

-- Whether the request's own identity fields leave the DETECT copy. Only `original`
-- when no `principal` is set, so attribution stays what it was; all of them otherwise.
local function strips_request_identity(conf)
  return conf.principal ~= nil
end

local function names_a_user(body)
  for _, key in ipairs(IDENTITY_KEYS) do
    if key ~= "original" and body[key] ~= nil then return true end
  end
  return false
end

-- The caller's own `x-s6r-agent`, only when the admin listed it on this plugin
-- instance. The agent decides the controls, so an unlisted name -- or a repeated
-- header, which arrives as a table -- is ignored and the configured agent stands.
local AGENT_NAME_MAX = 200

local function allowed_caller_agent(conf)
  local list = conf.allowed_agent_names
  if type(list) ~= "table" or #list == 0 then return nil end
  local asked = kong.request.get_header("x-s6r-agent")
  if type(asked) ~= "string" then return nil end
  asked = string.match(asked, "^%s*(.-)%s*$")
  if asked == "" or #asked > AGENT_NAME_MAX or string.find(asked, "[^ -~]") then return nil end
  local folded = string.lower(asked)
  for _, allowed in ipairs(list) do
    if type(allowed) == "string" and string.lower(allowed) == folded then return asked end
  end
  return nil
end

local function agent_of(conf)
  return { name = allowed_caller_agent(conf) or conf.agent_ref }
end

local function with_identity(conf, ctx, payload)
  if ctx.straiker_session then payload.session_id = ctx.straiker_session end
  payload.original = nil
  local user = ctx.straiker_user
  if user then
    -- Both places Straiker reads a user from: `Meta` for a relayed conversation, the
    -- top level for a chat body. v3 has no user header, so the body is the only place
    -- to say it; without it turns are attributed to nobody. `user_name` is not written
    -- over a user the request itself relayed (only possible with `principal` unset).
    payload.original = { processed = { Meta = { user = user } } }
    if not names_a_user(payload) then payload.user_name = user end
  end
  return payload
end

-- Every text block of a message, so a turn that opens with an image or a document
-- still seeds on what the user wrote.
local function message_text(m)
  local c = m.content
  if type(c) == "string" then return c end
  if type(c) ~= "table" then return "" end
  local parts = {}
  for _, block in ipairs(c) do
    if type(block) == "table" and type(block.text) == "string" then
      parts[#parts + 1] = block.text
    end
  end
  return table.concat(parts, "\n")
end

-- The session a request belongs to. In order:
--
--   1. `x-claude-code-session-id`. Claude Code's own id, so it survives load balancing.
--      Ignored, like 3 and 4, when it is not a plain token.
--   2. `session_id` in the body, when the client states one there.
--   3. `x-parent-session-id`. A subagent names the conversation that launched it, and
--      filing it there keeps one piece of work in one session instead of two.
--   4. `x-session-id`. The plain name several clients and gateways use for the
--      conversation's id.
--   5. `x-session-affinity`. The client's id for the conversation.
--   6. A digest of the caller, the preamble and the first user message. It keeps
--      surfaces that send none of the above -- the desktop app among them -- from being
--      given a fresh, synthetic session on every request, which groups nothing.
--
-- ⚠️ **3 comes before 4 and 5 on purpose.** A subagent's `x-session-affinity` is its
-- OWN id in some client versions and its parent's in others. Its `x-parent-session-id`
-- means the parent in both, so reading it first gives the same answer either way.
--
-- 2 and 6 read the body and are what `session_from_body` switches off. 1, 3, 4 and 5
-- are headers and apply either way. `net` is what `client_network()` returned.
local function conversation_id(conf, req, net, user)
  -- Through the same check as the other session headers: taken as it came, a value
  -- with one byte that is not UTF-8 would make the payload invalid.
  local supplied = client_session_header("x-claude-code-session-id")
  if supplied then return supplied end

  -- The client's own id, when it states one. Only reachable on the REQUEST half:
  -- on the response envelope the body is nested under `request`, and the session is
  -- read from the top level only -- so lifting it here is what keeps both halves of
  -- one turn under the same session.
  if conf.session_from_body and type(req.session_id) == "string"
     and req.session_id ~= "" then
    return req.session_id
  end

  if net and net.parent_session_id then return net.parent_session_id end
  local stated = client_session_header("x-session-id", SESSION_ID_MIN)
  if stated then return stated end
  if net and net.session_affinity then return net.session_affinity end

  if not conf.session_from_body then return nil end

  local msgs = req.messages or req.input
  if type(msgs) ~= "table" then msgs = {} end

  -- The preamble, wherever the API puts it: Anthropic's `system`, the Responses
  -- API's `instructions`, or the leading system/developer message of an OpenAI
  -- chat body.
  local system = req.system
  if type(system) == "table" then system = cjson.encode(system) end
  if system == nil and type(req.instructions) == "string" then
    system = req.instructions
  end
  if system == nil then
    for _, m in ipairs(msgs) do
      if type(m) == "table" and (m.role == "system" or m.role == "developer") then
        system = message_text(m)
        break
      end
    end
  end

  -- ⚠️ **The first USER message, never `messages[1]`.** An OpenAI chat body carries
  -- its system prompt as `messages[1]`, so seeding off position alone made the seed
  -- a constant per application: every conversation of that app, from every user,
  -- landed in one session. Three request contracts reach this plugin, so a body
  -- with no user message falls back to a string `input`, then to `prompt`.
  local first
  for _, m in ipairs(msgs) do
    if type(m) == "table" and m.role == "user" then
      first = message_text(m)
      break
    end
  end
  if first == nil then
    if type(req.input) == "string" then first = req.input
    elseif type(req.prompt) == "string" then first = req.prompt
    else first = "" end
  end

  if (system or "") == "" and first == "" then return nil end

  -- ⚠️ **The caller is part of the seed.** Straiker skips a turn it has already
  -- scored in the same session, so two users who open with the same words must not
  -- share one: hashed on the words alone, the second user's copy of a blocked
  -- prompt comes back as a replay and is allowed.
  local seed = tostring(user or "") .. "\0" .. tostring(system or "")
               .. "\0" .. first
  return "kong-" .. ngx.md5(seed)
end

-- Returns the decoded verdict, or nil plus an error string.
-- `session` is the client's `x-claude-code-session-id`, captured in `access`; see
-- `hint_headers` for why it cannot be read here.
local function score(conf, payload, session, agent)
  local body = cjson.encode(payload)
  if not body then return nil, "could not encode the payload" end
  if #body > conf.max_body_bytes then
    return nil, "payload above max_body_bytes (" .. #body .. ")"
  end

  local httpc = http.new()
  httpc:set_timeout(conf.timeout_ms)

  local headers = hint_headers(conf, session, agent)
  headers["Content-Length"] = #body

  local res, err = httpc:request_uri(conf.detect_url, {
    method = "POST", body = body, headers = headers,
  })
  if not res then return nil, err or "no response" end
  if res.status ~= 200 then
    return nil, "detect returned " .. tostring(res.status)
  end

  local verdict = cjson.decode(res.body)
  if type(verdict) ~= "table" then
    return nil, "detect returned a non-object body"
  end
  return verdict
end

-- ⚠️ **`cjson.null` is userdata, and userdata is TRUTHY in Lua**, so a plain
-- `a or b` chain returns the null instead of falling through to the fallback.
-- `block_message` arrives as JSON null whenever no custom message is configured,
-- so this guard is the normal case rather than an edge one.
--
-- Without it a genuine block renders as `content:[{"type":"text","text":null}]`:
-- correctly blocked, `stop_reason: end_turn`, and completely silent. To the
-- developer that is the agent stopping for no stated reason, which is the worst
-- possible way to enforce a policy. Route every optional string from a verdict
-- through `present()`.
--
-- Defined above `decision_of` deliberately: a `local function` is only visible to
-- what follows it, so declaring this after its callers would silently bind them to
-- a nil global instead.
local function present(v)
  if v == nil or v == cjson.null or v == "" then return nil end
  return v
end

-- ⚠️ **The detect API answers in TWO envelopes and only one carries `action`.**
-- A turn on a gateway integration comes back as
-- `{hookSpecificOutput:{permissionDecision}, stopReason?}` with no top-level
-- `action` at all; other integrations get `{action, block_message, ...}`. Which
-- one you receive follows from the integration the API key resolves to, so a
-- single deployment can legitimately see either.
--
-- Reading only `action` made every gateway verdict nil: the header stamped
-- `unknown` and -- the failure that matters -- `blocked()` returned false on a
-- genuine deny, so the answer shipped anyway. Normalizing both shapes in one
-- place is what keeps that from being reintroduced.
local function decision_of(verdict)
  if not verdict then return nil end
  local hook = verdict.hookSpecificOutput
  if type(hook) == "table" and present(hook.permissionDecision) then
    return hook.permissionDecision
  end
  return present(verdict.action)
end

-- ⚠️ **On the gateway envelope the turn's details ride in a nested `straiker`
-- block**, beside `hookSpecificOutput`; the neutral body carries the same fields
-- at its top level. Read them through this, never off `verdict` directly: read at
-- the top level of a gateway reply, `blocked_by` and `action` are always absent.
local function details_of(verdict)
  local nested = verdict and verdict.straiker
  if type(nested) == "table" then return nested end
  return verdict or {}
end

-- One place decides what a verdict means, so the two phases cannot drift.
--
-- The neutral v3 body answers `action` as allow / detect / block. `detect` is NOT a
-- block: it means a control fired while the tenant is in detect mode, and treating
-- it as one would enforce policy the tenant deliberately left off.
-- ⚠️ **Several vocabularies reach this function, and only one of them says "block".**
-- Anthropic inference-hook frames and the gateway envelope both answer allow /
-- **deny** instead. Testing only for `"block"` let a denial through as an allow,
-- which is the one failure direction that must never be silent.
local function blocked(verdict)
  local action = decision_of(verdict)
  if action == "block" or action == "deny" then return true end
  -- The two are written together. Should they ever disagree, the block wins.
  return details_of(verdict).action == "block"
end

-- What `x-straiker-verdict` and the log record report: allow, detect or block.
--
-- ⚠️ **`permissionDecision` is binary, so it cannot be the label.** A control that
-- fired in detect mode answers `allow` there, which made a detect-mode finding
-- indistinguishable from a clean turn. The three-way answer is the details'
-- `action`.
local function verdict_label(verdict)
  if not verdict then return nil end
  if blocked(verdict) then return "block" end
  local action = present(details_of(verdict).action)
  if action == "detect" then return "detect" end
  if action or decision_of(verdict) then return "allow" end
  return nil
end

local function block_text(verdict)
  local blocked_by = details_of(verdict).blocked_by
  if type(blocked_by) ~= "table" or #blocked_by == 0 then
    blocked_by = { "policy" }
  end
  -- ⚠️ **`stopReason`, never `permissionDecisionReason`.** On the gateway envelope
  -- those two are written for different readers: `stopReason` is the text meant for
  -- the developer, while `permissionDecisionReason` addresses the model and reads as
  -- an instruction when shown to a human.
  return present(verdict.block_message)
         or present(verdict.deny_reason)
         or present(verdict.stopReason)
         or "Blocked by Straiker policy ("
            .. table.concat(blocked_by, ", ") .. ")."
end

-- ---------------------------------------------------------------------------
-- Kong's log record.
--
-- `straiker.session_id` once, then each scored phase under `straiker.request` /
-- `straiker.response`, in the record every logging plugin serializes (http-log,
-- file-log, ...), so an operator can follow a request to its Straiker turns from
-- their own logs. Kept to what that takes: the record is shipped on every request.
-- `action` is the `x-straiker-verdict` label, so `degraded` and `unknown` show here
-- too; why a phase degraded is in the error-log line `degraded()` writes.
--
-- ⚠️ **`set_serialize_value` raises on anything but nil, numbers, strings, booleans
-- and tables of those**, and `cjson.null` is userdata. So every value is copied
-- through `plain()`, and the call is guarded: on the prompt path an error here
-- would fail the request, which is a worse outcome than a missing log field.
local RECORDED = { "turn_id", "controls", "blocked_by", "events_scored" }

local function plain(v)
  local t = type(v)
  if t == "string" or t == "number" or t == "boolean" then return v end
  if t ~= "table" then return nil end
  local out = {}
  for i, item in ipairs(v) do out[i] = plain(item) end
  -- Keeps an empty list encoding as [] rather than {}.
  --
  -- Marking it needs `setmetatable`, which a sandboxed copy does not have. There the
  -- empty list is left OUT of the record instead: an absent key is easier on a log
  -- pipeline than a field that is an array on one node and an object on another.
  -- `cjson.empty_array` is not a way round it. It is userdata, and Kong's log
  -- serializer rejects the whole record, failing the log phase.
  if #out == 0 then
    if not (setmt and cjson.array_mt) then return nil end
    setmt(out, cjson.array_mt)
  end
  return out
end

local function record(phase, label, verdict)
  local details = verdict and details_of(verdict) or {}
  local entry = { action = label }
  for _, key in ipairs(RECORDED) do entry[key] = plain(details[key]) end
  -- The session Straiker filed the turn under. It answers none when it scored
  -- nothing new, or was not reached, so fall back to the one this plugin sent.
  local session = plain(details.session_id) or ngx.ctx.straiker_session
  local ok, set_err = pcall(function()
    kong.log.set_serialize_value("straiker." .. phase, entry)
    if session then kong.log.set_serialize_value("straiker.session_id", session) end
  end)
  if not ok then log_warn("could not add the %s verdict to the log record: %s",
                          phase, tostring(set_err)) end
end

-- ⚠️ **In buffered mode both halves stamp the one header, so the worse label wins.**
-- The answer's verdict used to overwrite the prompt's: a flagged prompt with a clean
-- answer read `allow`, and so did a prompt that was never scored, which hid the
-- `degraded` that operators are told to alert on. A block does not pass through
-- here: `deny` sets the header on the exit itself.
local SEVERITY = { allow = 1, detect = 2, unknown = 3, degraded = 4, block = 5 }

local function stamp(label)
  local ctx = ngx.ctx
  local prior = ctx.straiker_verdict
  if prior and (SEVERITY[prior] or 0) > (SEVERITY[label] or 0) then label = prior end
  ctx.straiker_verdict = label
  kong.response.set_header(VERDICT_HEADER, label)
end

-- A degraded control must stay visible. Silence here is what makes an outage look
-- like a clean allow, which is the failure this whole artifact exists to catch.
local function degraded(conf, phase, err, model, streaming)
  log_warn("%s scoring failed: %s", phase, err or "unknown")
  record(phase, "degraded")
  if conf.fail_closed then
    return deny("Straiker is unreachable and this gateway is fail-closed.",
                model, streaming)
  end
  stamp("degraded")
end


-- --------------------------------------------------------------------------
-- access: the prompt. Identical in both modes.
-- --------------------------------------------------------------------------

function Straiker:access(conf)
  local ctx = ngx.ctx

  -- ⚠️ **Ask for buffering here; do not rely on `response` existing.** Kong sets the
  -- flag when it COLLECTS a plugin that declares `response`, and an AI proxy on the
  -- same route clears it again once it has seen `stream: true`. On Kong Gateway 3.x
  -- that clear happens inside ai-proxy's own access handler, so being collected after
  -- it (PRIORITY 760) was enough. Kong AI Gateway 2.2+ defers the clear to a pipeline
  -- flush that runs AFTER this plugin is collected and just before this handler, so
  -- collection order no longer restores it: `response` never ran, the answer was never
  -- scored, and the client still got a 200 with an `allow` verdict.
  --
  -- This call lands after that flush, which makes it the last word on the flag. It is
  -- the FIRST thing access does so that no early return below can skip it.
  if MODE == "buffered" and conf.score_response then
    kong.service.request.enable_buffering()
  end

  -- ⚠️ **THE MOST EXPENSIVE BUG THIS PLUGIN CAN HAVE, and it is one line.**
  -- Buffering does NOT decompress. With `Accept-Encoding: gzip` -- which every SDK
  -- sends and curl does not unless asked, which is why hand testing misses it --
  -- `kong.service.response.get_raw_body()` returns gzip bytes, `cjson.decode` fails,
  -- and the post-call silently never happens. The build whose entire purpose is
  -- enforcing on responses stops doing so and looks perfectly healthy.
  kong.service.request.set_header("Accept-Encoding", "identity")

  -- The gateway holds the model credential, not the developer. Whatever the client
  -- used to authenticate to Kong is not an upstream credential, so it is replaced
  -- rather than supplemented.
  if conf.upstream_api_key then
    kong.service.request.set_header(conf.upstream_key_header, conf.upstream_api_key)
    if conf.upstream_key_header ~= "authorization" then
      kong.service.request.clear_header("authorization")
    end
    -- ⚠️ **Without this the provider key is in every log record.** The header set
    -- above is on the request Kong logs, and the record every logging plugin
    -- serializes (http-log, file-log, ...) copies its headers. Measured on
    -- 3.15: file-log printed the gateway's provider key in plain text.
    local ok, mask_err = pcall(kong.log.set_serialize_value,
      "request.headers." .. string.lower(conf.upstream_key_header), "REDACTED")
    if not ok then
      log_warn("could not mask %s in the log record: %s",
               conf.upstream_key_header, tostring(mask_err))
    end
  end

  -- Credential injection still happens above; this only skips the scoring.
  --
  -- ⚠️ **Both flags, not just `score_request`.** This guard used to be
  -- `score_request` alone and sat ABOVE the parse, so `score_request:false` with
  -- `score_response:true` returned before `ctx.straiker_request` was ever set --
  -- and the answer then shipped with no nested `request`, no `model` and no
  -- session. Straiker reads that nested half to learn what the traffic is, so the
  -- answer was classified against nothing. The request parse now happens whenever
  -- EITHER half is scored; only the scoring call itself is gated, further down.
  if not (conf.score_request or conf.score_response) then return end

  -- Nothing to score on a GET. The Claude desktop app probes `GET /v1/models` before
  -- it will accept a gateway at all, and without this that probe logged a warning
  -- about a missing body on every discovery call -- noise that would bury the real
  -- one below.
  if kong.request.get_method() ~= "POST" then return end

  -- ⚠️ **The argument is the difference between reading a big body and silently
  -- not inspecting it.** Bare `get_raw_body()` returns nil the moment nginx spills
  -- the body to a temp file -- which it does above `client_body_buffer_size`, only
  -- 8k by default. Coding-agent transcripts pass that routinely, so also raise
  -- `nginx_http_client_body_buffer_size` on the node.
  -- Given a limit, the PDK reads the spilled file itself, in 1 MB chunks with a
  -- yield between them. Bounded by the same `max_body_bytes` the scorer uses, so
  -- one setting governs both and we never read something we would then refuse.
  local raw, body_err = kong.request.get_raw_body(conf.max_body_bytes)
  if not raw or raw == "" then
    -- Reaching here now means genuinely unreadable or over the cap, not merely
    -- large. That is an UNSCORED request, so it answers to `fail_closed` like any
    -- other degraded check rather than quietly proxying -- which is what it used
    -- to do, in the one case where the body was too big to be boring.
    return degraded(conf, "request",
                    "unreadable body (" .. (body_err or "empty body") .. ")", nil, false)
  end

  local req = cjson.decode(raw)
  if type(req) ~= "table" then
    log_warn("request body is not JSON; forwarding unscored")
    return
  end

  -- Who and which agent, decided here where the Consumer, the headers and the body all
  -- exist; every later phase, the streaming relay's timer included, reads these.
  ctx.straiker_user       = resolve_user(conf, req)
  ctx.straiker_agent      = agent_of(conf)
  ctx.straiker_principal  = conf.principal
  ctx.straiker_credential = credential_of()
  -- With `principal` set, the caller's identity fields leave the copy kept for
  -- Straiker; `original` always does. The body forwarded upstream is the client's raw
  -- bytes, so the model still receives them.
  if strips_request_identity(conf) then
    for _, key in ipairs(IDENTITY_KEYS) do req[key] = nil end
  else
    req.original = nil
  end

  -- Kept for the response phase and for the denial's shape. `stream` decides
  -- whether a block has to be rendered as SSE.
  ctx.straiker_request   = req
  ctx.straiker_model     = req.model
  ctx.straiker_streaming = req.stream == true
  -- Read HERE for the same reason as the header below: the answer is built in
  -- phases where the request's headers can no longer be read.
  ctx.straiker_network   = client_network()
  ctx.straiker_session   = conversation_id(conf, req, ctx.straiker_network, ctx.straiker_user)
  -- Read HERE, in a real phase, because the streaming relay runs in a timer where
  -- `kong.request` is unavailable. See `hint_headers`.
  ctx.straiker_cc_session = client_session_header("x-claude-code-session-id")

  if conf.debug_preamble then
    local sys, shape = req.system, type(req.system)
    if shape == "table" then
      sys = (sys[1] and (sys[1].text or cjson.encode(sys[1]))) or ""
      shape = "list[" .. tostring(#req.system) .. "]"
    end
    kong.log.warn(string.format("preamble shape=%s lead=%q", shape,
                                string.sub(tostring(sys or ""), 1, 150)))
  end

  -- Everything above is state the RESPONSE half needs, so it runs either way.
  -- Only the prompt's own scoring call is skipped here.
  if not conf.score_request then return end

  -- A shallow copy: the enrichment must not reach the body Kong forwards upstream.
  local scored = {}
  for k, v in pairs(req) do scored[k] = v end
  local verdict, err = score(conf,
                             with_gateway(with_network(ctx, with_identity(conf, ctx, scored))),
                             ctx.straiker_cc_session, ctx.straiker_agent)
  if not verdict then
    return degraded(conf, "request", err, req.model, ctx.straiker_streaming)
  end

  local label = verdict_label(verdict) or "unknown"
  stamp(label)
  record("request", label, verdict)
  if blocked(verdict) then
    -- ⚠️ A pre-call block still runs header_filter, body_filter and log, so the
    -- post-call relay below would fire for a request that never reached the model
    -- and Straiker would see two turns for one. This flag is what stops that.
    ctx.straiker_denied = true
    return deny(block_text(verdict), req.model, ctx.straiker_streaming)
  end
end


-- --------------------------------------------------------------------------
-- The answer: envelope shared by both modes.
--
-- `{straiker_phase, sse, model, request}` is the envelope Straiker expects for an
-- answer. The nested `request` is not optional decoration: it is what identifies
-- the traffic, since the system preamble and the messages array live in there,
-- while the answer itself is scored from `sse` at the top level. Two different
-- questions of the same bytes. Omit it and the answer is classified against nothing.
-- --------------------------------------------------------------------------

local function answer_envelope(conf, ctx, body, phase)
  -- `network` and `gateway` go on the NESTED request, where they sit on the prompt's
  -- own payload, so both halves of a turn describe the client and the gateway the
  -- same way. A copy, so the request kept on `ngx.ctx` stays what the client sent.
  local request = ctx.straiker_request
  if type(request) == "table" then
    local copy = {}
    for k, v in pairs(request) do copy[k] = v end
    request = with_gateway(with_network(ctx, copy))
  end
  -- `session_id` at the envelope's OWN top level, because that is the only place it
  -- is read from; the nested request is for identification only.
  return with_identity(conf, ctx, {
    straiker_phase = phase,
    sse            = body,
    model          = ctx.straiker_model,
    request        = request,
  })
end


-- ⚠️ **Attached conditionally, and the `if` is load-bearing rather than tidy.**
-- Kong reads this table once and refuses the plugin outright if both shapes are
-- present, so these must be absent rather than merely inert. A plugin that fails to
-- load takes the WHOLE declarative config with it, not just itself.

if MODE == "buffered" then

  -- Kong is still holding the answer, so a block can still withhold it.
  function Straiker:response(conf)
    local ctx = ngx.ctx
    if not conf.score_response then return end
    -- A pre-call block still runs the later phases, so without this Straiker would
    -- see two turns for a request that never reached the model.
    if ctx.straiker_denied then return end

    -- ⚠️ **An upstream ERROR is not the model's answer.** Without this a 400, 401, 429 or
    -- 502 has its error JSON posted as `sse` and scored as though the model had said it.
    -- That records a turn nobody wrote, and on a rate-limited session it records one per
    -- retry: Claude Code's budget is 10, and it retries 429 and 529.
    --
    -- The prompt was already scored in `access`, so nothing is lost by staying quiet here.
    local status = kong.service.response.get_status()
    if not status or status < 200 or status >= 300 then
      kong.log.debug("upstream returned ", tostring(status), "; answer not scored")
      return
    end

    local body = kong.service.response.get_raw_body()
    if not body or body == "" then return end

    local verdict, err = score(conf, answer_envelope(conf, ctx, body, PHASE_BUFFERED),
                               ctx.straiker_cc_session, ctx.straiker_agent)
    if not verdict then
      return degraded(conf, "response", err, ctx.straiker_model, ctx.straiker_streaming)
    end

    local label = verdict_label(verdict) or "unknown"
    stamp(label)
    record("response", label, verdict)
    if blocked(verdict) then
      -- `kong.response.set_raw_body()` raises here and 500s: it only works in
      -- `body_filter`. Exiting replaces the whole answer, which is what we want.
      return deny(block_text(verdict), ctx.straiker_model, ctx.straiker_streaming)
    end
  end

else

  -- Tokens pass through; the verdict is advisory and says so.
  function Straiker:body_filter(conf)
    if not conf.score_response then return end
    -- No timer means no relay, so there is nothing to collect the answer for.
    if not timer_at then return end
    local ctx = ngx.ctx
    if ctx.straiker_denied then return end
    if ctx.straiker_skip_relay then return end

    -- ⚠️ **An upstream ERROR is not the model's answer, and this half had no such
    -- check while the buffered half did.** Without it a 400, 401, 429 or 502 has
    -- its error JSON relayed as `sse` and archived as a turn nobody wrote -- and on
    -- a rate-limited session, one per retry, because Claude Code's budget is 10 and
    -- it retries 429 and 529. The prompt was already scored in `access`, so nothing
    -- is lost by staying quiet. Same reasoning as the buffered branch; the two
    -- disagreeing is what made this a bug rather than a decision.
    local status = kong.response.get_status()
    if not status or status < 200 or status >= 300 then
      ctx.straiker_skip_relay = true
      ctx.straiker_chunks = nil
      return
    end

    local chunk = ngx.arg[1]
    if chunk and chunk ~= "" then
      -- ⚠️ **Bounded, because this buffer is worker memory held for the life of the
      -- request and nothing else caps it.** `max_body_bytes` was only consulted
      -- inside `score()` -- i.e. AFTER the whole answer had been concatenated -- so
      -- an oversized response was accumulated in full and only then thrown away.
      -- Stop accumulating at the limit instead.
      local len = (ctx.straiker_bytes or 0) + #chunk
      if len > conf.max_body_bytes then
        ctx.straiker_skip_relay = true
        ctx.straiker_chunks = nil
        log_warn("answer exceeded max_body_bytes (%d); relay skipped",
                 conf.max_body_bytes)
        return
      end
      ctx.straiker_bytes = len
      ctx.straiker_chunks = ctx.straiker_chunks or {}
      ctx.straiker_chunks[#ctx.straiker_chunks + 1] = chunk
    end
  end

  function Straiker:log(conf)
    if not conf.score_response then return end
    -- ⚠️ **A sandboxed copy in `streaming` mode cannot score answers at all.** The relay
    -- has to leave the log phase to reach Straiker, because `log_by_lua` forbids
    -- cosockets, and a timer is the only way out. Indexing the missing `ngx.timer`
    -- raised here and failed the whole log phase on every request. Say so once per
    -- worker and stand down: prompts and tool results are still enforced in `access`.
    if not timer_at then
      if not relay_warned then
        relay_warned = true
        log_warn("streaming mode cannot score answers in this install: the handler was "
                 .. "delivered by the control plane and Kong's plugin sandbox allows no "
                 .. "timers. Prompts and tool results are still enforced. Install the "
                 .. "plugin on the data plane, or use buffered mode, to score answers.")
      end
      return
    end
    local ctx = ngx.ctx
    if ctx.straiker_denied or ctx.straiker_skip_relay then return end
    if not ctx.straiker_chunks then return end

    local payload = answer_envelope(conf, ctx, table.concat(ctx.straiker_chunks),
                                    PHASE_STREAMING)
    -- Pulled out of ctx HERE, while the request still exists. The timer below gets
    -- a fresh ngx.ctx, so anything it needs has to be an upvalue by then.
    local cc_session = ctx.straiker_cc_session
    local agent = ctx.straiker_agent

    -- ⚠️ Cosockets are UNAVAILABLE in `log_by_lua`. `resty.http` there fails with
    -- "API disabled in the context of log_by_lua*", the phase aborts, and the
    -- post-call silently never happens -- no error reaches anything watching.
    -- Deferring by zero seconds moves the call into a timer context where sockets
    -- work. This is also why the buffered shape cannot simply live here instead:
    -- by the time a timer runs, the answer has long since left.
    local ok, err = timer_at(0, function(premature)
      if premature then return end
      local verdict, serr = score(conf, payload, cc_session, agent)
      if not verdict then
        log_warn("relay scoring failed: %s", serr or "unknown")
      elseif blocked(verdict) then
        -- Advisory by construction: the client already has these bytes. Said out
        -- loud so a log reader is not misled into thinking something was stopped.
        -- This is the only place the answer's verdict can go in streaming mode: the
        -- log record was serialized before this timer ran.
        -- `blocked_by` can arrive as JSON null, which is truthy userdata here and
        -- makes `table.concat` raise inside the timer, losing this line.
        -- Prefixed by hand: inside a timer Kong stamps `[kong]`, not the plugin name.
        local details = details_of(verdict)
        local by = details.blocked_by
        log_warn("[straiker] relay verdict was BLOCK but the answer had already streamed: %s (turn %s)",
                 type(by) == "table" and table.concat(by, ", ") or "policy",
                 tostring(present(details.turn_id) or "unknown"))
      end
    end)
    if not ok then log_warn("could not schedule the relay: %s", err or "unknown") end
  end

end


return Straiker
