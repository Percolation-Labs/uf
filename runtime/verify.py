"""Replay explicit fixtures through the built executable and a loopback instance."""

import json
import os
import socket
import subprocess
import time
import urllib.request
from pathlib import Path
from urllib.error import HTTPError

SERVER = ".uf/server"


def post(base, path, payload, controls, rejected=False):
    req = urllib.request.Request(
        base + path,
        json.dumps(payload).encode(),
        {
            "Content-Type": "application/json",
            "Authorization": "Bearer " + os.environ["UF_TOKEN"],
            **controls,
        },
    )
    try:
        with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(
            req, timeout=15
        ) as response:
            if rejected:
                raise ValueError("expected HTTP 422")
            return response.read().decode()
    except HTTPError as error:
        if rejected and error.code == 422:
            return error.read().decode()
        raise


def check_missing_fields(base, entry, args):
    for field in entry["input"]["required"]:
        incomplete = {k: v for k, v in args.items() if k != field}
        rejection = json.loads(post(base, "/" + entry["name"], incomplete, {}, True))
        if rejection.get("error") != "Invalid arguments":
            raise ValueError(f"expected validation failure without {field}")


def check(base, case, entry):
    name = entry["name"]
    args = case["input"]
    env = os.environ.copy()
    env.pop("UF_KEY", None)
    env.pop("UF_AT", None)
    headers = {}
    extra = {}
    deferred = entry["execution"] not in ("stream", "immediate")
    rejected = "error" in case
    if rejected and (not entry.get("errors") or "expected" in case):
        raise ValueError("expected a single declared business error")
    if deferred:
        if "expected" in case:
            raise ValueError("deferred checks compare run IDs only")
        headers["Idempotency-Key"] = env["UF_KEY"] = extra["idempotency_key"] = case["key"]
        if entry["execution"] == "scheduled":
            extra["run_at"] = case["at"]
            headers["X-UF-Run-At"] = env["UF_AT"] = str(case["at"])
    call = subprocess.run(
        [SERVER, "call", name],
        input=json.dumps(args),
        text=True,
        env=env,
        capture_output=True,
        check=False,
    )
    if call.returncode != int(rejected):
        raise ValueError("unexpected local exit status")
    raw = call.stderr if rejected else call.stdout
    remote = post(base, "/" + name, args, headers, rejected)
    parse = json.loads
    if entry["execution"] == "stream":

        def parse(s):
            return [json.loads(line) for line in s.splitlines()]

    observations = [parse(raw), parse(remote)]
    if entry["mcp"]:
        message = {
            "jsonrpc": "2.0",
            "method": "tools/call",
            "id": 1,
            "params": {"name": name, "arguments": args | extra},
        }
        result = json.loads(post(base, "/mcp", message, {}))["result"]
        if result.get("isError", False) != rejected:
            raise ValueError("unexpected MCP error state")
        observations.append(result["structuredContent"])
    if deferred:
        ids = {item["run_id"] for item in observations}
        if len(ids) != 1:
            raise ValueError("deferred checks compare run IDs only")
    elif any(
        item != ({"error": case["error"]} if rejected else case["expected"]) for item in observations
    ):
        raise ValueError("response differs from expected result")
    print(
        name,
        "· local + HTTP" + (" + MCP" if entry["mcp"] else ""),
        "·",
        observations[0]["run_id"] if deferred else "passed",
    )


def main():
    cases = json.loads(Path("checks.json").read_text())
    if not isinstance(cases, list) or not cases:
        raise ValueError("empty checks.json")
    entries = {t["name"]: t for t in json.loads(Path(".uf/functions.json").read_text())}
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = str(sock.getsockname()[1])
    base = "http://127.0.0.1:" + port
    with subprocess.Popen([SERVER, "serve", port], stderr=subprocess.DEVNULL) as child:
        try:
            for _ in range(100):
                if child.poll() is not None:
                    raise ValueError("test server exited")
                try:
                    with socket.create_connection(("127.0.0.1", int(port)), timeout=0.2):
                        break
                except OSError:
                    time.sleep(0.03)
            else:
                raise ValueError("server unavailable")
            checked = set()
            for i, case in enumerate(cases, 1):
                try:
                    name = case["operation"]
                    check(base, case, entries[name])
                    if name not in checked:
                        check_missing_fields(base, entries[name], case["input"])
                        checked.add(name)
                except (
                    TypeError,
                    KeyError,
                    ValueError,
                    OSError,
                    subprocess.CalledProcessError,
                ) as error:
                    raise SystemExit(f"uf check: case {i}: {error}") from error
        finally:
            child.terminate()


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        raise SystemExit(f"uf check: {error}") from error
