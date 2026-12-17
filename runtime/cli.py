"""Derive local commands from UF's public build catalog."""

import argparse
import json
import sys


class Once(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if getattr(namespace, self.dest, None) is not None:
            parser.error(f"duplicate argument {option_string}")
        setattr(namespace, self.dest, values)


def boolean(value):
    if value not in ("true", "false"):
        raise argparse.ArgumentTypeError("expected true or false")
    return value == "true"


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
    parser.set_defaults(name=entry["name"], fields=list(fields), key=None, at=None)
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
            type={
                "integer": int,
                "string": str,
                "boolean": boolean,
                "number": float,
                "object": json.loads,
                "array": json.loads,
            }[kind],
            choices=schema.get("enum"),
            help=" | ".join(schema["enum"]) if "enum" in schema else None,
            metavar=kind.upper(),
            required=name in entry["input"]["required"],
            action=Once,
        )


def parse(parser, commands, catalog):
    run = commands.add_parser(
        "run",
        help="call any published function, including names shared with built-ins",
        description="Choose a published operation. Use uf run FUNCTION --help for its flags.",
    )
    command = sys.argv[1] if len(sys.argv) > 1 else None
    # Built-ins such as build must work even if the old catalog is damaged.
    if command == "run":
        if not catalog.is_file():
            run.description = "Run uf build in your project directory to generate function commands."
            if len(sys.argv) < 3 or sys.argv[2] not in ("-h", "--help"):
                run.error(run.description)
        else:
            functions = run.add_subparsers(required=True)
            for entry in json.loads(catalog.read_text()):
                function_parser(functions, entry)
    elif command and command not in commands.choices and catalog.is_file():
        for entry in json.loads(catalog.read_text()):
            if entry["name"] not in commands.choices:
                function_parser(commands, entry)
            else:
                parser.epilog = (parser.epilog or "") + f"Use uf run {entry['name']} for the function. "
    args = parser.parse_args()
    if not hasattr(args, "fields"):
        return args, None
    payload = {
        name: getattr(args, "field_" + name)
        for name in args.fields
        if getattr(args, "field_" + name) is not None
    }
    args.cmd = "call"
    return args, json.dumps(payload).encode()
