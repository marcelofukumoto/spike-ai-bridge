# spike-ai-bridge

Bridge the **LizAI** assistant in the Rancher UI to a real, apply-capable
[Claude Code](https://claude.com/claude-code) (`claude -p`) running on your own
machine — under your own Claude subscription.

The built-in Rancher AI agent (LizAI) is a thin chat front-end. This spike turns
it into a front-end for a full Claude Code "brain": you type in the Rancher chat,
Claude runs locally with `kubectl` in hand, inspects and **changes** the cluster,
and its answer is mirrored back into the chat. Conversation state is preserved
across messages.

> **Status: spike.** Names still say `lizai-spike` / `lizai-bridge`. The MCP
> server pip-installs its deps at pod boot rather than from a baked image. Good
> enough to demo and iterate; not hardened for production.

---

## Architecture

Neither end talks to the other directly. The **Agent** only ever sees an MCP
tool called `ask_watcher`; the **watcher** only ever sees two ConfigMaps. The
**MCP server** is the linchpin that connects them, and the two ConfigMaps are the
message bus between them.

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
2. The agent calls the only tool it has, `ask_watcher(message)`, on the in-cluster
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

### Why a ConfigMap bus?

It needs zero inbound networking to your laptop. The watcher only makes
*outbound* `kubectl` calls to the cluster API, so it works from anywhere kubectl
works (home, VPN, behind NAT) — no ingress, no tunnel, no exposed port.

---

## Progress log: showing the steps, not just the answer

The watcher runs claude with `--output-format stream-json` and converts that
event stream into a readable **progress log**: each tool action and any narration
claude emits along the way, followed by its final answer. So a reply in the chat
looks like:

```
🔧 Bash — kubectl get pods -n kube-system
💬 Two pods are CrashLoopBackOff; checking their logs…
🔧 Bash — kubectl logs -n kube-system pod/coredns-… --tail=50

──────────

Two CoreDNS pods are crashing because … Here's what I found and fixed: …
```

- `🔧 <tool> — <cmd>` = an action it took (e.g. a `kubectl` call).
- `💬 …` = narration between steps.
- Everything below the `──────────` is the **final answer** (verbatim, unclipped).

Set **`STREAM_PROGRESS=false`** to go back to returning only the final answer.
Simple questions that use no tools return just the answer, with no progress
header. The raw event stream for the last run is kept at
`$WORKDIR/last-stream.jsonl` for debugging.

### Why the progress isn't live, token-by-token

The log is **aggregated and returned once**, when the run finishes — the chat
does not update live *during* the run. That's an architectural ceiling, not an
oversight: the agent calls `ask_watcher` and gets **one** return value, and the
Rancher agent doesn't forward partial/streamed tool output to the chat UI. So the
most we can do from the bridge is hand back the whole step-by-step story in that
single return (the agent's own LLM then streams *that* text out to the bubble).
True live progress *during* the run would require patching `rancher-ai-agent` (or
a streaming MCP contract it honors) — deliberately out of scope for the spike.

---

## Conversation model: one big shared session

**Important:** this spike keeps **a single, global Claude conversation** — not
one per chat. The watcher stores exactly one Claude session id in
`$WORKDIR/session_id` and `--resume`s it on **every** message. So:

- Every message continues the *same* conversation, and Claude remembers earlier
  turns.
- This is true **across every LizAI chat**. Opening a "new chat" in the Rancher
  UI does **not** start a fresh conversation — message #1 of a new chat resumes
  the same ever-growing session as everything before it. Two different chats (even
  different users) share one Claude memory.
- To start over, send a message beginning with **`reset`** (or `Reset`). That
  deletes `session_id` and the next message begins a brand-new conversation.

### Why it's one session (and not per-chat)

The Rancher agent *has* a per-chat id (`thread_id`, from the
`/v1/ws/messages/{thread_id}` websocket), but it **never forwards it to the MCP
tool**: it calls the tool with the arguments only (no run config), and the MCP
client's headers are static **per user** (`R_token`, `R_url`), not per chat. So
the only things that reach this bridge are the **message text** and a **per-user**
token — never a chat id. Making conversations per-chat would require either
patching `rancher-ai-agent` to pass `thread_id` through, or a per-user
reset-on-open heuristic. Neither is done here by design — the spike deliberately
runs one shared session and leaves chat separation to the manual `reset`.

---

## What you need (requirements)

**On the cluster**

- A Rancher install with the **AI agent / LizAI** feature enabled — i.e. the
  `ai.cattle.io/v1alpha1` `AIAgentConfig` CRD and the `rancher-ai-agent` app
  running in the `cattle-ai-agent-system` namespace.
- `kubectl` access with permission to create RBAC, Deployments, ConfigMaps, and
  the `AIAgentConfig` CR in that namespace (cluster-admin is simplest).

**On your machine (the watcher host)**

- `bash`, `kubectl`, and `jq`.
- The **`claude` CLI** ([Claude Code](https://claude.com/claude-code)) installed
  and **logged in** (this is what lets the bridge use your subscription instead of
  wiring an API key into Rancher).
- A **`KUBECONFIG`** that can read/patch ConfigMaps in `cattle-ai-agent-system`
  **and** do whatever cluster work you want Claude to perform (it acts through
  this kubeconfig).
- Network reachability to the cluster API (outbound only).

**The three moving parts** (don't forget the middle one):

| Part | Where | Provided by |
|------|-------|-------------|
| Agent (`AIAgentConfig: lizai-spike`) | in cluster | `agent.yaml` |
| **MCP server (`lizai-spike-mcp`, tool `ask_watcher`)** | in cluster | `server.py` + `k8s.yaml` |
| Watcher (`claude -p` brain) | your machine | `watch.sh` |
| Message bus (`lizai-bus-req` / `lizai-bus-resp`) | in cluster | `k8s.yaml` |

---

## Setup — step by step

### 1. Clone

```bash
git clone https://github.com/marcelofukumoto/spike-ai-bridge.git
cd spike-ai-bridge
```

### 2. Deploy the in-cluster half

Point `kubectl` at the Rancher management cluster, then:

```bash
./deploy.sh
```

`deploy.sh` does three things (re-run it any time you edit `server.py`):

1. Packs `server.py` into the `lizai-spike-app` ConfigMap. **This is the step
   that's easy to miss** — `k8s.yaml` *mounts* that ConfigMap at `/app` but does
   not contain the code.
2. Applies `k8s.yaml`: the `lizai-bridge` ServiceAccount + Role/RoleBinding
   (configmap access), the `lizai-bus-req` / `lizai-bus-resp` ConfigMaps, and the
   `lizai-spike-mcp` Deployment + Service. Then rolls the deployment so the pod
   picks up the code.
3. Applies `agent.yaml`: the `lizai-spike` `AIAgentConfig`, pointed at
   `lizai-spike-mcp.cattle-ai-agent-system.svc`.

Confirm the MCP pod is actually **ready** (it pip-installs `mcp<2 uvicorn
kubernetes` on boot, so give it a moment):

```bash
kubectl -n cattle-ai-agent-system logs deploy/lizai-spike-mcp -f
# wait for:  [bridge] up; bus ns=... req=lizai-bus-req resp=lizai-bus-resp
```

### 3. Run the watcher on your machine

In a **persistent** session (tmux, screen, systemd, or launchd — not a terminal
you'll close):

```bash
KUBECONFIG=/path/to/your/kubeconfig ./watch.sh
```

You should see:

```
[watcher] claude brain started (ns=cattle-ai-agent-system tools='Bash(kubectl:*)' workdir=/Users/you/.lizai-bridge/work model='default')
```

### 4. Chat

Open the Rancher UI → **LizAI**, select the **LizAI Spike** agent, and send a
message such as *"list the deployments in kube-system"* or *"scale the X
deployment to 2"*. The watcher log will show it running `claude -p`, and the
answer appears back in the chat.

Send a message starting with **`reset`** to start a fresh Claude conversation.

---

## Configuration

Both sides read environment variables; the defaults match `k8s.yaml`.

**Watcher (`watch.sh`)**

| Var | Default | Purpose |
|-----|---------|---------|
| `KUBECONFIG` | `~/.kube/config` | Cluster access **and** the identity Claude acts as |
| `MODEL` | *(claude default)* | e.g. pin a specific model; empty uses your pinned default |
| `ALLOWED_TOOLS` | `Bash(kubectl:*)` | What Claude may run locally — kubectl only by design |
| `WORKDIR` | `~/.lizai-bridge/work` | Isolates Claude from any local repo context; holds `session_id` + `last-stream.jsonl` |
| `STREAM_PROGRESS` | `true` | `true` = reply is the progress log + final answer; `false` = final answer only |
| `SHOW_THINKING` | `false` | `true` = include `💭 (thinking…)` markers in the progress log |
| `INTERVAL` | `2` | Bus poll interval (seconds) |
| `BUS_NAMESPACE` / `BUS_REQ` / `BUS_RESP` | `cattle-ai-agent-system` / `lizai-bus-req` / `lizai-bus-resp` | Bus location |

**MCP server (`server.py`, via the Deployment)**

| Var | Default | Purpose |
|-----|---------|---------|
| `BUS_NAMESPACE` / `BUS_REQ` / `BUS_RESP` | as above | Bus location |
| `WATCHER_TIMEOUT` | `300` | Max seconds to wait for the watcher's reply |

---

## Security notes

- The watcher runs Claude **apply-capable**: it can change the cluster through
  your `KUBECONFIG`. Scope that kubeconfig to what you're comfortable letting the
  chat do.
- `ALLOWED_TOOLS` restricts Claude to `kubectl` locally, so it can't run arbitrary
  shell on your machine — full cluster power, contained local blast radius.
- `agent.yaml` sets `humanValidationTools: []`, so `ask_watcher` runs with **no
  confirmation prompt** in the UI. Add the tool there if you want a click-to-approve
  step.
- The repo contains no secrets. Your Claude auth lives with the local `claude`
  CLI; cluster auth lives in your `KUBECONFIG`.

---

## Troubleshooting

- **Agent crashes / no tool appears** (`'NoneType' object has no attribute
  'get'`): the tool must carry `_meta.toolset == "rancher"` (matches the
  `AIAgentConfig` `toolSet`). `server.py` sets this — check you deployed the
  current code (re-run `deploy.sh`).
- **Agent can't connect**: the agent connects on path **`/`**, not `/mcp`.
  `server.py` mounts MCP as a catch-all for this reason. Verify `mcpURL` in
  `agent.yaml` matches the Service name/namespace.
- **Tools don't load**: the server uses MCP **stateless + JSON** mode. Stateful
  SSE mode breaks tool loading here — don't switch it.
- **Replies time out**: check the watcher is running and its `KUBECONFIG` can
  `kubectl -n cattle-ai-agent-system get cm lizai-bus-req`. The MCP server waits
  `WATCHER_TIMEOUT` (300s) then returns a timeout message.
- **Watcher dies when you log out**: run it under tmux/systemd/launchd, not a
  plain shell.

---

## Teardown

```bash
kubectl delete -f agent.yaml
kubectl delete -f k8s.yaml
kubectl -n cattle-ai-agent-system delete configmap lizai-spike-app
# stop watch.sh; optionally: rm -rf ~/.lizai-bridge
```

---

## Files

| File | What it is |
|------|-----------|
| `server.py` | The MCP server (`ask_watcher` tool) — the linchpin between agent and watcher |
| `watch.sh` | The local `claude -p` brain that polls the bus, streams claude's steps into a progress log, and does the real work |
| `k8s.yaml` | MCP server Deployment + Service, `lizai-bridge` RBAC, and the two bus ConfigMaps |
| `agent.yaml` | The `lizai-spike` `AIAgentConfig` pointing the LizAI agent at our MCP server |
| `deploy.sh` | Convenience: pack `server.py`, apply `k8s.yaml`, register `agent.yaml` |
