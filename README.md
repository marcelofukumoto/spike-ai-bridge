# spike-ai-bridge

Bridge the **LizAI** assistant in the Rancher UI to a real, apply-capable
[Claude Code](https://claude.com/claude-code) (`claude -p`) running on your own
machine — under your own Claude subscription.

The built-in Rancher AI agent (LizAI) is a thin chat front-end. This repo turns
it into a front-end for a full Claude Code "brain": you type in the Rancher chat,
Claude does the real work, and its answer is mirrored back into the chat.

There are **two bridges** in this repo — same wiring idea, very different trust
model. Pick by how much power you want Claude to have.

| | **`spike/`** — the original spike | **`scoped/`** — RBAC-safe bridge |
|---|---|---|
| Claude's cluster access | Your **full `KUBECONFIG`** + local `kubectl` | **No kubeconfig.** Acts through `rancher-mcp-server` |
| Who Claude acts as | One fixed identity (the watcher's kubeconfig) — same for **every** user | **The chatting user**, under *their* Rancher RBAC |
| Blast radius | Whatever that kubeconfig can do (often cluster-admin) | Only what that user is allowed to do; **read-only by default** |
| Conversation memory | **One global** session shared across all chats/users | **Per-user** session (Option C) |
| Credentials on the bus | n/a (watcher holds the kubeconfig) | Only a **short-TTL derived token** in a per-turn Secret — raw `R_SESS` never leaves the cluster |
| Good for | Fast demos, an admin driving the whole cluster | Letting real users chat safely; production-shaped |

Both run **in parallel** in the same cluster (distinct names: `lizai-spike-*`
vs `lizai-scoped-*`), so deploying one never disturbs the other.

## Repo structure

```
spike-ai-bridge/
├── README.md            ← you are here
├── spike/               ← Bridge 1: full-power spike (claude has KUBECONFIG + kubectl)
│   ├── server.py            MCP server — the ask_watcher tool
│   ├── watch.sh             local claude -p brain (KUBECONFIG, Bash(kubectl:*))
│   ├── k8s.yaml             MCP Deployment/Service + lizai-bridge RBAC + bus ConfigMaps
│   ├── agent.yaml           the lizai-spike AIAgentConfig
│   └── deploy.sh            pack server.py, apply k8s.yaml, register agent.yaml
└── scoped/              ← Bridge 2: RBAC-scoped bridge (claude acts AS the user, no kubeconfig)
    ├── server.py            scoped MCP server — mints per-user token, relays turns over /watch
    ├── watch-scoped.sh      local claude -p brain (NO kubeconfig; receives turns over the relay)
    ├── empower.sh           drop into an INTERACTIVE claude with the same scoped tools
    ├── skills/              persona playbooks claude auto-selects (rancher-ops/fleet/provisioning)
    ├── container/           run the brain in a persistent sandbox container
    │   ├── up.sh                start the long-lived lizai-scoped-agent container
    │   └── down.sh              stop/remove it (--purge also wipes sessions)
    ├── hooks/
    │   └── mcp-mutation-guard.sh   PreToolUse guard: read-only unless opted in
    ├── k8s.yaml             MCP Deployment/Service + relay & tools ingresses
    ├── p2-rbac.yaml         (unused in the relay edition — the watcher has no SA)
    ├── agent.yaml           the lizai-scoped AIAgentConfig
    └── deploy.sh            bearer Secret, pack server.py, apply k8s.yaml + agent.yaml
```

> **Status: spike.** Names still say `lizai-spike` / `lizai-scoped`. The MCP
> servers pip-install their deps at pod boot rather than from a baked image. Good
> enough to demo and iterate; not hardened for production.

---

# Shared design

Neither end talks to the other directly. The **Agent** only ever sees an MCP
tool called `ask_watcher`; the **watcher** only ever sees two ConfigMaps. The
**MCP server** is the linchpin that connects them, and the two ConfigMaps are the
message bus between them.

### Why a ConfigMap bus?

It needs zero inbound networking to your laptop. The watcher only makes
*outbound* `kubectl` calls to the cluster API, so it works from anywhere kubectl
works (home, VPN, behind NAT) — no ingress, no tunnel, no exposed port.

### What you need on the cluster (both bridges)

- A Rancher install with the **AI agent / LizAI** feature enabled — i.e. the
  `ai.cattle.io/v1alpha1` `AIAgentConfig` CRD and the `rancher-ai-agent` app
  running in the `cattle-ai-agent-system` namespace.
- `kubectl` access with permission to create RBAC, Deployments, ConfigMaps, and
  the `AIAgentConfig` CR in that namespace (cluster-admin is simplest to deploy).

### What you need on your machine

- The **`claude` CLI** ([Claude Code](https://claude.com/claude-code)) installed
  and **logged in** — this is what lets the bridge use your subscription instead
  of wiring an API key into Rancher.
- `bash`, `curl`, and `jq`.
- **`kubectl` with cluster access is needed only to _deploy_** (`deploy.sh`), run
  once from an admin machine. The **`scoped/` watcher and `empower.sh` need no
  kubeconfig at all** (relay edition) — just outbound HTTPS to the two ingress
  URLs. The **`spike/` watcher still uses a `KUBECONFIG`** (it *is* the identity
  Claude acts as).

### The repo contains no secrets

Your Claude auth lives with the local `claude` CLI. Cluster auth is your
`KUBECONFIG` (spike watcher) or a short-TTL token minted per-turn (scoped). The
scoped watcher's relay bearer lives in `~/.lizai-scoped/watcher-token` (written by
`deploy.sh`, `600`). `.gitignore` blocks `.mcp.json`, `settings.json`, `.env`, and
per-run scratch so a minted token or bearer can never be committed.

### Fleet / manager integration

Both watchers register with the same control plane the rest of the console fleet
uses (`dashboard/manager-console`): on start each writes its PID to
`$STATE_DIR/watcher.pid` (`~/.lizai-bridge` for spike, `~/.lizai-scoped` for
scoped) and runs a **background heartbeat** that refreshes `$STATE_DIR/heartbeat`
every 15s. The heartbeat lives in its own loop — not per-turn — so a long claude
turn never goes stale and the manager's freshness check can't judge the watcher
wedged and restart it mid-turn. The pidfile + heartbeat are cleaned up on exit.

---

# Bridge 1 — `spike/` (full-power)

```mermaid
flowchart LR
    U[User in Rancher UI<br/>LizAI chat] -->|message| A

    subgraph cluster["Rancher management cluster · ns: cattle-ai-agent-system"]
        A["rancher-ai-agent<br/>(AIAgentConfig: lizai-spike)"]
        M["MCP server<br/>lizai-spike-mcp<br/>tool: ask_watcher"]
        REQ[("ConfigMap<br/>lizai-bus-req")]
        RESP[("ConfigMap<br/>lizai-bus-resp")]
        A -->|calls ask_watcher| M
        M -->|1 write msg under turn-id| REQ
        RESP -->|3 read reply, block-poll| M
    end

    subgraph local["Your machine / server"]
        W["watch.sh<br/>claude -p brain<br/>KUBECONFIG + kubectl"]
    end

    REQ -->|2 poll for new turn-ids| W
    W -->|writes reply| RESP
    W -.->|kubectl inspect / apply| cluster
    M -->|returns reply text| A
    A -->|final answer| U
```

**Flow of one message**

1. User types in the LizAI chat and routes to the **LizAI Spike** agent.
2. The agent calls its only tool, `ask_watcher(message)`, on the in-cluster
   **MCP server** (`lizai-spike-mcp`).
3. The MCP server writes the message into `lizai-bus-req` under a fresh turn-id,
   then **block-polls** `lizai-bus-resp` for a reply with that id.
4. The local **watcher** (`watch.sh`) sees the new turn-id, runs `claude -p`
   (with `KUBECONFIG` set, scoped to `Bash(kubectl:*)`), and writes the reply — a
   **progress transcript of the steps taken, plus the final answer** — into
   `lizai-bus-resp`.
5. The MCP server's poll returns the reply to the agent, which mirrors it to the
   user. Claude's session id is persisted and `--resume`'d, so the next message
   continues the same conversation.

### Progress log: showing the steps, not just the answer

The watcher runs claude with `--output-format stream-json` and converts that
event stream into a readable **progress log**: each tool action and any narration
claude emits along the way, followed by its final answer. So a reply looks like:

```
🔧 Bash — kubectl get pods -n kube-system
💬 Two pods are CrashLoopBackOff; checking their logs…
🔧 Bash — kubectl logs -n kube-system pod/coredns-… --tail=50

──────────

Two CoreDNS pods are crashing because … Here's what I found and fixed: …
```

Set **`STREAM_PROGRESS=false`** to return only the final answer. The progress is
**aggregated and returned once** when the run finishes — the chat does not update
live *during* the run, because the agent calls `ask_watcher` and gets **one**
return value (true live progress would require patching `rancher-ai-agent`).

### Conversation model: one big shared session

This spike keeps **a single, global Claude conversation** — not one per chat. The
watcher stores exactly one Claude session id in `$WORKDIR/session_id` and
`--resume`s it on **every** message, **across every LizAI chat and every user**.
Opening a "new chat" in the UI does *not* start fresh. To start over, send a
message beginning with **`reset`**. (This is a consequence of the Rancher agent
never forwarding its per-chat `thread_id` to the MCP tool — only the message text
and a per-user token reach the bridge.)

### Setup

```bash
cd spike
./deploy.sh                        # in-cluster half (re-run after editing server.py)
# wait for the pod:
kubectl -n cattle-ai-agent-system logs deploy/lizai-spike-mcp -f
#   → [bridge] up; bus ns=... req=lizai-bus-req resp=lizai-bus-resp

# then, in a PERSISTENT session (tmux/screen/systemd/launchd):
KUBECONFIG=/path/to/your/kubeconfig ./watch.sh
```

Open the Rancher UI → **LizAI**, select **LizAI Spike**, and chat (*"list the
deployments in kube-system"*, *"scale X to 2"*). Send **`reset`** to start over.

### Configuration (`watch.sh`)

| Var | Default | Purpose |
|-----|---------|---------|
| `KUBECONFIG` | `~/.kube/config` | Cluster access **and** the identity Claude acts as |
| `MODEL` | `claude-opus-4-8[1m]` | Model the brain runs on (fleet default: Opus 4.8, 1M context); override to pin another |
| `ALLOWED_TOOLS` | `Bash(kubectl:*)` | What Claude may run locally — kubectl only by design |
| `WORKDIR` | `~/.lizai-bridge/work` | Isolates Claude from local repo context; holds `session_id` |
| `STREAM_PROGRESS` | `true` | `true` = progress log + final answer; `false` = final answer only |
| `SHOW_THINKING` | `false` | `true` = include `💭 (thinking…)` markers |
| `INTERVAL` | `2` | Bus poll interval (seconds) |

MCP server (`server.py`): `BUS_NAMESPACE`/`BUS_REQ`/`BUS_RESP`, and
`WATCHER_TIMEOUT` (300s max wait for the reply).

### Security notes

- The watcher runs Claude **apply-capable**: it changes the cluster through your
  `KUBECONFIG`. Scope that kubeconfig to what you're comfortable letting chat do.
- `ALLOWED_TOOLS` restricts Claude to `kubectl` locally — full cluster power,
  contained *local* blast radius.
- `agent.yaml` sets `humanValidationTools: []`, so `ask_watcher` runs with **no**
  confirmation prompt. Add the tool there for a click-to-approve step.

> **If you want per-user RBAC and read-only-by-default instead of a shared admin
> kubeconfig, use `scoped/` below.**

---

# Bridge 2 — `scoped/` (RBAC-safe)

Claude gets **no kubeconfig and no `kubectl`** — and in the **relay edition**,
**neither does the watcher**. Every cluster action goes through Rancher's own
**`rancher-mcp-server`** *as the chatting user*, so Rancher enforces that user's
RBAC (via `SubjectAccessReview`) on every call. It's **read-only by default**;
mutations require an explicit opt-in.

The watcher no longer *pulls* from the cluster (no ConfigMap bus, no per-turn
Secret, no port-forward → **no kubeconfig**). Instead the bridge **relays** each
turn to the watcher over an authenticated HTTP long-poll the watcher opens
outbound, and the watcher reaches the tools over `rancher-mcp-server`'s own
ingress. The watcher needs only a URL + a bearer.

```mermaid
flowchart LR
    U[User in Rancher UI<br/>LizAI chat] -->|message + R_SESS| A

    subgraph cluster["Rancher mgmt cluster"]
        A["rancher-ai-agent<br/>(AIAgentConfig: lizai-scoped)<br/>authenticationType: RANCHER"]
        M["lizai-scoped-mcp<br/>tool: ask_watcher<br/>+ /watch relay"]
        RMS["rancher-mcp-server<br/>(native Rancher tools)<br/>ingress: rancher-mcp.…"]
        A -->|ask_watcher + R_token/R_url headers| M
        M -->|1 mint short-TTL derived token| A
    end

    subgraph local["Your machine — NO kubeconfig (bearer only)"]
        W["watch-scoped.sh<br/>claude -p · tools = mcp__rancher only"]
    end

    W <-->|2 GET /watch/next long-poll<br/>message + derived token| M
    W -.->|3 rancher tools AS THE USER<br/>via ingress + R_token header| RMS
    W -->|4 POST /watch/reply| M
    M -->|returns reply| A
    A -->|final answer| U
```

**Flow of one message**

1. The `lizai-scoped` agent (`authenticationType: RANCHER`) forwards the browser's
   `R_SESS` to the scoped MCP server as `R_token` / `R_url` **headers**.
2. The scoped MCP server (`server.py`) reads those headers and **mints a
   short-TTL derived Rancher token** (`POST {R_url}/v3/tokens`) — it inherits the
   user's RBAC, bounded by TTL. **The raw `R_SESS` never leaves the cluster and
   never touches the bus.**
3. It **enqueues the turn** (`{id, message, r_token=<derived>, r_url, user_id}`)
   in memory and **awaits the reply** — no ConfigMap, no Secret, no k8s API.
4. The **watcher** (`watch-scoped.sh`, **no kubeconfig**) is long-polling
   `GET /watch/next` with its bearer; it **receives** the turn, reads the derived
   token **into an env var** (never argv, never the prompt), and writes claude's
   `.mcp.json` pointing at the **`rancher-mcp` ingress URL**, token injected as an
   MCP request header from that env var.
5. `claude -p` runs with **only** the `mcp__rancher` tools and a PreToolUse
   **mutation guard**. Every tool call hits `rancher-mcp-server` (over its ingress)
   as the user; Rancher enforces RBAC. Read-only unless `SCOPED_ALLOW_MUTATIONS=true`.
6. The watcher **`POST`s the reply to `/watch/reply`**; the MCP server returns it
   to the agent, which mirrors it to the user. The derived token self-expires via
   its TTL. Nothing is left behind on the cluster.

### Per-user sessions (Option C)

Unlike the spike's single global session, the scoped watcher keeps **one Claude
session per Rancher user** (`$WORKDIR/sessions/<user_id>`, `--resume`'d on that
user's next turn). Continuity *within* a user, isolation *across* users. The
`user_id` comes from the token-mint response (`.userId`), carried in the per-turn
Secret — never guessed from any environment/account email (the system prompt is
explicit about ignoring the operator's Claude account identity).

### Persona skills (`scoped/skills/`)

Rancher ships 3 curated agents — **`rancher`** (the "Liz" general assistant),
**`fleet`** (GitOps), and **`provisioning`** (cluster lifecycle). Natively, a
supervisor LLM *routes* each message to exactly one of them, and each one is
locked to its own slice of the `rancher-mcp-server` toolset. We reproduce those
as **Claude Code skills** instead:

| `scoped/skills/…` | mirrors Rancher's | prefers tools like |
|---|---|---|
| `rancher-ops/` | `rancher` (Liz) | `getKubernetesResource`, `inspectPod`, `getResourceUsage`, `listClusters` |
| `rancher-fleet/` | `fleet` | `listGitRepos`, `getBundle`, `analyzeFleetResources` |
| `rancher-provisioning/` | `provisioning` | `analyzeCluster`, `analyzeClusterMachines`, `createK3kCluster` |

Each skill's **`description`** carries the same "route here when the user asks
about X" intent the native prompts use — so **Claude's own skill-selector
replaces the supervisor**, with no extra model hop. And because Claude already
sees the *full* 33-tool union (one MCP server, no toolset filter), it can pull in
**two skills in one turn** — e.g. "is my GitRepo failing because a node is down?"
loads `rancher-fleet` *and* `rancher-provisioning` together, which the native
one-child-at-a-time supervisor structurally can't do.

The watcher and `empower.sh` sync `scoped/skills/` into the Claude working dir at
startup and add the `Skill` tool to the allowlist. The skills are **instruction
only** (no bundled scripts), so they add no new local capability — the mutation
guard and Rancher RBAC still govern everything.

### Security model — what makes it "scoped"

- **Claude never holds cluster credentials.** No kubeconfig, no `kubectl`; its
  only tools are `mcp__rancher__*`, and each call is authorized by Rancher as the
  user. A user can only ever see/do what their own RBAC allows.
- **Raw `R_SESS` never leaves the cluster.** Only a short-TTL *derived* token
  crosses the bus, and only inside a per-turn Secret in an isolated namespace —
  not in a ConfigMap, not next to the chat text, not in the prompt or on any
  process command line.
- **Read-only by default.** `hooks/mcp-mutation-guard.sh` is a PreToolUse guard
  that **denies** mutating rancher tools (`create/patch/update/delete/scale/
  apply/remove/set…`) unless `SCOPED_ALLOW_MUTATIONS=true`. This sits *on top of*
  the user's RBAC — a second brake, so the model can't change anything unless the
  operator opted in.
- **Local isolation via the sandbox container (`AGENT_CONTAINER=1`).** ⚠️ On the
  host, `--allowedTools` is **not** a hard boundary — a large `mcp__rancher`
  result can push Claude to reach for `Bash`/subagents to parse it, and (with
  permission-bypassed fleet settings) those run on your host, reading local files.
  The real *local* containment is running the brain **inside a throwaway
  container** (see below): even if Claude shells out there, it sees only the
  mounts — never your host `~/.claude/projects`, `.env`, or kubeconfig.
- **No cluster identity at all (relay edition).** The watcher holds **no
  kubeconfig and no ServiceAccount** — just an outbound HTTPS bearer for the
  `/watch` relay. It cannot read `llm-secret`, cannot `exec`, cannot list secrets,
  cannot touch the cluster API by any path. Its only cluster reach is the
  `rancher-mcp` tools ingress, which is gated by Rancher RBAC on the per-turn
  derived token. (The old least-privilege `p2-rbac.yaml` SA is no longer needed.)

> **Boundaries, summarized:** *cluster* actions are bounded by Rancher RBAC + no
> kubeconfig (always on); *local* blast radius is bounded by the sandbox
> container (`AGENT_CONTAINER=1`). Run the watcher that way for the full guarantee.

### Sandbox container (`AGENT_CONTAINER=1`)

Runs the scoped brain (`claude`) inside a **persistent** container instead of on
your host — closing the local-isolation gap above. Unlike the interrupt-duty
fleet (one `docker run --rm` per dispatch), this container is **long-lived** so
sessions persist and `empower.sh` can attach to the *same* live instance.

```bash
cd scoped
# start the persistent sandbox (reuses the fleet's rancher-agent:latest image)
./container/up.sh
# run the watcher in container mode — each turn is a `docker exec` into it
AGENT_CONTAINER=1 ./watch-scoped.sh
# …later:
./container/down.sh              # stop (keeps sessions);  --purge also wipes them
```

How it works:
- **`container/up.sh`** starts `lizai-scoped-agent`: seeds Claude creds from the
  macOS Keychain, mounts a dedicated persistent `HOME` (`~/.lizai-scoped/agent-home`,
  the *only* host dir it can write) and `scoped/` (ro). **No kubeconfig, no
  port-forward** — claude reaches the tools over `RANCHER_MCP_URL`. Idempotent.
- **The watcher** (`AGENT_CONTAINER=1`) receives turns over the relay on the host
  and runs each turn as
  `docker exec -e SCOPED_R_TOKEN … claude -p --resume …` — the token is passed per
  exec (never argv/prompt), sessions live in the shared mount so `--resume` works
  across turns, and the mutation guard hook still fires.
- It stays **contained**: the container sees only those three mounts. Verified —
  host `/Users/…`, `.env`, `~/.claude/projects`, `~/.kube` are all invisible
  inside it.

Requires Docker (Colima/Rancher Desktop) and the `rancher-agent:latest` image
(from `../rancher-interrupt-duty/container/`). Creds are seeded once and Claude
refreshes its own OAuth in the rw `HOME` mount; if a long-idle container hits an
auth error, `./container/down.sh && ./container/up.sh` re-seeds from the Keychain.

### Setup

```bash
cd scoped

# 1) in-cluster half: MCP server + relay, the two ingresses, the watcher bearer
#    Secret, and the lizai-scoped agent. deploy.sh (needs admin kubeconfig on THIS
#    machine only) also writes the bearer to ~/.lizai-scoped/watcher-token.
./deploy.sh                        # re-run after editing server.py
kubectl -n cattle-ai-agent-system logs deploy/lizai-scoped-mcp -f
#   → [scoped] up; relay endpoints /watch/next /watch/reply, bearer=set ...

# 2) run the watcher on your machine — NO kubeconfig. It reads the bearer from
#    ~/.lizai-scoped/watcher-token and reaches the two ingress URLs.
./watch-scoped.sh
```

> The watcher is **kubeconfig-free**: it only talks HTTPS to `BRIDGE_URL/watch`
> and `RANCHER_MCP_URL`, authenticating the relay with `WATCHER_TOKEN`. Only
> `deploy.sh` (run once, from an admin machine) needs cluster access.

Open the Rancher UI → **LizAI**, select **LizAI Scoped**, and chat. Actions run
as *you* — anything your Rancher RBAC forbids is refused; anything mutating is
refused too unless the watcher was started with `SCOPED_ALLOW_MUTATIONS=true`.

### `empower.sh` — an interactive Claude with the same scoped tools

Want a **full interactive Claude Code REPL** with the exact same RBAC-scoped
Rancher tools (instead of the one-shot relayed chat)? `empower.sh` mints a
1-hour derived token locally, reaches the tools over `RANCHER_MCP_URL` (no
kubeconfig, no port-forward), and drops you into `claude` with
`--allowedTools mcp__rancher`:

```bash
cd scoped

# auth: either export RANCHER_TOKEN, or RANCHER_URL+RANCHER_USERNAME+RANCHER_PASSWORD.
# convenience: load them from an env file (kept out of git):
ENV_FILE=~/path/to/.env ./empower.sh                       # fresh read-only session
SCOPED_ALLOW_MUTATIONS=true ENV_FILE=~/…/.env ./empower.sh  # allow mutating tools

# resume THAT user's LizAI conversation in the interactive REPL
# (Claude sessions are per-dir, so it runs in the watcher's WORKDIR):
LIZAI_RESUME_USER=user-xxxxx ENV_FILE=~/…/.env ./empower.sh

# INSIDE the sandbox container instead of the host (same flag as the watcher).
# docker exec -it into the live lizai-scoped-agent — shares the watcher's sessions,
# so LIZAI_RESUME_USER opens the EXACT conversation the chat is using:
AGENT_CONTAINER=1 LIZAI_RESUME_USER=user-xxxxx ENV_FILE=~/…/.env ./empower.sh
```

Inside, type `/mcp` to confirm the `rancher` tools are attached. The token is
injected as an MCP header from the env — it never appears in the prompt or the
chat. Don't drive the LizAI chat for the same user while you're resumed in here
(two writers to one session collide).

### Configuration (`watch-scoped.sh`)

**No `KUBECONFIG`.** The watcher needs only a URL + a bearer:

| Var | Default | Purpose |
|-----|---------|---------|
| `BRIDGE_URL` | `https://lizai-scoped.<IP>.sslip.io` | The bridge's `/watch` relay (receive turns, send replies) |
| `RANCHER_MCP_URL` | `https://rancher-mcp.<IP>.sslip.io` | The Rancher MCP tools ingress (auth = the R_token header) |
| `WATCHER_TOKEN` | *(from `~/.lizai-scoped/watcher-token`)* | Bearer for the relay; `deploy.sh` writes the file |
| `RANCHER_IP` | `13.48.147.135` | Convenience — fills the two URLs above |
| `SCOPED_ALLOW_MUTATIONS` | `false` | `true` lets the mutation guard pass mutating rancher tools |
| `MODEL` | `claude-opus-4-8[1m]` | Model the brain runs on (fleet default: Opus 4.8, 1M context); override to pin another |
| `WORKDIR` | `~/.lizai-scoped/work` | Isolates claude; holds `sessions/<user_id>` |
| `NEXT_WAIT` | `25` | Long-poll wait per `/watch/next` request (seconds) |
| `AGENT_CONTAINER` | `0` | `1` runs each turn inside the sandbox container (`docker exec`) — also kubeconfig-free now |
| `AGENT_IMAGE` | `rancher-agent:latest` | Container image (container mode) |
| `SCOPED_CONTAINER` | `lizai-scoped-agent` | Container name (container mode) |
| `AGENT_HOME` | `~/.lizai-scoped/agent-home` | Persistent container `HOME` mount — creds + sessions + skills (container mode) |

MCP server (`server.py`): `DERIVED_TOKEN_TTL_MS` (default 10 min),
`WATCHER_TIMEOUT` (max wait for a reply), `WATCHER_TOKEN` (the relay bearer, from
the Secret), `WATCH_NEXT_MAX_WAIT` (long-poll cap).

`empower.sh` honors the same `MODEL` (default `claude-opus-4-8[1m]`) and
`AGENT_CONTAINER` / `SCOPED_CONTAINER` / `AGENT_HOME`.

---

## Troubleshooting (both bridges)

- **Agent crashes / no tool appears** (`'NoneType' object has no attribute
  'get'`): the tool must carry `_meta.toolset == "rancher"` (matches the
  `AIAgentConfig` `toolSet`). `server.py` sets this — re-run `deploy.sh`.
- **Agent can't connect**: the agent connects on path **`/`**, not `/mcp`.
  `server.py` mounts MCP as a catch-all for this reason. Verify `mcpURL` in
  `agent.yaml` matches the Service name/namespace.
- **Tools don't load**: the server uses MCP **stateless + JSON** mode. Stateful
  SSE mode breaks tool loading here — don't switch it.
- **Replies time out**: check the watcher is running and its `KUBECONFIG` can read
  the request ConfigMap. The MCP server waits `WATCHER_TIMEOUT` (300s) then returns
  a timeout message.
- **Scoped: "could not establish your scoped cluster identity"**: the token mint
  failed — check the MCP server pod logs and that `rancher-mcp-server` is reachable
  from the watcher's port-forward.
- **Watcher dies when you log out**: run it under tmux/systemd/launchd, not a
  plain shell.

## Teardown

```bash
# spike
kubectl delete -f spike/agent.yaml -f spike/k8s.yaml
kubectl -n cattle-ai-agent-system delete configmap lizai-spike-app

# scoped (relay edition)
kubectl delete -f scoped/agent.yaml -f scoped/k8s.yaml   # also removes the two ingresses
kubectl -n cattle-ai-agent-system delete configmap lizai-scoped-app
kubectl -n cattle-ai-agent-system delete secret lizai-scoped-watcher-token
# stop the watcher(s); optionally rm -rf ~/.lizai-bridge ~/.lizai-scoped
```
