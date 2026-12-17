# Universal Functions design

A developer declares a typed function, a description and a scope. The compiler
produces one operation with a stable ID. Each adapter derives its own public
contract. The smallest app stays a single file and needs no database or model.

    typed declaration or locked RPC → operation registry
        → exposure ∩ signed scopes ∩ live subject grants
            → immediate result | stream | durable submission
                → leased step → checkpoint → next step or terminal result

## One local contract

Start with the behavior a local caller needs. An Lwt promise resolves to a
result, a sequence yields items, and a durable submission returns a handle
that survives process exit. Serving the build adds no second declaration.
The [local runner](runtime/local.ml), HTTP handler, MCP adapter and model
selector share [Invoke.call](runtime/invoke.ml). Each adapter translates
credentials, arguments and execution controls into that call. Only the
worker invokes deferred handlers. Calling the raw OCaml function directly
remains useful for fast domain tests.

The [CLI](runtime/cli.py) derives commands, typed flags and help from the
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

## Visibility and authority

Ordinary OCaml helpers stay private. Public is the compatible default for
marked functions and still requires a verified bearer. Internal operations
can be named by workflows. Exclude them from public catalogs, generated
clients, OpenAPI, MCP, model tools and direct routes. Http excludes MCP and model tools.
A direct OCaml call remains trusted code. Only the runtime dispatch boundary
applies grants. Keep the role, identity and grant checks out of model output.

## Execution contracts

- Immediate accepts synchronous results and Lwt promises. Both resolve to one checked record.
- Stream produces a lazy sequence of records over HTTP NDJSON, one record
  per line. Validate before each write. Disconnect or generator failure ends
  the stream. No replay or automatic buffering into an MCP response.
- Durable queues one native invocation. Scheduled adds a one-time UTC due
  time. Workflow chains named internal immediate operations, each transforming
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

## Optional integrations

The runtime can emit OTLP HTTP spans without request bodies or credentials.
A model may select a single explicitly opted-in immediate operation, subject
to the same authorization and input checks. A local model service is optional.
UF 0.4 keeps these adapters as source modules in the generated
executable. Independent packages, recurring schedules, arbitrary workflow
graphs, distributed cancellation, production identity and key rotation are
future work.
