"""Exercise the generated desktop package against a real UF app. Requires Node 20+."""

import json
import os
import socket
import subprocess as sp
import tempfile
import time
from pathlib import Path
from zipfile import ZipFile

UF = os.getenv("UF_BIN", str(Path(__file__).resolve().parents[1] / "uf"))
BUNDLE = Path(".uf/desktop.mcpb")
ENTRY = "server/index.cjs"


def uf(*args):
    return sp.check_output([UF, *args], text=True).strip()


def frame(method, ident=None, **params):
    data = {"jsonrpc": "2.0", "method": method, "params": params}
    if ident is not None:
        data["id"] = ident
    return json.dumps(data) + "\n"


def exchange(port, token, frames):
    result = sp.run(
        ["node", ENTRY],
        input=frames,
        text=True,
        capture_output=True,
        check=True,
        timeout=10,
        env={**os.environ, "UF_TOKEN": token, "UF_PORT": str(port)},
    )
    assert token not in result.stdout + result.stderr
    return [json.loads(line) for line in result.stdout.splitlines()]


def ready(server, port):
    for _ in range(150):
        assert server.poll() is None
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return
        except OSError:
            time.sleep(0.04)
    raise TimeoutError("UF did not start")


def session(port, token):
    init = frame(
        "initialize",
        1,
        protocolVersion="2025-06-18",
        capabilities={},
        clientInfo={"name": "test", "version": "1"},
    )
    frames = init + frame("notifications/initialized") + frame("tools/list", 2)
    call = frame(
        "tools/call", "run", name="split", arguments={"total": 100, "people": 3}
    )
    messages = exchange(port, token, frames + call)
    assert [m["id"] for m in messages] == [1, 2, "run"]
    assert [t["name"] for t in messages[1]["result"]["tools"]] == ["split"]
    assert messages[2]["result"]["structuredContent"] == {"each": 33, "remainder": 1}
    denied = exchange(port, uf("token", "sam", "--scopes", ""), frames + call)
    assert denied[1]["result"]["tools"] == []
    assert "error" in denied[2] or denied[2]["result"]["isError"]
    assert exchange(port, "not-a-token", call)[0]["error"]["code"] == -32001


def check():
    uf("init", "Desk Example")
    os.chdir("Desk Example")
    token = uf("token", "sam", "--scopes", "quote:read")
    uf("build")
    with ZipFile(BUNDLE) as archive:
        assert sorted(archive.namelist()) == ["manifest.json", ENTRY]
        manifest = json.loads(archive.read("manifest.json"))
        assert manifest["name"] == "uf-desk-example"
        assert manifest["user_config"]["token"]["sensitive"]
        assert manifest["tools_generated"] and "tools" not in manifest
        for path in archive.namelist():
            body = archive.read(path)
            assert (
                token.encode() not in body
                and Path(".env").read_bytes().strip() not in body
            )
        archive.extract(ENTRY)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    server = sp.Popen([UF, "serve", "--port", str(port)])
    try:
        ready(server, port)
        session(port, token)
    finally:
        server.terminate()
        server.wait(timeout=5)
    assert "error" in exchange(port, token, frame("tools/list", 3))[0]
    uf("bundle", "--node", ENTRY, "desk-example")
    with ZipFile(BUNDLE) as archive:
        assert archive.read(ENTRY) == Path(ENTRY).read_bytes()
        assert "user_config" not in json.loads(archive.read("manifest.json"))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as project:
        os.chdir(project)
        check()
    print("Desktop packaging, scoped discovery, invocation and failure checks passed")
