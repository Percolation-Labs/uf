# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx"]
# ///
"""One contract per operation, exercised locally, through HTTP and over MCP."""

import json
import os
import socket
import subprocess as sp
import tempfile
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import ClassVar

import httpx

UF = os.environ.get("UF_BIN", str(Path(__file__).resolve().parents[1] / "uf"))
PROJECT = "uf-test-" + uuid.uuid4().hex[:12]
ORDER = {"units": 3, "price": 4}


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def cli(*cmd, body=None, deny=False):
    r = sp.run([UF, *cmd], input=json.dumps(body), capture_output=True, text=True, check=False)
    assert (r.returncode != 0) == deny, (cmd, r.stderr[-500:])
    return r.stderr if deny else r.stdout.strip()


def local(name, *args, body=ORDER):
    return json.loads(cli("call", name, *args, body=body))


def compose(*args):
    return sp.check_output(["docker", "compose", "-p", PROJECT, *args], text=True).strip()


def sql(command):
    return compose(
        "exec",
        "-T",
        "db",
        "psql",
        "-U",
        "postgres",
        "-v",
        "ON_ERROR_STOP=1",
        "-Atqc",
        command,
    )


def rpc(http, name, args):
    msg = {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": {"name": name, "arguments": args},
    }
    return http.post("/mcp", json=msg).raise_for_status().json()


def status(ref):
    return json.loads(cli("status", ref))


def work():
    return json.loads(cli("worker", "--once"))


FLAGS = ["--units", "3", "--price", "4"]


def generated_cli():
    os.environ.pop("UF_TOKEN", None)
    listing = cli("--help")
    commands = listing.split("{", 1)[1].split("}", 1)[0].split(",")
    assert "quote" in commands and "normalize" not in commands
    help_text = cli("quote", "--help")
    assert "quote:read" in help_text and "--units INTEGER" in help_text
    assert "UF_TOKEN" in cli("quote", *FLAGS, deny=True)
    assert "invalid choice" in cli("normalize", *FLAGS, deny=True)
    assert "invalid choice" in cli("run", "normalize", *FLAGS, deny=True)
    assert "--units" in cli("quote", "--price", "2", deny=True)
    assert "invalid int" in cli("quote", "--price", "x", "--units", "3", deny=True)
    assert "duplicate" in cli("quote", *FLAGS, "--units", "1", deny=True)
    assert "--key" in cli("estimate", *FLAGS, deny=True)
    assert "--at" in cli("later", *FLAGS, "--key", "k", deny=True)
    os.environ["UF_TOKEN"] = cli("token", "--scopes", "other")
    assert "403" in cli("quote", *FLAGS, deny=True)
    print("Generated CLI help, privacy, arguments and authorization passed")


def parity(http):
    assert "normalize" not in {
        e["name"] for e in json.loads(Path(".uf/functions.json").read_text())
    }
    assert "normalize" not in Path(".uf/client.ml").read_text()
    assert "/normalize" not in http.get("/openapi.json").json()["paths"]
    assert {t["name"] for t in json.loads(Path(".uf/mcp.json").read_text())} == {
        "quote",
        "estimate",
        "review",
        "uf_status",
    }
    assert "403" in cli("call", "normalize", body=ORDER, deny=True)
    assert http.post("/normalize", json=ORDER).status_code == 403
    for name in ("normalize", "later", "installments"):
        assert "structuredContent" not in rpc(http, name, ORDER).get("result", {})
    expected = local("quote")
    assert expected == json.loads(cli("quote", *FLAGS)) == {"amount": 12}
    assert (
        http.post("/quote", json=ORDER).json()
        == rpc(http, "quote", ORDER)["result"]["structuredContent"]
        == expected
    )
    rows = cli("call", "installments", body=ORDER).splitlines()
    assert rows == cli("installments", *FLAGS).splitlines()
    stream = http.post("/installments", json=ORDER)
    assert stream.headers["content-type"].startswith("application/x-ndjson")
    assert rows == stream.text.splitlines() and len(rows) == 3
    assert sum(json.loads(row)["amount"] for row in rows) == expected["amount"]
    limited = {"Authorization": "Bearer " + cli("token", "--scopes", "quote:read")}
    paths = http.get("/openapi.json", headers=limited).json()["paths"]
    assert "/review" not in paths and "/estimate" not in paths and "/quote" in paths
    assert http.post("/estimate", json=ORDER, headers=limited).status_code == 403
    assert http.post("/estimate", json=ORDER).status_code == 400
    ref = local("estimate", "--key", "one")["run_id"]
    receipt = rpc(http, "estimate", ORDER | {"idempotency_key": "one"})["result"]["structuredContent"]
    assert receipt == {"run_id": ref, "state": "queued"}
    first_status = rpc(http, "uf_status", {"run_id": ref})["result"]["content"][0]["text"]
    assert json.loads(first_status)["run_id"] == ref
    assert json.loads(cli("estimate", *FLAGS, "--key", "one"))["run_id"] == ref
    assert json.loads(cli("run", "estimate", *FLAGS, "--key", "one"))["run_id"] == ref
    retry = http.post("/estimate", json=ORDER, headers={"Idempotency-Key": "one"})
    assert retry.status_code == 202 and retry.json()["run_id"] == ref
    assert (
        rpc(http, "estimate", ORDER | {"idempotency_key": "one"})["result"]["structuredContent"]
        == retry.json()
    )
    assert (
        http.post(
            "/estimate", json=ORDER | {"price": 2}, headers={"Idempotency-Key": "one"}
        ).status_code
        == 409
    )
    with ThreadPoolExecutor(2) as pool:
        responses = list(pool.map(lambda _: work(), range(2)))
    assert responses.count({}) == 1
    assert http.get("/runs/" + ref).json() == status(ref)
    assert status(ref)["result"] == expected
    completed = json.loads(
        rpc(http, "uf_status", {"run_id": ref})["result"]["content"][0]["text"]
    )
    assert completed["state"] == "succeeded" and completed["result"] == expected
    assert (
        http.get(
            "/runs/" + ref, headers={"Authorization": "Bearer " + cli("token", "other")}
        ).status_code
        == 404
    )
    assert http.post(rest + "/rpc/uf_claim", json={"version": "x"}).status_code in (
        401,
        403,
        404,
    )
    print("Local, HTTP, MCP, voice status follow-up, privacy, streams, atomic replay, worker race and ownership passed")


def concurrent_replay(http):
    def submit(_):
        reply = http.post("/estimate", json=ORDER, headers={"Idempotency-Key": "race"})
        assert reply.status_code == 202
        return reply.json()["run_id"]

    with ThreadPoolExecutor(8) as pool:
        ids = set(pool.map(submit, range(100)))
    assert len(ids) == 1
    assert sql("select count(*) from uf.runs where request_key='race'") == "1"
    assert work()["run_id"] in ids
    assert work() == {}
    print("100 submissions across eight concurrent callers produced one run")


def transitions(http):
    scheduled = json.loads(
        cli("later", *FLAGS, "--key", "schedule", "--at", str(int(time.time()) + 90))
    )
    assert work() == {}
    sql("update uf.runs set due=now() where operation='later'")
    assert work()["run_id"] == scheduled["run_id"]
    ref = local("review", "--key", "approved", body=ORDER | {"price": -1})["run_id"]
    assert work() == {} and status(ref)["state"] == "waiting"
    cli("approve", ref)
    assert work()["state"] == "queued" and status(ref)["step"] == 1
    assert work()["state"] == "succeeded" and status(ref)["result"] == {"amount": 0}
    assert sql(f"select count(*) from uf.events where run_id='{ref}' and state='running'") == "2"
    denied = local("review", "--key", "deny")["run_id"]
    cli("reject", denied)
    assert work() == {} and status(denied)["state"] == "rejected"
    revoked = local("review", "--key", "revoked")["run_id"]
    cli("approve", revoked)
    work()
    sql("delete from uf.grants where fn='normalize'")
    assert work()["state"] == "failed"
    assert http.get("/runs/" + revoked).status_code == 403
    assert (
        http.post("/review", json=ORDER, headers={"Idempotency-Key": "revoked"}).status_code == 403
    )
    sql("insert into uf.grants values('sam','normalize','promotions:read quote:read')")
    assert status(revoked)["error"] == "revoked"
    print("Scheduled start, approval, restart at checkpoint and revocation passed")


def recovery():
    ref = local("estimate", "--key", "crash")["run_id"]
    claim = json.loads(sql(f"select api.uf_claim(build) from uf.runs where id='{ref}'"))
    assert work() == {}
    sql(f"update uf.runs set lease_until=now() where id='{ref}'")
    assert work()["state"] == "succeeded"
    sql(f"""do $$ begin
      perform api.uf_finish('{ref}','{claim["lease"]}','done','{{}}');
      raise exception 'stale worker succeeded';
    exception when sqlstate 'PT409' then null;end $$;""")
    assert status(ref)["result"] == {"amount": 12}
    ref = local("estimate", "--key", "retry")["run_id"]
    for _ in range(3):
        sql(f"update uf.runs set due=now() where id='{ref}'")
        sql(f"select api.uf_claim(build) from uf.runs where id='{ref}'")
        sql(f"select api.uf_finish(id,lease,'exception',null) from uf.runs where id='{ref}'")
    assert status(ref)["error"] == "exception"
    assert sql(f"select attempts from uf.runs where id='{ref}'") == "3"
    print("Lease recovery, stale completion fencing and bounded retries passed")


class Mock(BaseHTTPRequestHandler):
    spans: ClassVar[list] = []
    target = "quote"

    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert "Authorization" not in self.headers
        if self.path == "/v1/traces":
            self.spans.append(data)
            result = {}
        else:
            assert [t["function"]["name"] for t in data["tools"]] == ["quote"]
            call = {"function": {"name": self.target, "arguments": json.dumps(ORDER)}}
            result = {"choices": [{"message": {"tool_calls": [call]}}]}
        self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps(result).encode())


def integrations():
    with ThreadingHTTPServer(("127.0.0.1", 0), Mock) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{server.server_port}"
        os.environ.update(
            UF_MODEL_URL=base + "/v1/chat/completions", UF_OTLP_URL=base + "/v1/traces"
        )
        assert json.loads(cli("agent", body="quote")) == local("quote")
        Mock.target = "normalize"
        assert "403" in cli("agent", body="quote", deny=True)
        traces = json.dumps(Mock.spans)
        assert "uf.quote" in traces and "units" not in traces and "eyJ" not in traces
        server.shutdown()
    print("Model allowlist, by-name rejection and redacted OTLP passed")


def policy_fixture(source, original):
    Path("policies.ml").write_text(
        'let staff = Security.require ["staff"]\n'
        'let pool = Pool.named "reports" ~concurrency:8 ~timeout:4\n'
        "let reports = Policy.create ~security:staff ~pool\n"
    )
    source.write_text(
        original.replace(
            "[@@execution Durable]", "[@@execution Durable]\n[@@policy Policies.reports]"
        ).replace(
            "[@@exposure Internal]",
            '[@@exposure Internal]\n[@@security Security.require ["promotions:read"]]',
        )
    )
    sql("update uf.grants set scope='quote:read staff' where fn='estimate'")
    sql("update uf.grants set scope='promotions:read quote:read' where fn='normalize'")


def exercise():
    source = Path("functions.ml")
    original = source.read_text()
    source.write_text(original.replace("@@exposure Internal", "@@exposre Internal"))
    assert "Unknown universal attribute exposre" in cli("build", deny=True)
    policy_fixture(source, original)
    cli("build")
    generated_cli()
    os.environ["UF_TOKEN"] = cli("token")
    fixture = Path("checks.json")
    cases = json.loads(fixture.read_text())
    cases.append({"operation": "estimate", "input": ORDER, "key": "one"})
    fixture.write_text(json.dumps(cases))
    assert "estimate" in cli("check")
    cases[0]["expected"] = {"amount": 0}
    fixture.write_text(json.dumps(cases))
    assert "differs from expected" in cli("check", deny=True)
    address = str(port())
    with sp.Popen([UF, "serve", "--port", address], stderr=sp.DEVNULL) as server:
        try:
            with httpx.Client(
                base_url="http://127.0.0.1:" + address,
                headers={"Authorization": "Bearer " + os.environ["UF_TOKEN"]},
            ) as http:
                for _ in range(60):
                    assert server.poll() is None
                    try:
                        http.get("/docs").raise_for_status()
                        break
                    except httpx.ConnectError:
                        time.sleep(0.1)
                parity(http)
                concurrent_replay(http)
                transitions(http)
                recovery()
                integrations()
        finally:
            server.terminate()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        cli("init", "--platform", "demo")
        os.chdir("demo")
        cli("key")
        rest = "http://127.0.0.1:" + str(port())
        for filename in ["uf.json", "compose.yaml"]:
            p = Path(filename)
            p.write_text(
                p.read_text()
                .replace("http://127.0.0.1:3392", rest)
                .replace("127.0.0.1:3392", rest[7:])
            )
        try:
            compose("up", "-d", "--wait")
            exercise()
        finally:
            compose("down", "-v")
