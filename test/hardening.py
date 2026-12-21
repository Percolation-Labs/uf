"""Black-box tests of a generated UF binary. Standard library only."""

import concurrent.futures
import contextlib
import http.client
import json
import os
import socket
import subprocess as sp
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import ClassVar

UF = os.environ.get("UF_BIN", str(Path(__file__).resolve().parents[1] / "uf"))
ORDER = {"units": 2, "price": 3}
FIXTURE = """
let%universal hold : order -> (total, string) result =
 fun q ->
  if q.price < 0 then failwith "private handler detail";
  let path = string_of_int q.units in
  Out_channel.with_open_text path (fun _ -> ());
  while not (Sys.file_exists ("release-" ^ path)) do Unix.sleepf 0.02 done;
  calculate q
[@@description "Hold one slot until released."]
[@@scope "quote:read"]

let%universal pause : order -> (total, string) result Lwt.t =
 fun q ->
  Out_channel.with_open_text ("pause-" ^ string_of_int q.units) (fun _ -> ());
  let rec loop () =
    if Sys.file_exists "resume" then Lwt.return (calculate q)
    else Lwt.bind (Lwt_unix.sleep 0.05) loop in
  loop ()
[@@description "Hold a cooperative request."]
[@@scope "quote:read"]

let%universal broken : order -> (total Seq.t, string) result =
 fun q -> Ok (Seq.init 2 (fun i -> if i = 1 then failwith "private stream detail" else { amount=q.units }))
[@@description "Throw after the first row."]
[@@scope "quote:read"]
[@@execution Stream]

type large = { data : string }
let%universal large : order -> (large, string) result =
 fun q -> Ok { data = String.make q.units 'x' }
[@@description "Generate a sized response."]
[@@scope "quote:read"]
"""


def wait(predicate, seconds=5):
    end = time.monotonic() + seconds
    while not predicate():
        assert time.monotonic() < end, "condition timed out"
        time.sleep(0.02)


@contextlib.contextmanager
def process(*args):
    proc = sp.Popen([UF, *args], stdout=sp.DEVNULL)
    try:
        yield proc
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except sp.TimeoutExpired:
                proc.kill()
                proc.wait()
                raise


class Backend(BaseHTTPRequestHandler):
    claims = -1
    finished: ClassVar[list] = []
    finishing = threading.Event()
    release = threading.Event()

    def log_message(self, *args):
        pass

    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        code, body = 200, {}
        if self.path == "/rpc/uf_access":
            body = dict.fromkeys(
                ["quote", "hold", "large", "installments", "pause", "broken"],
                "quote:read",
            )
        elif self.path == "/rpc/uf_claim":
            Backend.claims += 1
            if Backend.claims == 0:
                self.close_connection = True
                return
            if Backend.claims == 1:
                code = 503
            elif Backend.claims in (2, 3):
                body = {
                    "operation": "estimate",
                    "attempt": 1,
                    "context": {},
                    "lease": "lease",
                    "step": 0,
                    "run_id": str(Backend.claims),
                    "input": ORDER,
                }
            else:
                code = 403
        elif self.path == "/rpc/uf_finish":
            Backend.finished.append(data)
            if data["ref"] == "2":
                code = 409
            else:
                self.finishing.set()
                assert self.release.wait(5)
        else:
            code = 404
        raw = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


def worker():
    with process("worker") as proc:
        try:
            assert Backend.finishing.wait(8)
            proc.terminate()
            time.sleep(0.15)
            assert proc.poll() is None, "abandoned in-flight finish"
        finally:
            Backend.release.set()
        assert proc.wait(timeout=3) == 0
    assert [row["ref"] for row in Backend.finished] == ["2", "3"]
    assert Backend.finished[-1]["value"] == {"amount": 6}
    assert Backend.claims == 3
    with process("worker") as proc:
        assert proc.wait(timeout=3) == 1, "permanent refusal must stop polling"
    assert Backend.claims == 4
    print(
        "Worker recovered, discarded stale completion, drained and failed closed on refusal"
    )


def post(name, body=ORDER):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=38)
    try:
        if isinstance(body, dict):
            body = json.dumps(body)
        conn.request(
            "POST", "/" + name, body, headers, encode_chunked=isinstance(body, list)
        )
        response = conn.getresponse()
        return response.status, response.read()
    finally:
        conn.close()


def ready():
    try:
        return post("quote")[0] == 200
    except OSError:
        return False


def boundaries():
    for invalid in [
        '{"units":1,"units":2,"price":3}',
        '{"data":{"x":1,"x":1}}',
        '{"units":NaN}',
        '{"x":' + "[" * 65 + "0" + "]" * 65 + "}",
        "{",
    ]:
        assert post("quote", invalid)[0] == 400
    exact = json.dumps(ORDER).encode().ljust(1024 * 1024)
    assert post("quote", exact)[0] == 200
    assert post("quote", [exact, b" "])[0] == 413
    assert post("mcp", exact + b" ")[0] == 413
    assert post("large", ORDER | {"units": 4194304})[0] == 500
    for _ in range(5):
        code, body = post("hold", ORDER | {"price": -1})
        assert code == 500 and b"private" not in body
    assert post("quote", b'{"bad":"\xff"}')[0] == 400
    try:
        _, raw = post("broken")
        assert b"private" not in raw
    except (http.client.IncompleteRead, ConnectionResetError):
        pass
    assert ready()
    print(
        "JSON ambiguity, input and output limits, exception redaction and recovery passed"
    )


def saturation():
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        jobs = [pool.submit(post, "hold", ORDER | {"units": n}) for n in range(1, 5)]
        try:
            wait(lambda: all(Path(str(n)).exists() for n in range(1, 5)))
            assert ready()
            assert post("hold", ORDER | {"units": 5})[0] == 503
            assert not Path("5").exists()
            tool = {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": {"name": "hold", "arguments": ORDER},
            }
            code, body = post("mcp", tool)
            assert code == 200 and json.loads(body)["result"]["isError"]
            assert not any(job.done() for job in jobs)
        finally:
            for n in range(1, 6):
                Path(f"release-{n}").touch()
        assert all(job.result()[0] == 200 for job in jobs)
    assert post("hold")[0] == 200
    print(
        "Four blocked handlers, async progress, REST and MCP overload, pool recovery passed"
    )


def admission():
    with concurrent.futures.ThreadPoolExecutor(32) as pool:
        jobs = []
        try:
            for n in range(32):
                jobs.append(pool.submit(post, "pause", ORDER | {"units": n + 1}))
                wait(Path(f"pause-{n + 1}").exists)
            assert post("quote")[0] == 503
        finally:
            Path("resume").touch()
        assert all(job.result()[0] == 200 for job in jobs)
    assert ready()
    print("Request saturation and recovery passed")


def deadline():
    try:
        start = time.monotonic()
        code, body = post("hold", ORDER | {"units": 6})
        assert code == 503 and b"deadline" in body
        assert 29 <= time.monotonic() - start < 37
        assert ready()
        with concurrent.futures.ThreadPoolExecutor(3) as pool:
            try:
                jobs = [
                    pool.submit(post, "hold", ORDER | {"units": n})
                    for n in range(7, 10)
                ]
                wait(lambda: all(Path(str(n)).exists() for n in range(7, 10)))
                assert post("hold")[0] == 503, "timed-out thread lost its slot"
            finally:
                for n in range(7, 10):
                    Path(f"release-{n}").touch()
            assert all(job.result()[0] == 200 for job in jobs)
    finally:
        Path("release-6").touch()
    print("Real 30 second deadline passed")


if __name__ == "__main__":
    with (
        tempfile.TemporaryDirectory() as tmp,
        ThreadingHTTPServer(("127.0.0.1", 0), Backend) as db,
    ):
        threading.Thread(target=db.serve_forever, daemon=True).start()
        os.chdir(tmp)
        sp.check_call([UF, "init", "--platform", "demo"])
        os.chdir("demo")
        with Path("functions.ml").open("a") as out:
            out.write(FIXTURE)
        cfg = Path("uf.json")
        cfg.write_text(cfg.read_text().replace("3392", str(db.server_port)))
        sp.check_call([UF, "build"])
        token = sp.check_output([UF, "token"], text=True).strip()
        headers = {
            "Authorization": "Bearer " + token,
            "Content-Type": "application/json",
        }
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        worker()
        with process("serve", "--port", str(port)):
            wait(ready)
            boundaries()
            saturation()
            admission()
            deadline()
        db.shutdown()
