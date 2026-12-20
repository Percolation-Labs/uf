# /// script
# dependencies = ["httpx", "jsonschema", "grpcio-tools"]
# ///
"""Protocol policies, signed scopes, live grants and anonymous discovery compose."""
import contextlib
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
import time

import grpc
import httpx
import execution as fixture

ROOT = Path(__file__).resolve().parents[1]
UF = fixture.UF
BODY = {"units": 3, "price": 4}


def token(subject="sam", scopes="read audit:read"):
    return fixture.cli("token", subject, "--scopes", scopes)


def expect_grpc_error(call, code):
    try:
        call()
    except grpc.RpcError as error:
        assert error.code() == code, error
    else:
        raise AssertionError("gRPC call unexpectedly succeeded")


@contextlib.contextmanager
def server():
    port = fixture.port()
    with sp.Popen([UF, "serve", "--port", str(port)], stderr=sp.DEVNULL) as proc:
        try:
            with httpx.Client(base_url=f"http://127.0.0.1:{port}", timeout=10) as http:
                for _ in range(100):
                    assert proc.poll() is None
                    try:
                        if http.get("/docs").status_code == 200:
                            break
                    except httpx.ConnectError:
                        pass
                    time.sleep(.05)
                with grpc.insecure_channel(f"127.0.0.1:{port + 1}") as channel:
                    grpc.channel_ready_future(channel).result(timeout=5)
                    yield http, channel
        finally:
            proc.terminate()


def exercise(anonymous):
    import uf_pb2 as pb
    import discovery_pb2 as discovery

    expected = {p: {e["name"] for e in catalog if p in e["protocols"]}
                for p in ("http", "mcp", "grpc")}
    with server() as (http, channel):
        def headers(jwt):
            return {} if jwt is None else {"Authorization": "Bearer " + jwt}

        def metadata(jwt):
            return tuple((k.lower(), v) for k, v in headers(jwt).items())

        def mcp(method, params=None, jwt=None):
            return http.post("/mcp", headers=headers(jwt), json={
                "jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}})

        listing = channel.unary_unary("/uf.discovery.v1.Discovery/List",
            request_serializer=discovery.ListRequest.SerializeToString,
            response_deserializer=discovery.ListResponse.FromString)

        for jwt, excluded in [(token(), set()), (token(scopes="read"), {"audit"}),
                              (token("visitor"), {e["name"] for e in catalog})]:
            paths = http.get("/openapi.json", headers=headers(jwt)).raise_for_status().json()["paths"]
            assert {p[1:] for p in paths if p != "/runs/{id}"} == expected["http"] - excluded
            tools = mcp("tools/list", jwt=jwt).raise_for_status().json()["result"]["tools"]
            assert {t["name"] for t in tools} == expected["mcp"] - excluded
            functions = listing(discovery.ListRequest(), metadata=metadata(jwt), timeout=5).functions
            assert {f.name for f in functions} == expected["grpc"] - excluded

        for protocol in expected:
            enabled = protocol in anonymous
            if protocol == "http":
                r = http.get("/openapi.json")
                assert r.status_code == (200 if enabled else 401)
                if enabled:
                    assert {p[1:] for p in r.json()["paths"] if p != "/runs/{id}"} == expected[protocol]
            elif protocol == "mcp":
                r = mcp("tools/list")
                assert r.status_code == (200 if enabled else 401)
                if enabled:
                    assert {t["name"] for t in r.json()["result"]["tools"]} == expected[protocol]
                    assert "result" in mcp("initialize", {"protocolVersion": "2024-11-05",
                        "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}).json()
            elif enabled:
                assert {f.name for f in listing(discovery.ListRequest(), timeout=5).functions} == expected[protocol]
            else:
                expect_grpc_error(lambda: listing(discovery.ListRequest(), timeout=5), grpc.StatusCode.UNAUTHENTICATED)

        # Invalid credentials never fall back to the anonymous catalogue.
        assert http.get("/openapi.json", headers=headers("invalid")).status_code == 401
        assert mcp("tools/list", jwt="invalid").status_code == 401
        expect_grpc_error(lambda: listing(discovery.ListRequest(), metadata=metadata("invalid"), timeout=5), grpc.StatusCode.UNAUTHENTICATED)

        expect_grpc_error(lambda: channel.unary_unary("/other.Service/Quote")(b"", metadata=metadata(token()), timeout=5), grpc.StatusCode.UNIMPLEMENTED)
        full = token()
        for entry in catalog:
            name = entry["name"]
            durable = entry["execution"] == "durable"
            key = {"Idempotency-Key": "visibility-" + name}
            r = http.post("/" + name, headers=headers(full) | key, json=BODY)
            assert r.status_code == ((202 if durable else 200) if name in expected["http"] else 403), (name, r.text)
            response = mcp("tools/call", {"name": name, "arguments": BODY | (
                {"idempotency_key": "visibility-" + name} if durable else {})}, full).json()
            assert ("error" not in response and not response.get("result", {}).get("isError", False)) == (name in expected["mcp"]), response
            if name not in expected["grpc"]:
                expect_grpc_error(lambda: channel.unary_unary("/uf.v1.Functions/" + name.capitalize())(b"", metadata=metadata(full), timeout=5), grpc.StatusCode.UNIMPLEMENTED)
                continue
            request_type = getattr(pb, name.capitalize() + "Request")
            response_type = getattr(pb, name.capitalize() + "Response")
            call = channel.unary_unary("/uf.v1.Functions/" + name.capitalize(),
                request_serializer=request_type.SerializeToString, response_deserializer=response_type.FromString)
            request = request_type()
            request.submit.input.units = 3
            request.submit.input.price = 4
            if durable:
                request.submit.idempotency_key = "visibility-" + name
            response = call(request, metadata=metadata(full), timeout=5)
            assert response.WhichOneof("outcome") == ("pending" if durable else "completed")

        # Knowing a name or run ID is insufficient, including for resume/status.
        for name in ["rest_job", "mcp_job", "grpc_job"]:
            run = fixture.local(name, "--key", "visibility-" + name)
            run_id = run["run_id"]
            for jwt in [None, token("visitor")]:
                assert http.get(f"/{name}?run_id={run_id}", headers=headers(jwt)).status_code in (401, 403, 404)
                assert http.get(f"/runs/{run_id}", headers=headers(jwt)).status_code in (401, 403, 404)
                r = mcp("tools/call", {"name": name, "arguments": {"run_id": run_id}}, jwt)
                assert r.status_code == 401 or "error" in r.json() or r.json()["result"].get("isError")
            r = http.get(f"/{name}?run_id={run_id}", headers=headers(full))
            assert r.status_code == (202 if name in expected["http"] else 404)
            r = http.get(f"/runs/{run_id}", headers=headers(full))
            assert r.status_code == (200 if name in expected["http"] else 403)
            r = mcp("tools/call", {"name": name, "arguments": {"run_id": run_id}}, full).json()
            assert ("error" not in r and not r.get("result", {}).get("isError", False)) == (name in expected["mcp"])
            if name in expected["grpc"]:
                request_type = getattr(pb, name.capitalize() + "Request")
                response_type = getattr(pb, name.capitalize() + "Response")
                resume = request_type()
                resume.resume.run_id = run_id
                call = channel.unary_unary("/uf.v1.Functions/" + name.capitalize(),
                    request_serializer=request_type.SerializeToString, response_deserializer=response_type.FromString)
                assert call(resume, metadata=metadata(full), timeout=5).WhichOneof("outcome") == "pending"
                expect_grpc_error(lambda: call(resume, metadata=metadata(token("visitor")), timeout=5), grpc.StatusCode.PERMISSION_DENIED)
                expect_grpc_error(lambda: call(resume, timeout=5), grpc.StatusCode.UNAUTHENTICATED)

        assert http.post("/quote", json=BODY).status_code == 401
        assert mcp("tools/call", {"name": "quote", "arguments": BODY}).status_code == 401
        expect_grpc_error(lambda: channel.unary_unary("/uf.v1.Functions/Quote")(b"", timeout=5), grpc.StatusCode.UNAUTHENTICATED)
        assert http.post("/audit", headers=headers(token(scopes="read")), json=BODY).status_code == 403
        r = mcp("tools/call", {"name": "audit", "arguments": BODY}, token(scopes="read")).json()
        assert "error" in r or r["result"].get("isError")

        fixture.sql("delete from uf.grants where subject='sam' and fn='quote'")
        assert "quote" not in {t["name"] for t in mcp("tools/list", jwt=full).json()["result"]["tools"]}
        assert http.post("/quote", headers=headers(full), json=BODY).status_code == 403
        r = mcp("tools/call", {"name": "quote", "arguments": BODY}, full).json()
        assert "error" in r or r["result"].get("isError")
        expect_grpc_error(lambda: channel.unary_unary("/uf.v1.Functions/Quote")(b"", metadata=metadata(full), timeout=5), grpc.StatusCode.PERMISSION_DENIED)
        if "mcp" in anonymous:
            assert "quote" in {t["name"] for t in mcp("tools/list").json()["result"]["tools"]}
        fixture.sql("insert into uf.grants values ('sam','quote','read')")
    print("Visibility and anonymous discovery passed:", anonymous, flush=True)


with tempfile.TemporaryDirectory() as tmp:
    os.chdir(tmp)
    fixture.cli("init", "--platform", "demo")
    os.chdir("demo")
    fixture.cli("key")
    rest = "http://127.0.0.1:" + str(fixture.port())
    for name in ["uf.json", "compose.yaml"]:
        p = Path(name)
        p.write_text(p.read_text().replace("127.0.0.1:3392", rest[7:]))
    for name in ["functions.ml", "policies.ml", "checks.json"]:
        shutil.copy(ROOT / "examples/profiles" / name, name)
    with Path("functions.ml").open("a") as f:
        for name, protocols, durable in [("mcp_only", "Mcp", False), ("grpc_only", "Grpc", False),
                ("local_only", "", False), ("rest_job", "Http", True),
                ("mcp_job", "Mcp", True), ("grpc_job", "Grpc", True)]:
            f.write(f'\nlet%universal {name} : order -> (total, string) result = calculate\n'
                f'[@@description "Visibility test {name}."]\n[@@policy Policy.protocols [{protocols}]]\n'
                + ('[@@execution Durable]\n' if durable else ''))
    try:
        fixture.compose("up", "-d", "--wait")
        fixture.cli("build")
        catalog = json.loads(Path(".uf/functions.json").read_text())
        expected_profiles = {"quote": ["http", "mcp", "grpc"], "audit": ["http", "mcp", "grpc"],
            "reconcile": ["http", "grpc"], "report": ["http"], "mcp_only": ["mcp"],
            "grpc_only": ["grpc"], "local_only": [], "rest_job": ["http"], "mcp_job": ["mcp"], "grpc_job": ["grpc"]}
        assert {e["name"]: e["protocols"] for e in catalog} == expected_profiles
        fixture.sql("delete from uf.grants")
        for e in catalog:
            fixture.sql(f"insert into uf.grants values ('sam','{e['name']}','{e['scope']}')")
        os.environ["UF_TOKEN"] = token()
        cases = json.loads(Path("checks.json").read_text())
        cases += [{"operation": e["name"], "input": BODY, **(
            {"key": "check-" + e["name"]} if e["execution"] == "durable" else {"expected": {"amount": 12}})}
            for e in catalog if e["name"] not in {c["operation"] for c in cases}]
        Path("checks.json").write_text(json.dumps(cases))
        fixture.cli("check")
        for file in [".uf/client.ml", ".uf/client.ts"]:
            assert "mcp_only" not in Path(file).read_text()
            assert "grpc_only" not in Path(file).read_text()
            assert "local_only" not in Path(file).read_text()
        sp.run([sys.executable, "-m", "grpc_tools.protoc", "-I.uf", "--python_out=.",
                ".uf/uf.proto", ".uf/discovery.proto"], check=True)
        sys.path.insert(0, str(Path.cwd()))
        for anonymous in [[], ["http"], ["mcp"], ["grpc"], ["http", "mcp", "grpc"]]:
            config = json.loads(Path("uf.json").read_text())
            config["anonymous_discovery"] = anonymous
            Path("uf.json").write_text(json.dumps(config))
            if anonymous:
                assert "Anonymous discovery changed" in fixture.cli("call", "quote", body=BODY, deny=True)
            fixture.cli("build")
            exercise(anonymous)
        for bad in [True, ["unknown"], [1]]:
            config["anonymous_discovery"] = bad
            Path("uf.json").write_text(json.dumps(config))
            assert "anonymous_discovery expects" in fixture.cli("build", deny=True)
        print("Discovery configuration validation and rebuild guard passed", flush=True)
        config["anonymous_discovery"] = []
        Path("uf.json").write_text(json.dumps(config))
        policies = Path("policies.ml")
        original = policies.read_text()
        for protocols in ["Http", "Mcp", "Grpc", ""]:
            policies.write_text(original.replace(
                'Policy.security (Security.require [ "read" ])',
                'Policy.combine (Policy.security (Security.require [ "read" ])) '
                f'(Policy.protocols [{protocols}])'))
            fixture.cli("build")
            entries = json.loads(Path(".uf/functions.json").read_text())
            assert all(set(e["protocols"]) <= ({protocols.lower()} if protocols else set()) for e in entries)
            for case in cases:
                if "key" in case:
                    case["key"] = "check-" + protocols + "-" + case["operation"]
            Path("checks.json").write_text(json.dumps(cases))
            fixture.cli("check")
        print("Single-protocol and local-only project defaults build and check", flush=True)
    finally:
        fixture.compose("down", "-v")
