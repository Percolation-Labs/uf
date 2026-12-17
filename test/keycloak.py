"""Issue a real service access token in a disposable Keycloak realm and use three adapters."""

import json
import os
import secrets
import socket
import subprocess as sp
import tempfile
import time
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

UF = str(Path(__file__).resolve().parents[1] / "uf")


def port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait(url):
    for _ in range(150):
        try:
            with urlopen(url, timeout=2) as response:
                return response.read()
        except (OSError, URLError, TimeoutError, ConnectionError):
            time.sleep(0.4)
    raise RuntimeError("Timed out " + url)


def realm(secret):
    mapper = {
        "name": "uf-audience",
        "protocol": "openid-connect",
        "protocolMapper": "oidc-audience-mapper",
        "config": {"included.custom.audience": "uf-orders", "access.token.claim": "true"},
    }
    return {
        "realm": "uf",
        "enabled": True,
        "clientScopes": [
            {
                "name": "quote:read",
                "protocol": "openid-connect",
                "attributes": {"include.in.token.scope": "true"},
            }
        ],
        "clients": [
            {
                "clientId": "test",
                "secret": secret,
                "enabled": True,
                "serviceAccountsEnabled": True,
                "protocol": "openid-connect",
                "protocolMappers": [mapper],
                "optionalClientScopes": ["quote:read"],
            }
        ],
    }


def exercise(issuer, secret):
    def token(scope):
        data = urlencode(
            dict(
                client_id="test",
                client_secret=secret,
                grant_type="client_credentials",
                **({"scope": scope} if scope else {}),
            )
        ).encode()
        with urlopen(issuer + "/protocol/openid-connect/token", data=data) as r:
            return json.load(r)["access_token"]

    local = sp.check_output([UF, "token"], text=True).strip()
    Path("uf.json").write_text(json.dumps({"auth": {"issuer": issuer, "audience": "uf-orders"}}))
    sp.run([UF, "build"], check=True)
    access = token("quote:read")
    env = dict(os.environ, UF_TOKEN=access)
    body = {"total": 100, "people": 3}
    expected = {"each": 33, "remainder": 1}
    assert (
        json.loads(sp.check_output([UF, "run", "split", "--total", "100", "--people", "3"], env=env))
        == expected
    )
    address = str(port())
    base = "http://127.0.0.1:" + address
    with sp.Popen([UF, "serve", "--port", address], stderr=sp.DEVNULL) as proc:
        try:
            wait(base + "/docs")

            def post(path, args, bearer):
                req = Request(
                    base + path,
                    json.dumps(args).encode(),
                    {"Authorization": "Bearer " + bearer, "Content-Type": "application/json"},
                )
                with urlopen(req) as r:
                    return json.load(r)

            assert post("/split", body, access) == expected
            rpc = {
                "jsonrpc": "2.0",
                "method": "tools/call",
                "id": 1,
                "params": {"name": "split", "arguments": body},
            }
            assert post("/mcp", rpc, access)["result"]["structuredContent"] == expected
            for bad, status in [(local, 401), (token(""), 403), (access[:-6] + "badbad", 401)]:
                try:
                    post("/split", body, bad)
                    raise AssertionError("unexpected grant")
                except HTTPError as e:
                    assert e.code == status, e.code
        finally:
            proc.terminate()
    print(
        "Keycloak access, CLI, HTTP, MCP, wrong signature, missing scope and local fallback checks passed"
    )


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        secret = secrets.token_hex(24)
        file = Path("uf-realm.json").resolve()
        file.write_text(json.dumps(realm(secret)))
        http = port()
        issuer = f"http://127.0.0.1:{http}/realms/uf"
        cid = sp.check_output(
            [
                "docker",
                "run",
                "--rm",
                "-d",
                "-p",
                f"127.0.0.1:{http}:8080",
                "-v",
                str(file) + ":/opt/keycloak/data/import/uf-realm.json:ro",
                "quay.io/keycloak/keycloak:26.4.7",
                "start-dev",
                "--import-realm",
            ],
            text=True,
        ).strip()
        try:
            sp.run([UF, "init", "demo"], check=True)
            os.chdir("demo")
            sp.run([UF, "build"], check=True)
            wait(issuer + "/.well-known/openid-configuration")
            exercise(issuer, secret)
        finally:
            sp.run(["docker", "rm", "-f", cid], check=True, stdout=sp.DEVNULL)
