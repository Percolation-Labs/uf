"""Build real policies and exercise the generated entry points over loopback."""

import http.client
import json
import os
import shutil
import socket
import subprocess as sp
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
UF = os.environ.get("UF_BIN", str(ROOT / "uf"))
BODY = {"amount": 80, "paid": 40}
EXTRA = """
let%universal staff : invoice -> (balance,string) result = Finance.balance
[@@description "Project default only."]

let reports = Pool.named "reports" ~concurrency:2 ~timeout:4

let wait q =
  let key = string_of_int q.paid in
  Out_channel.with_open_text key (fun _ -> ());
  while not (Sys.file_exists ("done-" ^ key)) do Unix.sleepf 0.01 done;
  Finance.balance q

let%universal hold : invoice -> (balance,string) result = wait
[@@description "Hold a shared slot."]
[@@policy reporting]
[@@pool reports]
[@@security finance]
[@@timeout 1]

let%universal rows : invoice -> (balance Seq.t,string) result =
 fun q -> Ok (Seq.init 1 (fun _ -> Result.get_ok (wait q)))
[@@description "Hold the pool while streaming."]
[@@policy reporting]
[@@pool compute]
[@@execution Stream]

let%universal rest : invoice -> (balance,string) result = Finance.balance
[@@description "REST exposure."]
[@@security Security.require ~exposure:Http ["operator"]]
"""


def cli(*args, deny=False, **env):
    p = sp.run(
        [UF, *args],
        text=True,
        capture_output=True,
        input=json.dumps(BODY),
        env=os.environ | env,
        timeout=60,
        check=False,
    )
    assert (p.returncode != 0) == deny, (args, p.stdout, p.stderr)
    return p.stderr if deny else p.stdout.strip()


def call(path, payload=BODY, token=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=6)
    try:
        headers = {
            "Authorization": "Bearer " + (token or os.environ["UF_TOKEN"]),
            "Content-Type": "application/json",
        }
        if path == "openapi.json":
            conn.request("GET", "/" + path, headers=headers)
        else:
            conn.request("POST", "/" + path, json.dumps(payload), headers)
        response = conn.getresponse()
        return response.status, json.loads(response.read())
    finally:
        conn.close()


def mcp(method, params, token=None):
    code, reply = call(
        "mcp", {"jsonrpc": "2.0", "method": method, "id": 1, "params": params}, token
    )
    assert code == 200
    return reply["result"]


def wait(check):
    end = time.monotonic() + 5
    while time.monotonic() < end:
        try:
            if check():
                return
        except ConnectionRefusedError:
            pass
        time.sleep(0.02)
    raise AssertionError("condition timed out")


def access():
    staff = cli("token", "--scopes", "staff")
    assert set(call("openapi.json", token=staff)[1]["paths"]) == {"/staff"}
    paths = call("openapi.json")[1]["paths"]
    assert paths["/audit"]["post"]["x-scopes"] == [
        "audit:read",
        "finance:access",
        "staff",
    ]
    resources = paths["/audit"]["post"]["x-resources"]
    assert resources == {
        "pools": [{"name": "compute", "concurrency": 1}],
        "timeout_seconds": 2,
        "max_input_bytes": 512,
    }
    assert [p["name"] for p in paths["/hold"]["post"]["x-resources"]["pools"]] == [
        "compute",
        "reports",
    ]
    tools = {t["name"]: t for t in mcp("tools/list", {})["tools"]}
    assert "rest" not in tools and "/rest" in paths
    assert tools["audit"]["inputSchema"]["x-resources"] == resources
    schema = paths["/audit"]["post"]["requestBody"]["content"]["application/json"][
        "schema"
    ]
    catalog = {e["name"]: e for e in json.loads(Path(".uf/functions.json").read_text())}
    assert tools["audit"]["inputSchema"] == schema == catalog["audit"]["input"]
    assert paths["/staff"]["post"]["x-scopes"] == ["staff"]
    assert "compute" in cli("run", "audit", "--help")
    for scopes in [
        "staff finance:access",
        "staff audit:read",
        "finance:access audit:read",
    ]:
        token = cli("token", "--scopes", scopes)
        assert call("audit", token=token)[0] == 403
        assert "403" in cli("call", "audit", deny=True, UF_TOKEN=token)
        assert "audit" not in [t["name"] for t in mcp("tools/list", {}, token)["tools"]]
    assert call("audit", {"amount": "x" * 550})[0] == 413
    assert call("balance", {"amount": "x" * 550})[0] == 422
    assert call("balance")[0] == 200
    print("Project, module, function, CLI, REST and MCP policies passed")


def sharing(name, key):
    with ThreadPoolExecutor(1) as pool:
        job = pool.submit(call, name, BODY | {"paid": key})
        try:
            wait(Path(str(key)).exists)
            assert call("staff")[0] == 200
            assert call("audit")[0] == 503
            assert mcp("tools/call", {"name": "balance", "arguments": BODY})["isError"]
            if name == "hold":
                assert job.result()[0] == 503
                assert call("balance")[0] == 503
        finally:
            Path(f"done-{key}").touch()
        if name == "rows":
            assert job.result() == (200, {"due": 80 - key})
        wait(lambda: call("balance")[0] == 200)
    print(name, "retained its slot through completion")


def invalid():
    f = Path("functions.ml")
    original = f.read_text()
    for before, after, reason in [
        ("@@timeout 2", "@@timeout 6", "timeout must be"),
        ("end\n", "end [@@policy reporting]\n", "inside the module"),
        ("@@max_input_bytes 512", "@@max_input_bytes 5000", "max_input_bytes must be"),
        ("@@@policy reporting", "@@@polciy reporting", "Unknown floating attribute"),
        ("@@pool reports", "@@pool reports] [@@pool compute", "duplicate pool"),
        ("@@@policy reporting", "@@@policy missing", "Unbound value"),
        (
            "@@timeout 2",
            '@@timeout 2] [@@exposure Public] [@@security Security.require ~exposure:Http ["extra"]',
            "Cannot widen",
        ),
    ]:
        f.write_text(original.replace(before, after))
        err = cli("build", deny=True)
        assert reason in err, err
    f.write_text(original)
    assert json.loads(cli("call", "balance")) == {"due": 40}
    print("Invalid policies rejected and last good binary preserved")
    policies = Path("policies.ml")
    policies.write_text(
        policies.read_text().replace(
            '"staff"', 'Option.value (Sys.getenv_opt "TEST_STAFF") ~default:"staff"'
        )
    )
    cli("build")
    assert "Resolved policies differ" in cli(
        "call", "balance", deny=True, TEST_STAFF="other"
    )
    print("Runtime policy drift rejected")


def mounted():
    for file in ("uf.json", "uf.lock"):
        shutil.copy(ROOT / "examples/bank" / file, file)
    cli("build", "--offline")
    paths = json.loads(Path(".uf/openapi.json").read_text())["paths"]
    assert paths["/get_account"]["post"]["x-scopes"] == ["accounts:read", "staff"]
    print("Mounted RPC inherited the project default")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(
            shutil.copytree(
                ROOT / "examples/policies",
                Path(tmp) / "app",
                ignore=shutil.ignore_patterns(".env", ".uf"),
            )
        )
        with Path("functions.ml").open("a") as dst:
            dst.write(EXTRA)
        cli("build")
        os.environ["UF_TOKEN"] = cli("token")
        cli("check")
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        with sp.Popen([UF, "serve", "--port", str(port)]) as proc:
            try:
                wait(lambda: call("staff")[0] == 200)
                access()
                sharing("hold", 1)
                sharing("rows", 2)
            finally:
                proc.terminate()
        invalid()
        mounted()
