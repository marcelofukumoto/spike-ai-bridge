# LizAI SCOPED bridge — MCP server (relay edition: push to a kubeconfig-free watcher).
#
# Parallel to the original spike (names: lizai-scoped-*). Leaves the running
# lizai-spike bridge untouched.
#
# WHAT CHANGED vs the bus edition:
#   The watcher no longer needs a kubeconfig. Instead of the server writing the
#   message to a ConfigMap and the derived token to a Secret for the watcher to
#   PULL (which required cluster creds + a port-forward), the server now RELAYS
#   each turn to the watcher over an authenticated HTTP long-poll the watcher
#   opens outbound. No ConfigMap bus, no per-turn Secret, no kubernetes client.
#
# ask_watcher(message), per call (this is the tool rancher-ai-agent calls):
#   1. read the caller's Rancher identity from the MCP request headers
#      (R_token = the chatting user's R_SESS/token, R_url = the Rancher URL) —
#      set by rancher-ai-agent for authenticationType: RANCHER.
#   2. MINT a short-TTL, user-derived Rancher token (POST {R_url}/v3/tokens) so the
#      raw R_SESS never leaves the cluster.
#   3. enqueue the turn {id, message, r_token=<derived>, r_url, user_id} and AWAIT
#      the watcher's reply on an in-memory future (bounded by WATCHER_TIMEOUT).
#
# The watcher (watch-scoped.sh, local, NO kubeconfig):
#   GET  /watch/next   long-poll — blocks, then returns the next queued turn.
#   POST /watch/reply  {id, reply} — resolves the awaiting ask_watcher call.
#   Both require:  Authorization: Bearer <WATCHER_TOKEN>.
#   It runs `claude -p` pointed at the Rancher MCP (exposed by its own ingress)
#   using the per-turn derived token in the R_token header — still NO kubeconfig.
#
# The derived token reaches the watcher exactly as before (the watcher must hold a
# Rancher token to act as the user); it now travels one authenticated TLS channel
# instead of sitting in a ConfigMap/Secret readable by anything else in the ns.
#
# Runs on python:3.12-slim with `pip install 'mcp<2' uvicorn requests`.
import asyncio
import contextlib
import contextvars
import json
import os
import time
import uuid

import anyio
import requests
import mcp.types as types
from mcp.server.lowlevel import Server
from mcp.server.streamable_http_manager import StreamableHTTPSessionManager
from starlette.applications import Starlette
from starlette.responses import JSONResponse, Response
from starlette.routing import Mount, Route

TOKEN_TTL_MS = int(os.environ.get("DERIVED_TOKEN_TTL_MS", "600000"))  # 10 min default
POLL_TIMEOUT = int(os.environ.get("WATCHER_TIMEOUT", "300"))          # max wait for a reply
WATCHER_TOKEN = os.environ.get("WATCHER_TOKEN", "")                    # bearer the watcher presents
NEXT_MAX_WAIT = int(os.environ.get("WATCH_NEXT_MAX_WAIT", "50"))       # long-poll cap (seconds)

# request-scoped Rancher identity, populated from headers in handle_mcp()
CTX_TOKEN = contextvars.ContextVar("r_token", default="")
CTX_URL = contextvars.ContextVar("r_url", default="")

# ── the relay: an in-memory queue of pending turns + a map of id -> reply future ──
_turn_q: "asyncio.Queue[dict]" = asyncio.Queue()
_replies: "dict[str, asyncio.Future]" = {}


def _mint_derived_token(r_url: str, r_token: str, tid: str):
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

    # mint a short-TTL user-derived token (never expose the raw R_SESS to the watcher)
    try:
        derived, uid = await anyio.to_thread.run_sync(_mint_derived_token, r_url, r_token, tid)
        print(f"[scoped] id={tid} minted derived token (user={uid})", flush=True)
    except Exception as e:
        print(f"[scoped] id={tid} token mint FAILED: {e}", flush=True)
        return [types.TextContent(type="text", text=f"(scoped bridge: could not establish your scoped cluster identity: {e})")]

    # enqueue the turn for the watcher and await its reply on a future
    loop = asyncio.get_running_loop()
    fut: asyncio.Future = loop.create_future()
    _replies[tid] = fut
    await _turn_q.put({"id": tid, "message": msg, "r_token": derived, "r_url": r_url, "user_id": uid})
    try:
        reply = await asyncio.wait_for(fut, timeout=POLL_TIMEOUT)
    except asyncio.TimeoutError:
        reply = "(the watcher did not respond within the timeout)"
        print(f"[scoped] ask_watcher id={tid} TIMEOUT after {POLL_TIMEOUT}s", flush=True)
    finally:
        _replies.pop(tid, None)

    print(f"[scoped] ask_watcher id={tid} replied ({len(reply)} chars)", flush=True)
    return [types.TextContent(type="text", text=reply)]


@server.set_logging_level()
async def set_logging_level(level) -> None:
    return None


# ── relay HTTP endpoints (the watcher's side) ───────────────────────────────
def _authed(request) -> bool:
    if not WATCHER_TOKEN:
        return False  # fail closed: refuse the relay until a bearer is configured
    return request.headers.get("authorization", "") == f"Bearer {WATCHER_TOKEN}"


async def watch_next(request):
    """Long-poll: block until a turn is available (or the wait cap), then hand it
    to the watcher. 204 = nothing yet, re-poll."""
    if not _authed(request):
        return JSONResponse({"error": "unauthorized"}, status_code=401)
    try:
        wait = min(int(request.query_params.get("wait", "25")), NEXT_MAX_WAIT)
    except ValueError:
        wait = 25
    try:
        turn = await asyncio.wait_for(_turn_q.get(), timeout=wait)
    except asyncio.TimeoutError:
        return Response(status_code=204)
    return JSONResponse(turn)


async def watch_reply(request):
    """Deliver the watcher's reply back to the waiting ask_watcher call."""
    if not _authed(request):
        return JSONResponse({"error": "unauthorized"}, status_code=401)
    try:
        body = await request.json()
    except Exception:
        return JSONResponse({"error": "bad json"}, status_code=400)
    tid = body.get("id")
    reply = body.get("reply", "")
    fut = _replies.get(tid)
    if fut is None:
        # unknown/expired id (the ask_watcher call already timed out) — ack anyway
        return JSONResponse({"ok": False, "reason": "no waiter for id"}, status_code=202)
    if not fut.done():
        fut.set_result(reply)
    return JSONResponse({"ok": True})


async def healthz(request):
    return JSONResponse({"ok": True, "pending": _turn_q.qsize(), "waiters": len(_replies)})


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
        armed = "set" if WATCHER_TOKEN else "MISSING (relay disabled — set WATCHER_TOKEN)"
        print(f"[scoped] up; relay endpoints /watch/next /watch/reply, bearer={armed}, ttl_ms={TOKEN_TTL_MS}", flush=True)
        yield


# Specific relay routes first; the MCP catch-all Mount("/") handles the agent's
# ask_watcher calls (path "/", in-cluster) last.
app = Starlette(
    routes=[
        Route("/watch/next", watch_next, methods=["GET"]),
        Route("/watch/reply", watch_reply, methods=["POST"]),
        Route("/healthz", healthz, methods=["GET"]),
        Mount("/", app=handle_mcp),
    ],
    lifespan=lifespan,
)

if __name__ == "__main__":
    import uvicorn
    requests.packages.urllib3.disable_warnings()  # self-signed Rancher in dev
    print("[scoped] starting on :80 (relay + MCP, stateless JSON)", flush=True)
    uvicorn.run(app, host="0.0.0.0", port=80, log_level="info", access_log=True)
