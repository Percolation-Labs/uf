# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx","pyjwt[crypto]>=2.10"]
# ///
"""Local issuer fixture for rotation and access token validation boundaries."""

import json
import os
import socket
import subprocess as sp
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import httpx
import jwt
from cryptography.hazmat.primitives.asymmetric import rsa

UF = str(Path(__file__).resolve().parents[1] / "uf")


class Issuer(BaseHTTPRequestHandler):
    keys = ()
    discovery_issuer = None
    jwks_uri = None

    def do_GET(self):
        assert self.headers.get("Authorization") is None
        if self.path == "/realm/.well-known/openid-configuration":
            body = {
                "issuer": self.discovery_issuer or issuer,
                "jwks_uri": self.jwks_uri or issuer + "/keys",
            }
        else:
            assert self.path == "/realm/keys"
            body = {"keys": self.keys}
        self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())


def rotate(kid):
    private = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    pub = json.loads(jwt.algorithms.RSAAlgorithm.to_jwk(private.public_key()))
    Issuer.keys = (pub | {"kid": kid, "use": "sig"},)

    def sign(typ="at+jwt", **updates):
        claims = {
            "iss": issuer,
            "aud": ["api", "other"],
            "sub": "sam",
            "exp": int(time.time()) + 120,
            "grants": ["quote:read"],
        }
        return jwt.encode(
            claims | updates, private, algorithm="RS256", headers={"kid": kid, "typ": typ}
        )

    return sign


def exercise():
    realm = {"auth": {"issuer": issuer, "audience": "api", "scope_claim": "grants"}}
    path = Path("uf.json")
    path.write_text(json.dumps(realm))
    sp.run([UF, "build"], check=True)
    assert not Path(".env").exists()
    sign = rotate("first")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = str(sock.getsockname()[1])
    with (
        sp.Popen([UF, "serve", "--port", port], stderr=sp.DEVNULL) as child,
        httpx.Client(base_url="http://127.0.0.1:" + port) as http,
    ):
        try:
            for _ in range(80):
                assert child.poll() is None
                try:
                    http.get("/docs").raise_for_status()
                    break
                except httpx.ConnectError:
                    time.sleep(0.1)

            def code(token):
                return http.post(
                    "/split",
                    json={"total": 10, "people": 3},
                    headers={"Authorization": "Bearer " + token},
                ).status_code

            assert code(sign()) == 200
            for update in [
                {"aud": "wrong"},
                {"iss": issuer + "/other"},
                {"exp": 1},
                {"nbf": int(time.time()) + 90},
                {"sub": ""},
                {"typ": "JWT"},
            ]:
                assert code(sign(**update)) == 401, update
            assert code(sign(grants=["read"])) == 403
            assert code(sign(grants="quote:read")) == 200
            new = rotate("second")
            time.sleep(2.1)
            assert code(new()) == 200
            assert code(sign()) == 401
            assert not Path(".env").exists()
            for key, value in [
                ("discovery_issuer", "https://example.invalid"),
                ("jwks_uri", "http://127.0.0.1:1/keys"),
            ]:
                setattr(Issuer, key, value)
                result = sp.run(
                    [UF, "run", "split", "--total", "1", "--people", "1"],
                    env=dict(os.environ, UF_TOKEN=new()),
                    capture_output=True,
                    check=False,
                )
                assert result.returncode != 0 and b"401" in result.stderr
                setattr(Issuer, key, None)
        finally:
            child.terminate()
    path.unlink()
    assert sp.run([UF, "serve"], capture_output=True, timeout=3, check=False).returncode != 0
    print(
        "OIDC rotation, issuer, audience, scopes, expiry, nbf, subject, token type and config drift passed"
    )


if __name__ == "__main__":
    with (
        tempfile.TemporaryDirectory() as tmp,
        ThreadingHTTPServer(("127.0.0.1", 0), Issuer) as provider,
    ):
        issuer = f"http://127.0.0.1:{provider.server_port}/realm"
        threading.Thread(target=provider.serve_forever, daemon=True).start()
        os.chdir(tmp)
        sp.run([UF, "init", "demo"], check=True)
        os.chdir("demo")
        try:
            exercise()
        finally:
            provider.shutdown()
