# /// script
# requires-python = ">=3.11"
# dependencies = ["mcp==1.30.0"]
# ///
"""Run from a local uf checkout, optionally against the seeded bank example."""

import asyncio
import json
import os
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path

import httpx
from mcp import ClientSession, McpError
from mcp.client.streamable_http import streamable_http_client

ROOT = Path(__file__).resolve().parents[1]
UF = os.getenv("UF_BIN", str(ROOT / "uf"))
BASE = "http://127.0.0.1:8792"


def run(*args):
    return sp.check_output([UF, *args], text=True).strip()


def header(*args):
    return {"Authorization": "Bearer " + run("token", *args)}


def sql(query):
    sp.run(
        [
            "docker",
            "compose",
            "-p",
            "uf-bank",
            "exec",
            "-T",
            "db",
            "psql",
            "-v",
            "ON_ERROR_STOP=1",
            "-U",
            "postgres",
            "-c",
            query,
        ],
        check=True,
    )


BANK = {
    "double": ({"amount": 4}, {"doubled": 8}),
    "get_account": ({"account_id": 1}, {"owner": "sam", "balance": 100, "currency": "GBP"}),
    "format_money": ({"minor_units": -7, "currency": "gbp"}, {"formatted": "GBP -0.07"}),
    "savings_timeline": (
        {"target": 1000, "saved": 225, "monthly": 100},
        {"remaining": 775, "months": 8},
    ),
    "preview_debit": (
        {"account_id": 1, "amount": 120},
        {"outcome": "shortfall", "projected_balance": -20},
    ),
}


async def boundaries(http):
    for name, body in [
        ("savings_timeline", {"target": 1, "saved": 0, "monthly": 0}),
        ("format_money", {"minor_units": 100, "currency": "XXX"}),
        ("preview_debit", {"account_id": 1, "amount": 0}),
    ]:
        assert (await http.post(BASE + "/" + name, json=body)).status_code == 422
    preview = BASE + "/preview_debit"
    assert (await http.post(preview, json={"account_id": 1, "amount": 100})).json() == {
        "outcome": "covered",
        "projected_balance": 0,
    }
    assert (await http.post(preview, json={"account_id": 99, "amount": 1})).status_code == 404
    assert (await http.post(BASE + "/get_account", json={"account_id": 1})).json()["balance"] == 100
    limited = header("sam", "--scopes", "accounts:read")
    for base in (BASE, "http://127.0.0.1:3391/rpc"):
        assert (
            await http.post(
                base + "/preview_debit", headers=limited, json={"account_id": 1, "amount": 1}
            )
        ).status_code == 403


async def check(bank):
    cases = BANK if bank else {"split": ({"total": 100, "people": 3}, {"each": 33, "remainder": 1})}
    expected = set(cases)
    headers = header()
    async with httpx.AsyncClient() as anon:
        assert (await anon.get(BASE + "/openapi.json")).status_code == 401
        assert (await anon.get(BASE + "/openapi.json", headers=header("--scopes", ""))).json()[
            "paths"
        ] == {}
    assert {t["name"] for t in json.loads(Path(".uf/mcp.json").read_text())} == expected
    async with (
        httpx.AsyncClient(headers=headers) as http,
        streamable_http_client(BASE + "/mcp", http_client=http) as (read, write, _),
        ClientSession(read, write) as session,
    ):
        await session.initialize()
        assert {t.name for t in (await session.list_tools()).tools} == expected
        for name, (args, want) in cases.items():
            result = await session.call_tool(name, args)
            response = await http.post(BASE + "/" + name, json=args)
            assert response.status_code == 200 and response.json() == result.structuredContent == want
            assert (await http.post(BASE + "/" + name, json={})).status_code == 422
        if bank:
            await boundaries(http)
            await revoke(http, session)
        else:
            assert (await http.post(BASE + "/split", json={"total": 1, "people": 0})).status_code == 422


async def revoke(http, session):
    sql("delete from uf.grants where subject='sam' and fn='get_account'")
    try:
        assert {t.name for t in (await session.list_tools()).tools} == set(BANK) - {"get_account"}
        for base in [BASE, "http://127.0.0.1:3391/rpc"]:
            assert (await http.post(base + "/get_account", json={"account_id": 1})).status_code == 403
        try:
            assert (await session.call_tool("get_account", {"account_id": 1})).isError
        except McpError:
            pass
    finally:
        sql("insert into uf.grants values ('sam','get_account','accounts:read')")
    assert (await http.post(BASE + "/get_account", json={"account_id": 1})).status_code == 200


def check_contracts():
    def load(name):
        return json.loads(Path(f".uf/{name}.json").read_text())

    catalog = load("functions")
    paths = load("openapi")["paths"]
    tools = {t["name"]: t for t in load("mcp")}
    assert set(tools) == {f["name"] for f in catalog}
    assert set(paths) == {"/" + name for name in tools}
    for f in catalog:
        name = f["name"]
        post, tool = paths["/" + name]["post"], tools[name]
        assert (
            post["x-source"]
            == f["source"]
            == ("PostgreSQL" if name in {"get_account", "preview_debit"} else "OCaml")
        )
        assert f["operation_id"] == name
        assert post["tags"] == [f["group"]]
        if name in BANK:
            assert f["group"] == ("Accounts" if name in {"get_account", "format_money"} else "Planning")
            assert post["requestBody"]["content"]["application/json"]["example"] == BANK[name][0]
        assert post["summary"] == tool["description"] == f["description"]
        assert post["operationId"] == name and post["x-scope"] == f["scope"]
        for key, node in [("input", post["requestBody"]), ("output", post["responses"]["200"])]:
            assert node["content"]["application/json"]["schema"] == tool[key + "Schema"] == f[key]
    return catalog


def command_collisions():
    source = Path("functions.ml")
    original = source.read_text()
    try:
        source.write_text(
            original
            + "".join(
                f"""
let%universal {name} : request -> (receipt, string) result = split
[@@description "Calculate shares via {name}."]
[@@scope "quote:read"]
"""
                for name in ["serve", "run", "build"]
            )
        )
        run("build")
        assert "--port" in run("serve", "--help")
        assert "--offline" in run("build", "--help")
        assert "uf run serve" in run("--help")
        env = dict(os.environ, UF_TOKEN=run("token"))
        for name in ["serve", "run", "build"]:
            assert f"Calculate shares via {name}." in run("run", "--help")
            assert "--people" in run("run", name, "--help")
            result = sp.check_output([UF, "run", name, "--total", "10", "--people", "3"], env=env)
            assert json.loads(result) == {"each": 3, "remainder": 1}
        print("Passed built-in collisions and namespaced function calls")
    finally:
        source.write_text(original)


def edit_and_rebuild():
    source = Path("functions.ml")
    original = source.read_text()
    assert all(word not in original.lower() for word in ("mcp", "http", "deriving", "let functions"))
    source.write_text(
        original.replace("total : int;", "unit_name : string; total : int;").replace(
            "Split whole credits evenly and report the remainder.", "Share a named unit."
        )
        + """
let%universal breakdown : request -> (receipt, string) result =
 fun q -> split q
[@@description "Delegate to split locally."]
[@@group "Estimates"]
[@@operation_id "estimate"]
[@@scope "audit:read"]
"""
    )
    run("build")
    first, second = check_contracts()
    assert first["description"] == "Share a named unit."
    assert (
        second["name"] == "estimate"
        and second["group"] == "Estimates"
        and second["scope"] == "audit:read"
    )
    assert "unit_name" in first["input"]["required"]
    assert "unit_name" in Path(".uf/client.ml").read_text()
    source.write_text(
        source.read_text().replace('[@@operation_id "estimate"]', '[@@operation_id "split"]')
    )
    duplicate = sp.run([UF, "build"], capture_output=True, text=True, check=False)
    assert duplicate.returncode and "duplicate operation_id" in duplicate.stderr
    for key in ("description", "scope"):
        source.write_text(original.replace("[@@" + key, "[@@missing"))
        result = sp.run([UF, "build"], capture_output=True, text=True, check=False)
        assert result.returncode and "Expected one nonempty [@@" + key in result.stderr
    print(
        "Passed automatic registration, local composition, schema and description edits, missing metadata"
    )


def exercise(bank):
    run("build")
    check_contracts()
    examples = BANK if bank else {"split": ({"total": 100, "people": 3}, {"each": 33, "remainder": 1})}
    env = dict(os.environ, UF_TOKEN=run("token"))
    for name, (args, expected) in examples.items():
        flags = [part for k, v in args.items() for part in ("--" + k.replace("_", "-"), str(v))]
        for prefix in ([], ["run"]):
            assert json.loads(sp.check_output([UF, *prefix, name, *flags], env=env)) == expected
    if bank:
        run("build", "--offline")
        lock = Path("uf.lock")
        original = lock.read_text()
        try:
            lock.write_text(original.replace("Read your balance", "CHANGED"))
            assert sp.run([UF, "build"], check=False).returncode != 0
        finally:
            lock.write_text(original)
    with sp.Popen([UF, "serve", "--port", "8792"], stderr=sp.DEVNULL) as p:
        try:
            for _ in range(60):
                assert p.poll() is None
                try:
                    httpx.get(BASE + "/docs").raise_for_status()
                    break
                except httpx.ConnectError:
                    time.sleep(0.1)
            asyncio.run(check(bank))
        finally:
            p.terminate()
    print("Passed", "bank" if bank else "standalone")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        run("init", "demo")
        os.chdir("demo")
        exercise(False)
        command_collisions()
        edit_and_rebuild()
        if "--bank" in sys.argv:
            os.chdir(ROOT / "examples/bank")
            exercise(True)
