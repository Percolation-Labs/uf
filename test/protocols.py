# /// script
# dependencies = ["grpcio-tools"]
# ///
"""Old protobuf bytes survive reordering; removed identities cannot be reused."""
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import socket

from google.protobuf import descriptor_pb2, descriptor_pool, message_factory

UF = str(Path(__file__).resolve().parents[1] / "uf")


def run(*args, fail=None):
    result = sp.run([UF, *args], capture_output=True, text=True)
    if fail:
        assert result.returncode != 0 and fail in result.stderr, result.stderr
    else:
        assert result.returncode == 0, result.stderr
    return result


def request_type():
    sp.run([sys.executable, "-m", "grpc_tools.protoc", "-I.uf", "--descriptor_set_out=schema.pb",
            ".uf/uf.proto"], check=True)
    schema = descriptor_pb2.FileDescriptorSet.FromString(Path("schema.pb").read_bytes())
    pool = descriptor_pool.DescriptorPool()
    for file in schema.file:
        pool.Add(file)
    return message_factory.GetMessageClass(pool.FindMessageTypeByName("uf.v1.PreviewRequest"))


with tempfile.TemporaryDirectory() as directory:
    os.chdir(directory)
    with socket.socket() as occupied:
        occupied.bind(("127.0.0.1", 0))
        diagnostic = sp.run([UF, "doctor", "--port", str(occupied.getsockname()[1])], capture_output=True, text=True)
        assert diagnostic.returncode == 1 and "unavailable" in diagnostic.stdout
    # A stopped server's accepted connection can leave TIME_WAIT on its port.
    # A real listener must still be rejected; a restartable port must be accepted.
    with socket.socket() as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        address = listener.getsockname()
        with socket.create_connection(address) as client:
            connection, _ = listener.accept()
            connection.close()
            assert client.recv(1) == b""
        diagnostic = sp.run([UF, "doctor", "--port", str(address[1])], capture_output=True, text=True)
        assert f"FAIL loopback port {address[1]} unavailable" in diagnostic.stdout
    diagnostic = sp.run([UF, "doctor", "--port", str(address[1])], capture_output=True, text=True)
    assert f"OK loopback port {address[1]} is available" in diagnostic.stdout, diagnostic.stdout
    missing = sp.run([str(Path(UF).parent / "_build/uf-bootstrap"), "doctor"],
                     env={**os.environ, "PATH": "/usr/bin:/bin"}, capture_output=True, text=True)
    assert missing.returncode == 1 and "FAIL opam switch" in missing.stdout
    assert not Path(".env").exists()
    # Container postgres runs as another uid; SQL is public template data,
    # while the project directory and generated credentials remain private.
    sp.run([UF, "init", "--platform", "private"], umask=0o077, check=True)
    for sql in Path("private").glob("*.sql"):
        assert sql.stat().st_mode & 0o777 == 0o644, sql
    assert Path("private").stat().st_mode & 0o777 == 0o700
    sp.run([UF, "key"], cwd="private", umask=0o077, check=True, stdout=sp.DEVNULL)
    assert Path("private/.env").stat().st_mode & 0o777 == 0o600
    run("init", "--orders", "demo")
    os.chdir("demo")
    run("build")
    legacy = json.loads(Path(".uf/functions.json").read_text())
    for entry in legacy:
        entry.pop("protocols", None)
    Path("legacy.json").write_text(json.dumps(legacy))
    run("diff", "legacy.json")
    Path("requests.json").unlink()
    original = Path("functions.ml").read_text()
    baseline = Path("uf-proto.lock").read_bytes()
    Path("baseline.lock").write_bytes(baseline)
    old = request_type()
    request = old()
    request.submit.input.customer = "Sam"
    request.submit.input.delivery.city = "Bath"
    request.submit.input.delivery.postcode = "BA1"
    request.submit.input.priority = 1  # Urgent in the original declaration.
    request.submit.input.notes = "Keep upright"
    encoded = request.SerializeToString()
    reordered = original.replace("Normal | Urgent", "Urgent | Normal").replace(
        "  customer : string;\n  delivery : address;", "  delivery : address;\n  customer : string;"
    ).replace("  | Empty_order\n  | Invalid_quantity of string", "  | Invalid_quantity of string\n  | Empty_order")
    Path("functions.ml").write_text(reordered)
    run("build")
    assert Path("uf-proto.lock").read_bytes() == baseline
    new = request_type().FromString(encoded)
    assert new.submit.input.customer == "Sam" and new.submit.input.priority == 1
    assert new.submit.input.delivery.city == "Bath" and new.submit.input.notes == "Keep upright"
    run("diff", "baseline.lock")
    removed = reordered.replace("  notes : string option;", "  gift : bool option;").replace("note = q.notes", "note = None")
    Path("functions.ml").write_text(removed)
    run("build")
    lock = json.loads(Path("uf-proto.lock").read_text())
    fields = {f["name"]: f for f in lock["scopes"]["PreviewInput"]}
    assert not fields["notes"]["active"] and fields["gift"]["number"] > fields["notes"]["number"]
    new_type = request_type()
    assert new_type.FromString(encoded).submit.input.customer == "Sam"
    diff = sp.run([UF, "diff", "baseline.lock"], capture_output=True, text=True)
    assert diff.returncode == 1 and "PreviewInput.notes removed" in diff.stdout
    stable = Path("uf-proto.lock").read_bytes()
    for source, error in [
        (reordered, "PreviewInput.notes was removed"),
        (removed.replace("gift : bool option", "gift : int option"), "PreviewInput.gift changed protobuf type"),
        (removed.replace("Invalid_quantity of string", "Invalid_quantity of int").replace(
            "Invalid_quantity item.sku", "Invalid_quantity item.quantity"), "PreviewInvalid_quantity.details changed protobuf type"),
        (removed.replace("Urgent | Normal", "Urgent"), "retain the zero enum value"),
    ]:
        Path("functions.ml").write_text(source)
        run("build", fail=error)
        assert Path("uf-proto.lock").read_bytes() == stable
    # Protocol visibility can be toggled without retiring the locked types.
    Path("functions.ml").write_text(removed)
    Path("policies.ml").write_text("let http = Policy.protocols [Http]\n")
    Path("functions.ml").write_text("[@@@policy Policies.http]\n" + removed)
    run("build")
    assert Path("uf-proto.lock").read_bytes() == stable
    Path("functions.ml").write_text(removed)
    run("build")
    assert Path("uf-proto.lock").read_bytes() == stable
    print("Old protobuf bytes, enum/error reordering, tombstones, type reuse and failed-build lock preservation and protocol toggling passed")
