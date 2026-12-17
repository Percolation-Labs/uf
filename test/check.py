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


async def check(bank):
    expected = {"double", "get_account"} if bank else {"split"}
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
        inputs = {
            "split": {"total": 100, "people": 3},
            "double": {"amount": 4},
            "get_account": {"account_id": 1},
        }
        for name in sorted(expected):
            result = await session.call_tool(name, inputs[name])
            response = await http.post(BASE + "/" + name, json=inputs[name])
            assert response.status_code == 200 and response.json() == result.structuredContent
            assert (await http.post(BASE + "/" + name, json={})).status_code == 422
        if bank:
            assert response.json() == {"owner": "sam", "balance": 100, "currency": "GBP"}
            await revoke(http, session)
        else:
            assert response.json() == {"each": 33, "remainder": 1}
            assert (await http.post(BASE + "/split", json={"total": 1, "people": 0})).status_code == 422


async def revoke(http, session):
    sql("delete from uf.grants where subject='sam' and fn='get_account'")
    try:
        assert {t.name for t in (await session.list_tools()).tools} == {"double"}
        for base in [BASE, "http://127.0.0.1:3391/rpc"]:
            assert (await http.post(base + "/get_account", json={"account_id": 1})).status_code == 403
        try:
            assert (await session.call_tool("get_account", {"account_id": 1})).isError
        except McpError:
            pass
    finally:
        sql("insert into uf.grants values ('sam','get_account','accounts:read')")
    assert (await http.post(BASE + "/get_account", json={"account_id": 1})).status_code == 200


def exercise(bank):
    run("build")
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
        if "--bank" in sys.argv:
            os.chdir(ROOT / "examples/bank")
            exercise(True)
