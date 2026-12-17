"""Development server and catalog compatibility checks."""

import json
import signal
import subprocess
import sys
import time
from pathlib import Path


def inputs(old, new, path):
    if old == new:
        return
    if old["type"] != new["type"]:
        yield f"{path} changed type"
    elif old["type"] == "object":
        for key in sorted(set(new["required"]) - set(old["required"])):
            yield f"{path}.{key} now required"
        for key, field in old["properties"].items():
            if key not in new["properties"]:
                yield f"{path}.{key} removed"
            else:
                yield from inputs(field, new["properties"][key], f"{path}.{key}")
    elif old["type"] == "array":
        yield from inputs(old["items"], new["items"], path + "[]")
    elif "enum" in new and ("enum" not in old or set(old["enum"]) - set(new["enum"])):
        yield f"{path} narrowed enum"


def breaking(old, new):
    for name, before in old.items():
        if name not in new:
            yield f"{name} removed"
            continue
        after = new[name]
        for attr in ("scope", "execution", "approval", "output", "errors"):
            if before.get(attr, [] if attr == "errors" else None) != after[attr]:
                yield f"{name} changed {attr}"
        for attr in ("mcp", "agent"):
            if before.get(attr) and not after[attr]:
                yield f"{name} removed {attr} access"
        yield from inputs(before["input"], after["input"], name + ".input")


def diff(baseline):
    def load(path):
        entries = json.loads(path.read_text())
        if not isinstance(entries, list):
            raise SystemExit("Expected a functions.json catalog")
        return {t["name"]: t for t in entries}

    old, new = load(baseline), load(Path(".uf/functions.json"))
    issues = list(breaking(old, new))
    for name in sorted(new.keys() - old.keys()):
        print("+", name)
    for issue in issues:
        print("!", issue)
    if issues:
        raise SystemExit(1)
    print("No breaking changes detected")


def watch(uf, port):
    files = [Path(p) for p in ("functions.ml", "uf.json", "uf.lock", "requests.json")]

    def stamp():
        return tuple(p.stat().st_mtime_ns if p.exists() else None for p in files)

    def interrupt(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupt)
    child = None
    previous = None
    try:
        while True:
            current = stamp()
            if previous != current:
                # Stop the previous identity policy before serving a changed project.
                if child is not None:
                    child.terminate()
                    child.wait()
                    child = None
                previous = current
                result = subprocess.run([uf, "build"], check=False)
                if result.returncode == 0:
                    child = subprocess.Popen([uf, "serve", "--port", str(port)])
                else:
                    print("Build failed. Waiting for edits.", file=sys.stderr)
            if child is not None and child.poll() is not None:
                raise SystemExit(child.returncode)
            time.sleep(0.5)
    except KeyboardInterrupt:
        pass
    finally:
        if child is not None:
            child.terminate()
            child.wait()
