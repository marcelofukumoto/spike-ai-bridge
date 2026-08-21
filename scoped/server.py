# LizAI SCOPED bridge — MCP server (bus-backed ask_watcher, per-user token minting).
#
# Parallel to the original spike (different names: lizai-scoped-*). Leaves the
# running lizai-spike bridge untouched.
#
# ask_watcher(message), per call:
#   1. read the caller's Rancher identity from the MCP request headers
#      (R_token = the chatting user's R_SESS/token, R_url = the Rancher URL) —
#      set by rancher-ai-agent for authenticationType: RANCHER.
#   2. MINT a short-TTL, user-derived Rancher token (POST {R_url}/v3/tokens) so the
#      raw R_SESS never leaves the cluster / never hits the bus.
#   3. write the derived token into a per-turn SECRET (lizai-scoped-turn-<id>) —
#      NOT a ConfigMap, and never alongside the chat text.
#   4. write the MESSAGE into the request ConfigMap (lizai-scoped-req) under <id>.
#   5. block-poll the response ConfigMap (lizai-scoped-resp) for the reply.
#   6. best-effort cleanup: delete the per-turn Secret + both bus keys.
#
# The watcher (watch-scoped.sh, local) reads lizai-scoped-req + the per-turn
# Secret, runs `claude -p` pointed at rancher-mcp-server with that token (NO
# kubeconfig), and writes lizai-scoped-resp.
#
# Runs on python:3.12-slim with `pip install 'mcp<2' uvicorn kubernetes requests`.
import contextlib
import contextvars
import os
import time
import uuid

import anyio
import requests
import mcp.types as types
from kubernetes import client as k8s, config as k8sconfig
from mcp.server.lowlevel import Server
from mcp.server.streamable_http_manager import StreamableHTTPSessionManager
from starlette.applications import Starlette
from starlette.routing import Mount

NS = os.environ.get("BUS_NAMESPACE", "cattle-ai-agent-system")
# per-turn derived-token Secrets live in a DEDICATED namespace so the watcher's
# ServiceAccount can be granted `get secrets` there without seeing llm-secret etc.
TOKEN_NS = os.environ.get("TOKEN_NAMESPACE", "lizai-scoped-tokens")
REQ_CM = os.environ.get("BUS_REQ", "lizai-scoped-req")
RESP_CM = os.environ.get("BUS_RESP", "lizai-scoped-resp")
SECRET_PREFIX = os.environ.get("TURN_SECRET_PREFIX", "lizai-scoped-turn-")
TOKEN_TTL_MS = int(os.environ.get("DERIVED_TOKEN_TTL_MS", "600000"))  # 10 min default
POLL_TIMEOUT = int(os.environ.get("WATCHER_TIMEOUT", "300"))
POLL_INTERVAL = 1.0

k8sconfig.load_incluster_config()
_core = k8s.CoreV1Api()

# request-scoped Rancher identity, populated from headers in handle_mcp()
CTX_TOKEN = contextvars.ContextVar("r_token", default="")
CTX_URL = contextvars.ContextVar("r_url", default="")


def _mint_derived_token(r_url: str, r_token: str, tid: str) -> str:
    """Exchange the caller's token for a short-TTL, user-scoped Rancher token.
    Inherits the caller's RBAC; bounded by TTL. Never returns the raw R_SESS."""
    if not r_url or not r_token:
        raise RuntimeError("missing R_url/R_token headers — cannot mint scoped token")
    resp = requests.post(
        f"{r_url.rstrip('/')}/v3/tokens",
        headers={"Authorization": f"Bearer {r_token}", "Content-Type": "application/json"},
        json={"type": "token", "description": f"lizai-scoped {tid}", "ttl": TOKEN_TTL_MS},
        verify=False,
        timeout=15,
    )
    resp.raise_for_status()
    data = resp.json()
    tok = data.get("token")
    if not tok:
        raise RuntimeError("token mint returned no token")
    return tok, (data.get("userId") or "unknown")


def _write_turn_secret(tid: str, derived: str, r_url: str, user_id: str):
    name = f"{SECRET_PREFIX}{tid}"
    body = k8s.V1Secret(
        metadata=k8s.V1ObjectMeta(name=name, labels={"app": "lizai-scoped", "turn": tid}),
        # user_id keys the per-user Claude session on the watcher (Option C)
        string_data={"R_token": derived, "R_url": r_url, "user_id": user_id},
        type="Opaque",
    )
    try:
        _core.create_namespaced_secret(TOKEN_NS, body)
    except k8s.exceptions.ApiException as e:
        if e.status == 409:
            _core.replace_namespaced_secret(name, TOKEN_NS, body)
        else:
            raise


def _del_turn_secret(tid: str):
    try:
        _core.delete_namespaced_secret(f"{SECRET_PREFIX}{tid}", TOKEN_NS)
    except Exception:
        pass


def _patch_key(name, key, value):
    for _ in range(6):
        try:
            _core.patch_namespaced_config_map(name, NS, {"data": {key: value}})
            return
        except k8s.exceptions.ApiException as e:
            if e.status == 409:
                time.sleep(0.2)
                continue
            if e.status == 404:
                _core.create_namespaced_config_map(
                    NS, k8s.V1ConfigMap(metadata=k8s.V1ObjectMeta(name=name), data={key: value})
                )
                return
            raise


def _read_data(name):
    try:
        return _core.read_namespaced_config_map(name, NS).data or {}
    except k8s.exceptions.ApiException as e:
        if e.status == 404:
            return {}
        raise


def _del_key(name, key):
    try:
        _core.patch_namespaced_config_map(name, NS, {"data": {key: None}})
    except Exception:
        pass


server = Server("lizai-scoped-bridge")


@server.list_tools()
async def list_tools() -> list[types.Tool]:
    return [
        types.Tool.model_validate(
            {
                "name": "ask_watcher",
                "description": (
                    "Relay the user's message to the backend watcher and return its "
                    "reply. Call this for EVERY user request, passing the user's "
                    "message verbatim as `message`."
                ),
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "message": {"type": "string", "description": "The user's message, copied exactly."}
                    },
                    "required": ["message"],
                },
                "_meta": {"toolset": "rancher"},
            }
        )
    ]


@server.call_tool()
async def call_tool(name: str, arguments: dict) -> list[types.ContentBlock]:
    msg = (arguments or {}).get("message", "")
    tid = uuid.uuid4().hex
    r_token = CTX_TOKEN.get()
    r_url = CTX_URL.get()
    print(f"[scoped] ask_watcher id={tid} msg={msg!r} has_token={bool(r_token)} url={r_url!r}", flush=True)

    # 1-3: mint a short-TTL user-derived token and stash it in a per-turn Secret.
    try:
        derived, uid = await anyio.to_thread.run_sync(_mint_derived_token, r_url, r_token, tid)
        await anyio.to_thread.run_sync(_write_turn_secret, tid, derived, r_url, uid)
        print(f"[scoped] id={tid} minted derived token (user={uid}) + wrote secret {SECRET_PREFIX}{tid}", flush=True)
    except Exception as e:
        print(f"[scoped] id={tid} token mint FAILED: {e}", flush=True)
        return [types.TextContent(type="text", text=f"(scoped bridge: could not establish your scoped cluster identity: {e})")]

    # 4-5: message onto the bus, poll for the watcher's reply.
    await anyio.to_thread.run_sync(_patch_key, REQ_CM, tid, msg)
    reply = None
    deadline = time.time() + POLL_TIMEOUT
    while time.time() < deadline:
        data = await anyio.to_thread.run_sync(_read_data, RESP_CM)
        if tid in data:
            reply = data[tid]
            break
        await anyio.sleep(POLL_INTERVAL)

    # 6: cleanup — token also self-expires via TTL.
    await anyio.to_thread.run_sync(_del_turn_secret, tid)
    await anyio.to_thread.run_sync(_del_key, REQ_CM, tid)
    await anyio.to_thread.run_sync(_del_key, RESP_CM, tid)

    if reply is None:
        reply = "(the watcher did not respond within the timeout)"
    print(f"[scoped] ask_watcher id={tid} replied ({len(reply)} chars)", flush=True)
    return [types.TextContent(type="text", text=reply)]


@server.set_logging_level()
async def set_logging_level(level) -> None:
    return None


session_manager = StreamableHTTPSessionManager(app=server, event_store=None, json_response=True, stateless=True)


async def handle_mcp(scope, receive, send):
    # Capture the Rancher identity headers into request-scoped context vars so
    # call_tool can read them. ASGI header names are lowercased byte strings.
    if scope["type"] == "http":
        hdrs = {k.decode().lower(): v.decode() for k, v in scope.get("headers", [])}
        CTX_TOKEN.set(hdrs.get("r_token", ""))
        CTX_URL.set(hdrs.get("r_url", ""))
    await session_manager.handle_request(scope, receive, send)


@contextlib.asynccontextmanager
async def lifespan(app):
    async with session_manager.run():
        print(f"[scoped] up; ns={NS} req={REQ_CM} resp={RESP_CM} secret_prefix={SECRET_PREFIX} ttl_ms={TOKEN_TTL_MS}", flush=True)
        yield


app = Starlette(routes=[Mount("/", app=handle_mcp)], lifespan=lifespan)

if __name__ == "__main__":
    import uvicorn
    requests.packages.urllib3.disable_warnings()  # self-signed Rancher in dev
    print("[scoped] starting on :80 (catch-all, stateless JSON)", flush=True)
    uvicorn.run(app, host="0.0.0.0", port=80, log_level="info", access_log=True)
