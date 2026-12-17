# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx","jsonschema"]
# ///
"""Exercise the orders contract, generated client, development loop and catalog comparison."""

import json
import os
import shutil
import socket
import subprocess as sp
import tempfile
import time
from pathlib import Path

import httpx
from jsonschema import Draft202012Validator

UF = str(Path(__file__).resolve().parents[1] / "uf")


def run(*args):
    return sp.check_output([UF, *args], text=True).strip()


def check_client():
    path = Path("consumer")
    path.mkdir()
    shutil.copy(".uf/client.ml", path)
    (path / "dune-project").write_text("(lang dune 3.11)")
    (path / "dune").write_text("""(executable (name demo)
    (libraries lwt yojson ppx_deriving_yojson.runtime)
    (preprocess (pps ppx_deriving_yojson)))""")
    (path / "demo.ml").write_text("""
open Client
let () =
  let q : preview_input = {customer="Sam";delivery={city="Bath";postcode="BA1"};
    items=[{sku="tea";quantity=11}];priority=Urgent;notes=None} in
  let post path body =
    assert (path="/preview");
    assert (Yojson.Safe.Util.member "priority" body = `String "Urgent");
    assert (not (List.mem_assoc "notes" (Yojson.Safe.Util.to_assoc body)));
    Lwt.return (422, `Assoc ["error",`Assoc ["code",`String "Insufficient_stock";"details",`String "tea"]])
  in
  assert(Lwt.state (preview ~post q) = Lwt.Return (Error (`Domain (Insufficient_stock "tea"))));
  assert(preview_decode 422 (`Assoc ["error",`Assoc ["code",`String "Empty_order"]]) = Error (`Domain Empty_order))
""")
    sp.run(["opam", "exec", "--", "dune", "exec", "./demo.exe"], cwd=path, check=True)


def eventually(client, summary, child):
    for _ in range(500):
        assert child.poll() is None
        try:
            doc = client.get("/openapi.json").raise_for_status().json()
            if summary in doc["paths"]["/preview"]["post"]["summary"]:
                return doc
        except httpx.HTTPError:
            pass
        time.sleep(0.1)
    raise AssertionError("No reload")


def exercise():
    os.environ["UF_TOKEN"] = run("token")
    assert run("check").count("passed") == 4
    check_client()
    sample = json.loads(Path("requests.json").read_text())["preview"]
    flags = ["--" + k + "=" + (v if isinstance(v, str) else json.dumps(v)) for k, v in sample.items()]
    assert json.loads(run("run", "preview", *flags))["units"] == 3
    catalog = Path(".uf/functions.json")
    saved = Path("before.json")
    shutil.copy(catalog, saved)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = str(sock.getsockname()[1])
    with (
        sp.Popen([UF, "dev", "--port", port], stderr=sp.DEVNULL) as proc,
        httpx.Client(
            base_url="http://127.0.0.1:" + port,
            headers={"Authorization": "Bearer " + os.environ["UF_TOKEN"]},
        ) as client,
    ):
        try:
            doc = eventually(client, "Preview an order", proc)
            op = doc["paths"]["/preview"]["post"]
            for diff in [
                {"priority": "Other"},
                {"delivery": {"city": "Bath"}},
                {"items": [{"quantity": "1", "sku": "a"}]},
                {"notes": None},
            ]:
                res = client.post("/preview", json=sample | diff)
                assert res.status_code == 422 and isinstance(res.json()["error"], str)
            for case in json.loads(Path("checks.json").read_text()):
                res = client.post("/preview", json=case["input"])
                schema = op["responses"][str(res.status_code)]["content"]["application/json"]["schema"]
                Draft202012Validator(schema).validate(res.json())
            source = Path("functions.ml")
            source.write_text(source.read_text().replace("Preview an order", "Inspect an order"))
            eventually(client, "Inspect an order", proc)
            run("diff", str(saved))
        finally:
            proc.terminate()
    old = json.loads(saved.read_text())
    old[0]["input"]["properties"]["delivery"]["required"].remove("city")
    saved.write_text(json.dumps(old))
    result = sp.run([UF, "diff", saved], text=True, capture_output=True, check=False)
    assert result.returncode == 1 and "delivery.city now required" in result.stdout
    print(
        "Nested records, options, enums, arrays, typed errors, generated OCaml client, reload and diff passed"
    )


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        run("init", "--orders", "demo")
        os.chdir("demo")
        run("build")
        exercise()
