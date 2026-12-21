# Universal Functions design

A developer declares a typed function, a description and declared or inherited grants. The compiler
produces one operation with a stable ID. Each adapter derives its own public
contract. The smallest app stays a single file and needs no database or model.

    typed declaration or locked RPC → operation registry
        → protocol profile ∩ exposure ∩ signed scopes ∩ live subject grants
            → immediate result | stream | durable submission
                → leased step → checkpoint → next step or terminal result

## Policy resolution

The PPX binds the project default and each module default once. Operations
compose these with function refinements. [Policy](runtime/policy.ml) combines
grant requirements, intersects protocol sets, restricts exposure and keeps every
distinct pool. `Policy.protocols [Http; Mcp; Grpc]` uses the same project,
module and function policy mechanism. Contracts, discovery, calls and resume
all use the effective protocol set. HTTP clients contain only HTTP operations.

`anonymous_discovery` in `uf.json` optionally publishes the full surface of
selected protocols without credentials. Authenticated listings still apply
signed scopes and live grants, and invalid credentials never fall back to
anonymous. Calls and run state always require authentication. gRPC exposes a
small unary `uf.discovery.v1.Discovery/List` service; its separate
`.uf/discovery.proto` lists operation names, descriptions and required scopes.
The registry includes private step grants in workflow discovery. Queue records
keep each operation's own canonical grant string for live reauthorization.
[The build](cli/build.ml) includes the optional policies source in the worker
fingerprint and freezes effective policies for startup checks.

[Admission](runtime/budget.ml) checks the argument budget and acquires shared
slots together. A detached thread or stream retains its reservation through
completion. Quotas are process-local. [The example](examples/policies/functions.ml)
shows the difference between project, module and operation declarations.

## Designing a surface before implementation

For each published operation, settle the contract a caller can observe.
The [order preview](examples/orders/functions.ml) illustrates the decisions.

| Decision | Agreement for `preview` |
| --- | --- |
| Identity and authority | The operation ID is `preview`. The caller needs `orders:read`. |
| Data | An order contains a delivery address, line items and a priority. The caller may omit notes. |
| Outcomes | Success returns a receipt. An empty order, invalid quantity and insufficient stock are distinct errors. |
| Effects and timing | The call returns immediately and reserves no inventory. A client can safely repeat it. |
| Acceptance | Three units succeed. Eleven units on one line identify the rejected SKU. |

The function owner maintains the OCaml types and declaration. A consumer
can implement against an agreed example while the handler is in progress.
The test owner records the expected result independently of the handler.
Once the declaration builds, compile the consumer with the generated
client and replay the same examples against the adapters. The
[consumer test](test/contracts.ml) shows how to do both.

For example, changing the stock error from a string payload to a record
affects pattern matches, serialized errors and the generated client. Agree
on the change with consumers, rebuild, and compare the new catalog with
the previous one. A local refactor that preserves all of those interfaces
can stay within the function owner's implementation.

With BotBoard, put the agreed interface, owner and sample outcomes on a
shared card. A consumer can request a provider change there and continue
against the agreed example. Link the provider's build and the consumer's
checks before closing the card. This is a team practice. UF has no board
dependency and does not coordinate agents automatically.

## Native build and installation

Homebrew compiles the [entry point](cli/bootstrap.ml) with the OCaml
standard library. It can scaffold a project before the first setup.
The checkout uses a small shell launcher to compile this same entry point.
Run `uf setup` with an active opam switch to install dependencies and build
the native driver. The driver is cached per installation under
`$XDG_CACHE_HOME/uf` or `~/.cache/uf`. Run setup again after changing switches.

The [build driver](cli/build.ml) compiles the project, reads the operation
catalog, generates the client and checks that it compiles. The [fixture
runner](cli/verify.ml) uses the compiled application for local invocation
and starts a temporary loopback server for HTTP and MCP checks.
Run `test/native.sh` with an installed UF to exercise the CLI in an
environment without Python or Node on PATH. The OCaml contract suites under
`test/` are development-only and excluded from the Homebrew installation.

## One local contract


Start with the behavior a local caller needs. An Lwt promise resolves to a
result, a sequence yields items, and a durable submission returns a handle
that survives process exit. Serving the build adds no second declaration.
The [local runner](runtime/local.ml), HTTP handler, MCP adapter and model
selector share [Invoke.call](runtime/invoke.ml). Each adapter translates
credentials, arguments and execution controls into that call. Only the
worker invokes deferred handlers. Calling the raw OCaml function directly
remains useful for fast domain tests.

The [CLI](cli/arguments.ml) derives commands, typed flags and help from the
public build catalog. Every published operation is addressable as `uf run <operation_id>`.
Top-level shortcuts yield to built-ins, so adding a built-in preserves the
explicit invocation used in scripts. The CLI serializes the flags into the input record and
hands it to the same local runner as `uf call`. A CLI command adds no
new registration, permission rule or business handler.

The observable invariant is stronger than matching response shapes. Submit
an estimate locally and retry it from the web with the same identity, build,
key and arguments. Both callers must observe the same PostgreSQL run, even
after the first process exits. A changed request must conflict.

Use [one fixture](examples/platform/checks.json) per representative behavior
with `uf check`. Compare values, ordered items or run IDs as appropriate.
The platform suite owns wire formats, visibility, stale leases, races and
retry accounting. Application tests own business rules, effect deduplication
and meaningful checkpoints. A matching receipt alone proves no final result.

## Core and optional services

The core depends on a compiled OCaml application and its generated catalog.
A project can use external identity, nested contracts, typed rejections and
all immediate adapters without any database. Application owners choose
persistence and deployment. The PostgREST and durable examples are optional.
Durable execution with an external issuer is deferred until a delegated
worker identity and renewal policy are defined.

The [PPX](runtime/ppx_types.ml) follows the dependencies of named records,
including nested records and lists. A missing optional field means None.
Nullary variants use their constructor names on the wire. Immediate business
errors have a stable code and at most one payload. Changing a constructor's
name changes the public contract. The [client](cli/client.ml) recovers
the OCaml variant from the status and body. Check [the orders example](examples/orders/functions.ml)
and its [fixtures](examples/orders/checks.json) when extending this boundary.

## Visibility and authority

Ordinary OCaml helpers stay private. Public is the compatible default for
marked functions and still requires a verified bearer. Internal operations
can be named by workflows. Exclude them from public catalogs, generated
clients, OpenAPI, MCP, model tools and direct routes. Http excludes MCP and model tools.
A direct OCaml call remains trusted code. Only the runtime dispatch boundary
applies grants. Keep the role, identity and grant checks out of model output.

### Identity providers

Build one verifier per service. Local mode uses HS256 and the demo's database
role. External mode pins the issuer and audience at build time, discovers a
same-origin signing key set and accepts only RS256 access tokens. Both modes
produce the same subject, scopes and authorization deadline. Changing auth
settings requires a rebuild. A provider failure cannot enable local JWTs.

The [key cache](runtime/oidc.ml) is per process. Refresh after five minutes
or on an unknown key ID, with at least two seconds between refresh attempts.
A removed key can remain trusted until refresh or token expiry. A failed
refresh cannot extend the key lifetime. A CLI invocation starts a fresh
process. There is no token introspection, refresh-token storage or browser
login flow.

## Typed workflow graphs

The [workflow PPX](runtime/ppx_workflow.ml) binds referenced internal operations
to typed task constructors. The compiler checks their inputs and outputs.
The registry includes all potential branches in the grant snapshot.
Only operations named in that snapshot may become tasks.

The [planner](runtime/workflow.ml) evaluates pure wiring against completed
task values. A structural path identifies each call site and map index within
the pinned build. A continuation receives the terminal keys of its predecessors.
A join takes their union. Every newly proposed task therefore has only settled
dependencies. Each expansion is atomic. The worker persists incoming edges on
the task row. There is no dependency counter or separate scheduler.

A run lease protects planning. Independent task leases protect execution.
Every writer locks the run first. A terminal child increments the run revision.
If another task finishes as a planner expands the graph, the observed revision
is stale and the worker queues a fresh plan. A planner crash can be retried
twice independently of handler retry budgets. Failed children remain visible
even when a recovery branch succeeds. Revoking a required grant stops the
whole run, including outstanding descendants.

The graph is bounded and materialized as calls become ready. Repeated planning
trades some database round trips for a small runtime. The execution history
records what happened. Arbitrary cycles, nested dynamic maps, compensation,
mid-run signals and general event replay are outside this model.

## Execution contracts

- Immediate accepts synchronous results and Lwt promises. Both resolve to one checked record.
- Stream produces a lazy sequence of records over HTTP NDJSON, one record
  per line. Validate before each write. Disconnect or generator failure ends
  the stream. No replay or automatic buffering into an MCP response.
- Durable queues one native invocation. Scheduled adds a one-time UTC due
  time. The legacy `[@@steps]` form chains named internal immediate operations, each transforming
  the workflow input, then invokes the final function on the last checkpoint.
  The build checks the step schemas and fingerprints the application,
  mount and runtime OCaml source. Keep the original worker available to
  drain older jobs.
- Deferred calls return a receipt. Persist the subject, required scopes and
  grant names, authorization deadline, build, original arguments, key, due
  time and current checkpoint. Never persist a bearer, prompt or signing key
  as execution metadata. Application inputs and results can be sensitive.
- A subject, operation and idempotency key identify one submission. Reject
  reuse with different input, build or schedule. Recheck authority before
  replay. Approval binds to that immutable run. A trusted operator approves
  or rejects the run ID. The model cannot approve.
- PostgreSQL owns the clock, leases, retry budget and transitions. A worker
  claims one step using a skip-locked transaction. Each finish must match
  the unexpired 30-second lease. Recheck every required grant at claim and completion.
  A successful step commits its checkpoint and event together. Expired leases
  consume attempts. Retry exceptions up to the configured limit. Domain
  rejection is terminal. This is at-least-once execution. Keep handlers
  deterministic or independently deduplicate external effects.
- The private event table is a transactional outbox. Consumers use event IDs
  for deduplication. There is no required external broker.

## One typed operation across protocols

An operation's OCaml declaration remains the single semantic source: named
input, output and domain-error types, plus one handler. `[@@execution Durable]`
changes the invocation protocol, not the domain function. Internally a durable
invocation has three typed outcomes: still pending with an operation-scoped run
reference, completed with the declared output or domain error, or failed with
an infrastructure error. The generated adapters expose that same algebra in
each protocol's idiom; no adapter invents a second function or result schema.

| Protocol | Submit | Resume the same operation | Observable outcome |
| --- | --- | --- | --- |
| HTTP | `POST /<operation>` with domain input and `Idempotency-Key` | `GET /<operation>?run_id=...`, using the run monitor URI from `Location` | `202` while pending, `200` with the declared output when complete, `422` with the declared domain error when rejected |
| MCP | Call the operation tool with its submit case | Call the same tool with its resume case and run ID | `structuredContent` is a typed `Pending`, `Completed`, `Rejected`, or `Declined` case; infrastructure failures remain MCP errors |
| gRPC | Call the operation RPC with its submit request case | Call the same RPC with its resume request case and run ID | A protobuf `oneof` response selects `Pending`, the declared output, a declared domain error, or `Declined`; infrastructure failures use gRPC status |

HTTP uses the standard `202 Accepted` status and a `Location` URI for the
operation-scoped monitor. The pending response carries no domain output. A
completed `200` body is the operation's output shape. MCP has no HTTP status
line, so its tool output explicitly tags the pending and terminal cases. gRPC
uses Protobuf `oneof` fields for submit/resume requests and pending/completed/
rejected/declined responses. These wire shapes differ because the protocols differ;
their typed meanings are generated from the same operation entry.

The run reference is invocation context, not a field in the business input.
The initial submission's idempotency key is also invocation context and is
distinct from the returned run reference. Resume verifies the run's owner and
operation before exposing any state or output. Pending is an ordinary outcome,
not an exception or protocol error. The generated OCaml API uses variants to
make that outcome explicit; effects and exceptions are not used to smuggle a
run ID out of a typed function.

The build generates each non-stream operation's HTTP/OpenAPI contract, MCP
tool schemas, protobuf messages and service declarations, and OCaml client
bindings. Stream functions remain HTTP NDJSON operations. The
application author writes the typed operation once. Generated transport code
handles request variants, run lookup, typed response encoding, and domain
error decoding. Generic long-running-operation APIs can be added as optional
transport conveniences, but do not replace operation-specific typed calls.

## Optional integrations

The runtime can emit OTLP HTTP spans without request bodies or credentials.
A model may select a single explicitly opted-in immediate operation, subject
to the same authorization and input checks. A local model service is optional.
UF 0.5 keeps these adapters as source modules in the generated
executable. Independent packages, recurring schedules, arbitrary workflow
graphs, distributed cancellation, production identity and key rotation are
future work.

## Local desktop distribution

    uf build → .uf/desktop.mcpb → desktop stdio → loopback POST /mcp
        → existing UF authorization → visible tools → normal invocation
    uf bundle --node FILE NAME → .uf/desktop.mcpb → standalone Node stdio

The driver owns the archive and manifest. A successful UF build writes a
two-file desktop extension without an installer, network call or server start.
Discovery happens at runtime so a caller sees only authorized tools. The
desktop host supplies a sensitive bearer setting and a loopback port. Failed
authorization, redirects and transport errors never retry an invocation or
expose its payload. The Node adapter uses only built-ins. No project code,
access key, tool catalog or credentials go in the automatic bundle.

For a pre-existing local stdio server, the explicit packaging command uses
the same archive writer and embeds exactly one supplied self-contained Node
entry point. Trust and inspect that file before packaging. Neither mode
updates client settings or publishes anything. Check the archive allowlist,
real discovery under distinct scopes, invocation and failure recovery.

## Event delivery

[The topic adapter](docs/events.md) reuses durable enqueue, claim and completion.
An ordered lane and a transactional output hook belong to the job core; saved
subscriptions, publications and delivery links belong to the adapter. Publication
creates normal jobs atomically. There is no second execution engine or router.


## Placement and observation

A queue is a field on existing runs, workflow tasks and subscriptions. Claims and
aggregate queue metrics share the dispatch rules, including leases, map widths
and ordered lanes. The workflow coordinator records prerequisites and releases
its worker; matching workers execute tasks and make the continuation runnable.
External infrastructure owns worker provisioning and scaling. See [queues](docs/queues.md).

Optional [OTel tracing](docs/telemetry.md) observes the existing invocation and
attempt boundaries. Context is stored with accepted runs, tasks and publications;
completed task attempts supply links for workflow fan-in. Telemetry export is
bounded, best effort and outside the job transaction. Trace availability never
decides job acceptance, retry or completion.
