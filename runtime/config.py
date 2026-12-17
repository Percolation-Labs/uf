"""Validate the project's identity boundary before compiling it into the service."""

import json
import os
import re
from pathlib import Path
from urllib.parse import urlsplit


def identity(config):
    if set(config) - {"auth", "postgrest", "durable", "mount"}:
        raise SystemExit("Unknown uf.json setting")
    if "auth" not in config:
        return "None"
    auth = config["auth"]
    if not isinstance(auth, dict) or set(auth) - {"issuer", "audience", "scope_claim"}:
        raise SystemExit("Expected auth with issuer, audience and optional scope_claim")
    issuer, audience, scope = auth["issuer"], auth["audience"], auth.get("scope_claim", "scope")
    if not all(isinstance(x, str) and re.fullmatch(r"[!-~]+", x) for x in [issuer, audience, scope]):
        raise SystemExit("Invalid OIDC configuration")
    url = urlsplit(issuer)
    if (
        not url.hostname
        or url.username is not None
        or url.query
        or url.fragment
        or issuer.endswith("/")
        or "\\" in issuer
        or not (url.scheme == "https" or url.scheme == "http" and url.hostname == "127.0.0.1")
    ):
        raise SystemExit(
            "Expected an HTTPS issuer without trailing slash or a loopback development URL"
        )
    if config.get("durable"):
        raise SystemExit("The demo durable queue requires local authentication")
    return "Some (" + ",".join(map(json.dumps, [issuer, audience, scope])) + ")"


def project():
    return json.loads(Path("uf.json").read_text()) if Path("uf.json").exists() else {}


def credentials(out, key):
    config = project()
    identity(config)
    marker = out / "auth.json"
    previous = json.loads(marker.read_text()) if marker.exists() else None
    if previous != config.get("auth"):
        raise SystemExit("Authentication changed. Run uf build before serving or calling.")
    if previous is None:
        os.environ["UF_SECRET"] = key()
    else:
        os.environ.pop("UF_SECRET", None)
