"""Derive local commands from UF's public build catalog."""

import argparse
import json
import sys


class Once(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if getattr(namespace, self.dest, None) is not None:
            parser.error(f"duplicate argument {option_string}")
        setattr(namespace, self.dest, values)


def function_parser(commands, entry):
    mode = entry.get("execution", "immediate")
    description = entry["description"]
    parser = commands.add_parser(
        entry["name"],
        help=description.replace("%", "%%"),
        description=description,
        allow_abbrev=False,
        epilog=f"{entry['group']} · {mode} · requires UF_TOKEN with scope {entry['scope']}",
    )
    fields = entry["input"]["properties"]
    parser.set_defaults(fields=list(fields), key=None, at=None)
    reserved = {"help"}
    if mode in {"durable", "scheduled", "workflow"}:
        reserved.add("key")
        parser.add_argument("--key", required=True, action=Once, help="submission idempotency key")
    if mode == "scheduled":
        reserved.add("at")
        parser.add_argument(
            "--at", required=True, action=Once, type=int, help="start time in Unix seconds"
        )
    for name, schema in fields.items():
        flag = "--field." + name if name in reserved else "--" + name
        flags = list(dict.fromkeys([flag.replace("_", "-"), flag]))
        kind = schema["type"]
        parser.add_argument(
            *flags,
            dest="field_" + name,
            type={"integer": int, "string": str}[kind],
            metavar=kind.upper(),
            required=True,
            action=Once,
        )


def parse(parser, commands, catalog):
    # A stale or damaged catalog must never prevent rebuilding the project.
    if catalog.is_file() and sys.argv[1:2] and sys.argv[1] not in commands.choices:
        entries = json.loads(catalog.read_text())
        for entry in entries:
            if entry["name"] not in commands.choices:
                function_parser(commands, entry)
            else:
                parser.epilog = (
                    parser.epilog or ""
                ) + f"Use uf call {entry['name']} with JSON on stdin. "
    args = parser.parse_args()
    if not hasattr(args, "fields"):
        return args, None
    payload = {name: getattr(args, "field_" + name) for name in args.fields}
    args.name, args.cmd = args.cmd, "call"
    return args, json.dumps(payload).encode()
