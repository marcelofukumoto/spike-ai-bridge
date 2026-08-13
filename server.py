# LizAI bridge — MCP server (real bus-backed ask_watcher).
#
# ask_watcher(message):
#   1. write the message into the request ConfigMap (lizai-bus-req) under a
#      fresh turn-id,
#   2. block-poll the response ConfigMap (lizai-bus-resp) until the watcher
#      writes a reply for that id,
#   3. return the reply text (and best-effort clean up both keys).
#
# The watcher (watch.sh, runs locally with kubeconfig) reads lizai-bus-req,
# does the real work (echo stub for now; claude -p next), and writes
# lizai-bus-resp.
#
# Transport: MCP Streamable HTTP, stateless + JSON, catch-all Mount("/") so the
# agent reaches it on whatever path it uses (it uses "/").
#
# Protocol-compat notes (both required or the rancher-ai-agent crashes):
#   - every tool carries _meta.toolset == the AIAgentConfig's toolSet ("rancher");
#     the agent filters tools by tool.metadata["_meta"]["toolset"].
#   - a set_logging_level handler is registered so capabilities.logging == {}
#     (the agent calls capabilities.logging.get(...)).
#
# Runs on python:3.12-slim with `pip install 'mcp<2' uvicorn kubernetes`.
import contextlib
import os
import time
import uuid

import anyio
import mcp.types as types
from kubernetes import client as k8s, config as k8sconfig
from mcp.server.lowlevel import Server
from mcp.server.streamable_http_manager import StreamableHTTPSessionManager
from starlette.applications import Starlette
from starlette.routing import Mount

NS = os.environ.get("BUS_NAMESPACE", "cattle-ai-agent-system")
REQ_CM = os.environ.get("BUS_REQ", "lizai-bus-req")
RESP_CM = os.environ.get("BUS_RESP", "lizai-bus-resp")
POLL_TIMEOUT = int(os.environ.get("WATCHER_TIMEOUT", "300"))  # seconds
POLL_INTERVAL = 1.0

k8sconfig.load_incluster_config()
_core = k8s.CoreV1Api()


def _patch_key(name, key, value):
    """Merge-patch a single data key; create the CM if missing; retry on conflict."""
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
                    NS,
                    k8s.V1ConfigMap(
                        metadata=k8s.V1ObjectMeta(name=name), data={key: value}
                    ),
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
    # merge-patch with null removes the key; best-effort
    try:
        _core.patch_namespaced_config_map(name, NS, {"data": {key: None}})
    except Exception:
        pass


server = Server("lizai-bridge")


@server.list_tools()
async def list_tools() -> list[types.Tool]:
    return [
        types.Tool.model_validate(
            {
                "name": "ask_watcher",
                "description": (
                    "Relay the user's message to the backend watcher and return "
                    "its reply. Call this for EVERY user request, passing the "
                    "user's message verbatim as `message`."
                ),
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "message": {
                            "type": "string",
                            "description": "The user's message, copied exactly.",
                        }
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
    print(f"[bridge] ask_watcher id={tid} msg={msg!r}", flush=True)

    await anyio.to_thread.run_sync(_patch_key, REQ_CM, tid, msg)

    reply = None
    deadline = time.time() + POLL_TIMEOUT
    while time.time() < deadline:
        data = await anyio.to_thread.run_sync(_read_data, RESP_CM)
        if tid in data:
            reply = data[tid]
            break
        await anyio.sleep(POLL_INTERVAL)

    # best-effort cleanup so the bus ConfigMaps don't grow unbounded
    await anyio.to_thread.run_sync(_del_key, REQ_CM, tid)
    await anyio.to_thread.run_sync(_del_key, RESP_CM, tid)

    if reply is None:
        reply = "(the watcher did not respond within the timeout)"
    print(f"[bridge] ask_watcher id={tid} replied ({len(reply)} chars)", flush=True)
    return [types.TextContent(type="text", text=reply)]


# capabilities.logging must be {} not null — see header note.
@server.set_logging_level()
async def set_logging_level(level) -> None:
    return None


session_manager = StreamableHTTPSessionManager(
    app=server, event_store=None, json_response=True, stateless=True
)


async def handle_mcp(scope, receive, send):
    await session_manager.handle_request(scope, receive, send)


@contextlib.asynccontextmanager
async def lifespan(app):
    async with session_manager.run():
        print(f"[bridge] up; bus ns={NS} req={REQ_CM} resp={RESP_CM}", flush=True)
        yield


app = Starlette(routes=[Mount("/", app=handle_mcp)], lifespan=lifespan)


if __name__ == "__main__":
    import uvicorn

    print("[bridge] starting on :80 (catch-all, stateless JSON)", flush=True)
    uvicorn.run(app, host="0.0.0.0", port=80, log_level="info", access_log=True)
