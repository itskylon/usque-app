"""Offline protocol checks. Never dispatch a real tool or launch the GUI."""
import json
import subprocess
import sys
from pathlib import Path


def rpc(method, request_id=None, **params):
    message = {"jsonrpc": "2.0", "method": method, "params": params}
    if request_id is not None:
        message["id"] = request_id
    return json.dumps(message)


def main(binary):
    modern = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
              "io.modelcontextprotocol/clientInfo": {"name": "test", "version": "1"},
              "io.modelcontextprotocol/clientCapabilities": {}}
    requests = [
        rpc("initialize", 0, protocolVersion="2025-06-18", capabilities={},
            clientInfo={"name": "test", "version": "1"}),
        rpc("notifications/initialized"),
        rpc("notifications/cancelled", requestId="none"),
        rpc("tools/call", name="ignored"),
        rpc("ping", "1"),
        rpc("tools/list", 2),
        rpc("tools/call", 3, name="__unknown_tool__", arguments={}),
        rpc("tools/call", 4, arguments=[]),
        rpc("unknown", 5),
        "{bad",
        "[]",
        "x" * 70000,
        rpc("ping", False),
        rpc("server/discover", 6, _meta=modern),
        rpc("tools/list", 7, _meta=modern),
        rpc("ping", 8, _meta={"io.modelcontextprotocol/protocolVersion": "2099-01-01"}),
        rpc("ping", 9),
    ]
    run = subprocess.run([str(binary), "--mcp"], input="\n".join(requests) + "\n",
                         capture_output=True, text=True, timeout=10, check=True)
    replies = [json.loads(line) for line in run.stdout.splitlines()]
    assert all(reply["jsonrpc"] == "2.0" for reply in replies)
    assert [r["id"] for r in replies] == [0, "1", 2, 3, 4, 5, None, None, None, None, 6, 7, 8, 9]
    init = replies[0]["result"]
    assert init["protocolVersion"] == "2025-06-18" and "tools" in init["capabilities"]
    assert replies[1]["result"] == replies[-1]["result"] == {}
    tools = replies[2]["result"]["tools"]
    assert tools and len({t["name"] for t in tools}) == len(tools)
    assert all(t["inputSchema"]["type"] == "object" for t in tools)
    assert [r["error"]["code"] for r in replies[3:10]] == [
        -32602, -32602, -32601, -32700, -32600, -32600, -32600]
    discover = replies[10]["result"]
    assert "2026-07-28" in discover["supportedVersions"] and "tools" in discover["capabilities"]
    assert replies[11]["result"] == {"tools": tools, "resultType": "complete"}
    assert replies[12]["error"]["code"] == -32022
    print(f"MCP stdio OK ({len(tools)} tools, {len(replies)} replies, no GUI calls)")


if __name__ == "__main__":
    default = Path(__file__).resolve().parents[1] / "build/Usque Native.app/Contents/MacOS/UsqueNative"
    main(Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else default)
