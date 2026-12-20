# /// script
# dependencies = ["grpcio-tools"]
# ///
"""Runtime guidance §3: gRPC rejects oversized or unadmitted work before effects."""
import os
from pathlib import Path
import socket
import subprocess as sp
import sys
import tempfile
import time

import grpc

UF = str(Path(__file__).resolve().parents[1] / "uf")
SOURCE = '''
type request = { id : int; data : string }
type response = { data : string }
let single = Pool.named "single" ~concurrency:1 ~timeout:10
let wait q =
  Out_channel.with_open_text (string_of_int q.id) (fun _ -> ());
  let rec loop () =
    if Sys.file_exists "release" then Lwt.return (Ok { data = q.data })
    else Lwt.bind (Lwt_unix.sleep 0.01) loop in
  loop ()
let%universal pause : request -> (response, string) result Lwt.t = wait
[@@description "Hold a request until released."] [@@scope "quote:read"]
let%universal limited : request -> (response, string) result Lwt.t = wait
[@@description "Hold one shared slot."] [@@scope "quote:read"] [@@pool single]
let%universal small : request -> (response, string) result =
 fun q -> Ok { data = q.data }
[@@description "Limit decoded input."] [@@scope "quote:read"] [@@max_input_bytes 128]
let%universal large : request -> (response, string) result =
 fun q -> Ok { data = String.make q.id 'x' }
[@@description "Size the encoded response."] [@@scope "quote:read"]
'''


def cli(*args):
    return sp.check_output([UF, *args], text=True).strip()


def wait(predicate):
    until = time.monotonic() + 10
    while not predicate():
        assert time.monotonic() < until, "condition timed out"
        time.sleep(.02)


def rejected(call, code):
    try:
        call()
    except grpc.RpcError as error:
        assert error.code() == code, error
    else:
        raise AssertionError("call unexpectedly succeeded")


with tempfile.TemporaryDirectory() as tmp:
    os.chdir(tmp)
    cli("init", "demo")
    os.chdir("demo")
    Path("functions.ml").write_text(SOURCE)
    cli("build")
    token = cli("token")
    sp.run([sys.executable, "-m", "grpc_tools.protoc", "-I.uf", "--python_out=.",
            ".uf/uf.proto"], check=True)
    sys.path.insert(0, str(Path.cwd()))
    import uf_pb2 as pb

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    server = sp.Popen([UF, "serve", "--port", str(port)], stdout=sp.DEVNULL, stderr=sp.DEVNULL)
    try:
        with grpc.insecure_channel(f"127.0.0.1:{port + 1}", options=[
            ("grpc.max_receive_message_length", 8 * 1024 * 1024)
        ]) as channel:
            grpc.channel_ready_future(channel).result(timeout=10)
            metadata = [("authorization", "Bearer " + token)]

            def call(name, id=0, data="", future=False):
                request = getattr(pb, name + "Request")()
                request.submit.input.id = id
                request.submit.input.data = data
                rpc = channel.unary_unary("/uf.v1.Functions/" + name)
                invoke = rpc.future if future else rpc
                return invoke(request.SerializeToString(), metadata=metadata, timeout=12)

            rejected(lambda: call("Small", data="x" * 200), grpc.StatusCode.RESOURCE_EXHAUSTED)
            rejected(lambda: call("Large", data="x" * (1024 * 1024)), grpc.StatusCode.RESOURCE_EXHAUSTED)
            rejected(lambda: call("Large", id=4 * 1024 * 1024), grpc.StatusCode.RESOURCE_EXHAUSTED)
            first = call("Limited", id=1, future=True)
            wait(lambda: Path("1").exists())
            rejected(lambda: call("Limited", id=2), grpc.StatusCode.RESOURCE_EXHAUSTED)
            assert not Path("2").exists()
            Path("release").touch()
            first.result()
            Path("release").unlink()
            jobs = [call("Pause", id=n, future=True) for n in range(100, 132)]
            wait(lambda: all(Path(str(n)).exists() for n in range(100, 132)))
            rejected(lambda: call("Pause", id=132), grpc.StatusCode.RESOURCE_EXHAUSTED)
            assert not Path("132").exists(), "rejected request entered the handler"
            Path("release").touch()
            for job in jobs:
                job.result()
            call("Small", data="recovered")
            print("gRPC size limits, policy failures, admission before effects and recovery passed")
    finally:
        Path("release").touch()
        server.terminate()
        try:
            server.wait(timeout=5)
        except sp.TimeoutExpired:
            server.kill()
            server.wait()
