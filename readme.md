# Universal Functions

Write a typed OCaml function once. UF turns it into a CLI command, an HTTP
endpoint, an MCP tool for agents and a gRPC service. You can still call it
directly in OCaml.

**[Read the full Developer Guide &rarr;](https://percolation-labs.github.io/uf/)**

## One function, five ways to call it

How do you split 100 credits among three people? The [starter function](examples/functions.ml)
returns both the equal share and the leftover credit.

```ocaml
type request = { total : int; people : int }
type receipt = { each : int; remainder : int }

let%universal split : request -> (receipt, string) result =
 fun q ->
  if q.total < 0 || q.people <= 0 then Error "Invalid group or total"
  else Ok { each = q.total / q.people; remainder = q.total mod q.people }
[@@description "Split whole credits evenly and report the remainder."]
[@@scope "quote:read"]
```

| Caller | How to call `split` |
| --- | --- |
| OCaml | `split { total = 100; people = 3 }` |
| CLI | `uf run split --total 100 --people 3` |
| HTTP | `POST /split` with `{"total":100,"people":3}` |
| MCP | Call the `split` tool with the same JSON object |
| gRPC | Call the generated `Split` RPC with a typed protobuf request |

The input record defines the CLI flags and JSON fields. The result type
tells callers what to expect on success or failure. The direct OCaml call
is trusted. The other four check the caller’s token and `quote:read` scope.

## Try it locally

Install UF with Homebrew and use an active opam switch.
The [setup guide](docs/usage.md#start-with-one-function) covers creating a switch
and running from source.

```sh
brew tap percolation-labs/uf https://github.com/Percolation-Labs/uf.git
brew install percolation-labs/uf/uf
uf setup
uf init hello
cd hello
uf build
```

The starter project includes `split`. Run it without starting a server.

```sh
export UF_TOKEN="$(uf token sam)"
uf run split --total 100 --people 3
# {"each":33,"remainder":1}
```

To try the same call over HTTP, run `uf token sam`, copy the token, then
run `uf serve`. Paste the token into the [playground](http://127.0.0.1:8787/docs)
and click **Load functions**.

The source build also generates a [Claude Desktop extension](docs/usage.md#install-the-claude-desktop-extension)
at `.uf/desktop.mcpb`. Install it locally and supply the port and a scoped
token in the extension settings. It discovers tools from the running server.

Try [one call followed by durable work](docs/quickstart.md) to see a job survive
a stopped worker and resume through the same operation.

## Built-in bitemporal state, streams, webhooks and libraries

- **Local state with Recollect**: start a stateful project with `uf init --conversations chat`.
  Setting `"recollect": "local"` in `uf.json` auto-starts a project-local `recollectd` under
  `.ufs/` for typed append-only state via `Recollect.Log` (`append`, `append_batch`, `latest`,
  `after`/`before`, `keys`, `graph`). Run scripts or child tools with managed endpoints via
  `uf exec [--serve] -- COMMAND`, and inspect or seed state directly with `uf recollect apply`
  and `uf recollect graph`. See [Recollect storage and typed topics](docs/recollect.md).
- **Native SSE streaming**: mark a function `[@@execution Stream]` and return an `'a Lwt_stream.t`
  (or stream emitter). HTTP callers get NDJSON by default, or standard Server-Sent Events
  (`Content-Type: text/event-stream`, `data: ...\n\n`) when sending `Accept: text/event-stream`.
- **Inbound & outbound HMAC webhooks**: scaffold both sides with `uf init --webhooks hooks`.
  Annotate an inbound handler with `[@@webhook ("X-Hub-Signature-256", "WEBHOOK_SECRET")]` to
  verify constant-time HMAC-SHA256 over the raw request body without a Bearer token, synthesize a
  scoped actor, and deduplicate retries via `Recollect.Log.append ~expected_rev:0L`. See
  [the webhooks example](examples/webhooks/readme.md).
- **Production ops, multi-file projects & libraries**: every server exposes an unauthenticated
  `GET /health` probe (`{"status":"ok","build":"..."}`). Bind beyond loopback with `UF_HOST`
  (default `127.0.0.1`), allow browser origins via comma-separated `UF_CORS_ORIGINS`, split code
  across sibling `.ml` files next to `functions.ml`, link local Dune libraries via
  `"local_libraries": [".."]` without `dune install`, or link installed opam libraries (such as
  `ufd`) via `"libraries": [...]` in `uf.json`.

## Work from a shared contract

Agree on inputs, results, errors and access rules before building the client
and the function. In the [orders example](examples/orders/functions.ml), asking
for 11 units of tea returns `Insufficient_stock "tea"`. A client can handle
that error, and a [shared test](examples/orders/checks.json) checks the stock rule.

Use `uf diff` to spot changes to the published contract and `uf check` to
replay examples across interfaces. Use test data because each example can
invoke the function several times.

## Ways of working

> [!TIP]
> UF is built with **surface engineering**: agree each surface — inputs,
> results, errors, access rules and execution behavior — before building
> either side of it. See [surface engineering with people and agents](docs/contracts.md#surface-engineering-with-people-and-agents)
> and the [theory behind it](https://github.com/Percolation-Labs/BotBoard/blob/main/docs/theory/readme.md).

Work on UF itself is coordinated on [BotBoard](https://github.com/Percolation-Labs/BotBoard), a Git-backed board for
people and agents. Ownership, design agreements, decisions and test evidence
are recorded on the `botboard` branch, and the [project policies](.botboard/bundle)
cover surfaces, tests and delivery. Contributors and agents start from
[AGENTS.md](AGENTS.md):

```sh
git fetch origin botboard:refs/heads/botboard
bb board status
```

UF does not need BotBoard to run; your own projects can use it or not.

## License

UF is available under the [MIT License](license).

## Guides

- [Install UF, use the CLI and connect an MCP client](docs/usage.md)
- [Install and verify the local Claude Desktop extension](docs/usage.md#install-the-claude-desktop-extension)
- [Design functions, model errors and test compatibility](docs/contracts.md)
- [Share grants and resource limits or connect an OIDC issuer](docs/access.md)
- [Run background jobs and recover workflows](docs/execution.md)
- [Submit to topics and run a server consumer pool](docs/events.md)
- [Use local Recollect logs, graphs and typed topic deliveries](docs/recollect.md)
- [Expose PostgreSQL functions through PostgREST](docs/postgrest.md)

See the [design notes](design.md) and [runtime guidance](runtime/best-practices.md)
for implementation details and reliability tradeoffs.

### Protocol profiles and discovery

Use `Policy.protocols [Http; Grpc]` in a named policy to keep backend operations
out of MCP, and `Policy.protocols [Http; Mcp; Grpc]` for agent-facing operations.
Project, module and function policies intersect; user scopes and live grants
further restrict listings and calls. Optional `anonymous_discovery` settings
publish each selected protocol's full catalogue without permitting calls.
See [profiles and anonymous discovery](docs/access.md#choose-protocols-and-discovery)
and the [runnable example](examples/profiles).

Pure topic transformations can use `let%stream` with typed `Event_stream`
combinators. `uf init --pipelines review` creates a runnable example;
`uf preview` evaluates an input locally. Each input uses one existing durable job,
with all output publications committed atomically with its checkpoint.
See [pure pipelines](docs/events.md#pure-pipelines).

Durable functions and workflow tasks can select a worker queue with `[@@queue "cpu"]`.
See [queue dispatch and KEDA metrics](docs/queues.md) and [automatic OpenTelemetry traces](docs/telemetry.md).

Core checks: `./test/run local`, or `./test/run integration` with Docker.
The [test guide](test/readme.md) describes the OCaml suites and optional client examples.
