# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx", "jsonschema", "grpcio", "grpcio-tools", "protobuf"]
# ///
"""One contract per operation, exercised locally, through HTTP and over MCP."""

import json
import os
import shutil
import socket
import subprocess as sp
import tempfile
import threading
import time
import uuid
from urllib.parse import parse_qs, urlparse
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import ClassVar

import httpx
import grpc
from jsonschema import Draft202012Validator

UF = os.environ.get("UF_BIN", str(Path(__file__).resolve().parents[1] / "uf"))
PROJECT = "uf-test-" + uuid.uuid4().hex[:12]
ORDER = {"units": 3, "price": 4}


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def cli(*cmd, body=None, deny=False):
    r = sp.run([UF, *cmd], input=json.dumps(body), capture_output=True, text=True, check=False)
    assert (r.returncode != 0) == deny, (cmd, r.stderr[-500:], r.stdout[-500:])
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


def grpc_protocol(address):
    import sys

    with tempfile.TemporaryDirectory() as generated:
        sp.run(
            [
                sys.executable,
                "-m",
                "grpc_tools.protoc",
                "-I",
                ".uf",
                "--python_out=" + generated,
                ".uf/uf.proto",
            ],
            check=True,
        )
        sys.path.insert(0, generated)
        try:
            import uf_pb2

            metadata = (("authorization", "Bearer " + cli("token")),)
            with grpc.insecure_channel(f"127.0.0.1:{address}") as channel:
                quote = channel.unary_unary(
                    "/uf.v1.Functions/Quote",
                    request_serializer=uf_pb2.QuoteRequest.SerializeToString,
                    response_deserializer=uf_pb2.QuoteResponse.FromString,
                )
                result = quote(
                    uf_pb2.QuoteRequest(
                        submit=uf_pb2.SubmitQuote(
                            input=uf_pb2.QuoteInput(units=3, price=4)
                        )
                    ),
                    metadata=metadata,
                    timeout=5,
                )
                assert result.WhichOneof("outcome") == "completed"
                assert result.completed.amount == 12
                try:
                    quote(
                        uf_pb2.QuoteRequest(
                            submit=uf_pb2.SubmitQuote(
                                input=uf_pb2.QuoteInput(units=3, price=4)
                            )
                        ),
                        timeout=5,
                    )
                    raise AssertionError("gRPC call without a token succeeded")
                except grpc.RpcError as error:
                    assert error.code() == grpc.StatusCode.UNAUTHENTICATED
                estimate = channel.unary_unary(
                    "/uf.v1.Functions/Estimate",
                    request_serializer=uf_pb2.EstimateRequest.SerializeToString,
                    response_deserializer=uf_pb2.EstimateResponse.FromString,
                )
                try:
                    estimate(
                        uf_pb2.EstimateRequest(
                            submit=uf_pb2.SubmitEstimate(
                                input=uf_pb2.EstimateInput(units=3, price=4),
                                idempotency_key="forbidden-" + uuid.uuid4().hex,
                            )
                        ),
                        metadata=(("authorization", "Bearer " + cli("token", "other")),),
                        timeout=5,
                    )
                    raise AssertionError("gRPC call without the operation grant succeeded")
                except grpc.RpcError as error:
                    assert error.code() == grpc.StatusCode.PERMISSION_DENIED
                for units, expected in ((3, "completed"), (0, "invalid_order")):
                    submitted = estimate(
                        uf_pb2.EstimateRequest(
                            submit=uf_pb2.SubmitEstimate(
                                input=uf_pb2.EstimateInput(units=units, price=4),
                                idempotency_key="grpc-" + uuid.uuid4().hex,
                            )
                        ),
                        metadata=metadata,
                        timeout=5,
                    )
                    assert submitted.WhichOneof("outcome") == "pending"
                    run_id = submitted.pending.run_id
                    for _ in range(12):
                        work()
                        outcome = estimate(
                            uf_pb2.EstimateRequest(
                                resume=uf_pb2.ResumeEstimate(run_id=run_id)
                            ),
                            metadata=metadata,
                            timeout=5,
                        )
                        if outcome.WhichOneof("outcome") != "pending":
                            break
                    assert outcome.WhichOneof("outcome") == expected
                    if expected == "completed":
                        assert outcome.completed.amount == 12
                    else:
                        assert outcome.invalid_order.details == "Invalid order"
        finally:
            sys.path.remove(generated)
            for module in ("uf_pb2", "uf_pb2_grpc"):
                sys.modules.pop(module, None)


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


def typed_client():
    path = Path("typed-consumer")
    path.mkdir()
    shutil.copy(".uf/client.ml", path)
    (path / "dune-project").write_text("(lang dune 3.11)")
    (path / "dune").write_text("""(executable (name demo)
    (libraries lwt yojson ppx_deriving_yojson.runtime)
    (preprocess (pps ppx_deriving_yojson)))""")
    (path / "demo.ml").write_text("""
open Client
let q : estimate_input = { units = 3; price = 4 }
let submit ~key ~at ~path body =
  assert (key = "typed-client" && at = None && path = "/estimate");
  assert (body = estimate_input_to_yojson q);
  Lwt.return { status = 202; body = `Null; location = Some "/estimate?run_id=run-1" }
let resume ~path =
  assert (path = "/estimate?run_id=run-1");
  Lwt.return { status = 200; body = `Assoc ["amount",`Int 12]; location = None }
let resume_error ~path =
  assert (path = "/estimate?run_id=run-1");
  Lwt.return { status = 422; body = `Assoc ["error",`Assoc ["code",`String "Invalid_order";
    "details",`String "Invalid order"]]; location = None }
let () =
  assert (estimate_parse {status=409; body=`Assoc ["error",`String "RPC rejected"]; location=None} =
    Ok (Estimate_transport_error (409, `Assoc ["error",`String "RPC rejected"])));
  assert (estimate_parse {status=409; body=`Assoc ["code",`String "approval_declined"]; location=None} =
    Ok Estimate_declined);
  assert (estimate_parse {status=503; body=`Assoc ["error",`String "Server busy"]; location=None} =
    Ok (Estimate_transport_error (503, `Assoc ["error",`String "Server busy"])));
  let run : estimate_run = { run_id = "run-1" } in
  match Lwt.state (estimate ~submit ~resume (Estimate_submit {input=q; key="typed-client"; at=None})) with
  | Lwt.Return (Ok (Estimate_pending (pending, "queued"))) ->
      assert (pending = run);
      assert (Lwt.state (estimate ~submit ~resume (Estimate_resume run)) =
        Lwt.Return (Ok (Estimate_completed { amount = 12 })));
      assert (Lwt.state (estimate ~submit ~resume:resume_error (Estimate_resume run)) =
        Lwt.Return (Ok (Estimate_domain_error (Invalid_order "Invalid order"))))
  | _ -> failwith "typed submission failed"
""")
    sp.run(["opam", "exec", "--", "dune", "exec", "./demo.exe"], cwd=path, check=True)


def typescript_client():
    compiler = os.environ.get("UF_TSC", "tsc")
    Path("ts-check.ts").write_text("""
import {createClient} from './.uf/client';
const client = createClient({baseUrl:'http://localhost:8787',token:'test'});
client.estimate({submit:{units:3,price:4},key:'one'});
client.estimate({resume:'one'});
client.later({submit:{units:3,price:4},key:'one',at:1});
// @ts-expect-error scheduled submission requires at
client.later({submit:{units:3,price:4},key:'one'});
// @ts-expect-error input has an incorrect field type
client.estimate({submit:{units:'three',price:4},key:'one'});
// @ts-expect-error idempotency key required
client.estimate({submit:{units:3,price:4}});
""")
    sp.run([compiler, "--strict", "--target", "ES2022", "--module", "commonjs",
            "--lib", "ES2022,DOM", "--outDir", "ts-build", "ts-check.ts"], check=True)
    script = Path(__file__).with_name("client.mjs")
    sp.run(["node", str(script), str(Path("ts-build/.uf/client.js").resolve())], check=True)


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
    contract = http.get("/openapi.json").json()
    estimate_contract = contract["paths"]["/estimate"]["post"]
    assert estimate_contract["x-result-schema"]["properties"] == {"amount": {"type": "integer"}}
    status_schema = contract["paths"]["/runs/{id}"]["get"]["responses"]["200"]["content"][
        "application/json"
    ]["schema"]
    assert any(
        branch.get("properties", {}).get("result", {}).get("properties")
        == estimate_contract["x-result-schema"].get("properties")
        for branch in status_schema["oneOf"]
        if branch.get("properties", {}).get("operation", {}).get("const") == "estimate"
    )
    ref = local("estimate", "--key", "one")["run_id"]
    receipt = rpc(http, "estimate", ORDER | {"idempotency_key": "one"})["result"]["structuredContent"]
    assert receipt == {"kind": "pending", "operation": "estimate", "run_id": ref, "state": "queued"}
    tools = {tool["name"]: tool for tool in json.loads(Path(".uf/mcp.json").read_text())}
    Draft202012Validator(tools["estimate"]["outputSchema"]).validate(receipt)
    first_status = rpc(http, "estimate", {"run_id": ref})["result"]["structuredContent"]
    assert first_status["run_id"] == ref and first_status["operation"] == "estimate"
    assert json.loads(cli("estimate", *FLAGS, "--key", "one"))["run_id"] == ref
    assert json.loads(cli("run", "estimate", *FLAGS, "--key", "one"))["run_id"] == ref
    retry = http.post("/estimate", json=ORDER, headers={"Idempotency-Key": "one"})
    assert retry.status_code == 202 and not retry.content
    assert parse_qs(urlparse(retry.headers["Location"]).query)["run_id"] == [ref]
    assert (
        rpc(http, "estimate", ORDER | {"idempotency_key": "one"})["result"]["structuredContent"]
        == receipt
    )
    conflict = http.post("/estimate", json=ORDER | {"price": 2}, headers={"Idempotency-Key": "one"})
    assert conflict.status_code == 409 and conflict.json().get("code") != "approval_declined"
    with ThreadPoolExecutor(2) as pool:
        responses = list(pool.map(lambda _: work(), range(2)))
    assert responses.count({}) == 1
    assert http.get("/runs/" + ref).json() == status(ref)
    assert status(ref)["result"] == expected
    Draft202012Validator(status_schema).validate(http.get("/runs/" + ref).json())
    completed = rpc(http, "estimate", {"run_id": ref})["result"]["structuredContent"]
    assert completed == {"kind": "completed", "operation": "estimate", "result": expected}
    Draft202012Validator(tools["estimate"]["outputSchema"]).validate(completed)
    domain_error_ref = local("estimate", "--key", "domain-error", body={"units": 0, "price": 4})[
        "run_id"
    ]
    assert work()["state"] == "rejected"
    domain_status = status(domain_error_ref)
    assert domain_status["domain_error"] == {
        "error": {"code": "Invalid_order", "details": "Invalid order"}
    }
    mcp_status = rpc(http, "estimate", {"run_id": domain_error_ref})["result"]["structuredContent"]
    Draft202012Validator(tools["estimate"]["outputSchema"]).validate(mcp_status)
    assert mcp_status["kind"] == "rejected" and mcp_status["domain_error"] == domain_status["domain_error"]
    assert http.get("/estimate", params={"run_id": domain_error_ref}).status_code == 422
    assert (
        http.get(
            "/runs/" + ref, headers={"Authorization": "Bearer " + cli("token", "other")}
        ).status_code
        == 404
    )
    grpc_protocol(http.base_url.port + 1)
    assert http.post(rest + "/rpc/uf_claim", json={"version": "x"}).status_code in (
        401,
        403,
        404,
    )
    print("Local, HTTP, MCP, gRPC typed resume, privacy, streams, atomic replay, worker race and ownership passed")


def concurrent_replay(http):
    def submit(_):
        reply = http.post("/estimate", json=ORDER, headers={"Idempotency-Key": "race"})
        assert reply.status_code == 202
        return parse_qs(urlparse(reply.headers["Location"]).query)["run_id"][0]

    with ThreadPoolExecutor(8) as pool:
        ids = set(pool.map(submit, range(100)))
    assert len(ids) == 1
    assert sql("select count(*) from uf.runs where request_key='race'") == "1"
    assert work()["run_id"] in ids
    assert work() == {}
    print("100 submissions across eight concurrent callers produced one run")


def transitions(http):
    status_schema = http.get("/openapi.json").json()["paths"]["/runs/{id}"]["get"][
        "responses"
    ]["200"]["content"]["application/json"]["schema"]
    status_tool_schema = next(
        tool["outputSchema"]
        for tool in json.loads(Path(".uf/mcp.json").read_text())
        if tool["name"] == "review"
    )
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
    assert work() == {}
    denied_http = http.get("/review", params={"run_id": denied})
    assert denied_http.status_code == 409 and denied_http.json()["code"] == "approval_declined"
    denied_status = status(denied)
    assert denied_status["state"] == "rejected" and denied_status["domain_error"] is None
    Draft202012Validator(status_schema).validate(denied_status)
    denied_mcp = rpc(http, "review", {"run_id": denied})["result"]["structuredContent"]
    Draft202012Validator(status_tool_schema).validate(denied_mcp)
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
    failed_http = http.get("/review", params={"run_id": revoked})
    assert failed_http.status_code == 503 and failed_http.json()["code"] == "run_failed"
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


def upgrades():
    """Retain the old executable to drain its build; new code cannot claim it."""
    source = Path("functions.ml")
    before = source.read_text()
    old_server = Path("old-server").resolve()
    shutil.copy2(".uf/server", old_server)
    workflow = local("review", "--key", "workflow-upgrade")["run_id"]
    cli("approve", workflow)
    assert work()["state"] == "queued" and status(workflow)["step"] == 1
    ref = local("estimate", "--key", "before-upgrade")["run_id"]
    source.write_text(before + "\n(* Version B: a new deployment. *)\n")
    cli("build")
    assert work() == {}  # B cannot claim A's queued run.
    assert status(ref)["state"] == "queued"
    assert "409" in cli("call", "estimate", "--key", "before-upgrade", body=ORDER, deny=True)
    secret = Path(".env").read_text().strip().split("=", 1)[1]
    old_env = dict(os.environ, UF_SECRET=secret)
    finished = {json.loads(sp.check_output([str(old_server), "worker", "once"], env=old_env, text=True))["run_id"]
                for _ in range(2)}
    assert finished == {ref, workflow}
    assert status(ref)["result"] == status(workflow)["result"] == {"amount": 12}
    address = str(port())
    assert "OK PostgREST" in cli("doctor", "--port", address, "--postgrest", rest)
    with sp.Popen([UF, "serve", "--port", address], stderr=sp.DEVNULL) as server:
        try:
            with httpx.Client(base_url="http://127.0.0.1:" + address,
                             headers={"Authorization": "Bearer " + os.environ["UF_TOKEN"]}) as http:
                for _ in range(100):
                    assert server.poll() is None
                    try:
                        response = http.get("/estimate", params={"run_id": ref})
                        break
                    except httpx.ConnectError:
                        time.sleep(.05)
                assert response.status_code == 200 and response.json() == {"amount": 12}
        finally:
            server.terminate()
    # Rename the output field: a C caller must not receive A's incompatible shape.
    source.write_text(before.replace("amount", "subtotal"))
    cli("build")
    with sp.Popen([UF, "serve", "--port", address], stderr=sp.DEVNULL) as server:
        try:
            with httpx.Client(base_url="http://127.0.0.1:" + address,
                             headers={"Authorization": "Bearer " + os.environ["UF_TOKEN"]}) as http:
                for _ in range(100):
                    assert server.poll() is None
                    try:
                        response = http.get("/estimate", params={"run_id": ref})
                        break
                    except httpx.ConnectError:
                        time.sleep(.05)
                assert response.status_code == 502
                assert http.get("/runs/" + ref).json()["result"] == {"amount": 12}
        finally:
            server.terminate()
    print("Upgrade: old worker drains pinned build, compatible resume works, incompatible output is rejected")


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
    typed_client()
    typescript_client()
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
    assert "OK PostgREST" in cli("doctor", "--port", address, "--postgrest", rest)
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
                sp.run(["node", str(Path(__file__).with_name("client.mjs")),
                        str(Path("ts-build/.uf/client.js").resolve()), str(http.base_url)],
                       env={**os.environ, "UF_BIN": UF}, check=True)
                integrations()
        finally:
            server.terminate()
    upgrades()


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
        except Exception:
            print(compose("logs", "--no-color", "--tail", "100"), flush=True)
            raise
        finally:
            compose("down", "-v")
