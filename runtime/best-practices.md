# Running reliable Universal Functions

Use this guide when writing a function, reviewing a runtime change or preparing a release.
The default limits below apply per `uf serve` process. They are starting values for a
small loopback service. Measure with your own payloads and downstream latency before
changing them.

## 1. Keep the function small and explicit

- Keep OCaml's type and module boundaries as the internal design guide: model
  expected outcomes with result types and variants, keep effects at explicit
  boundaries, and make invalid states hard to represent. Adapt those ideas to
  each transport's established conventions. Define each operation once as a
  typed UF; generate the HTTP, MCP, gRPC, CLI and client boilerplate from that
  declaration instead of maintaining transport-specific business functions.
- Give each operation a stable ID. Keep helpers private. Use a typed error for an
  expected business refusal. An unexpected exception is an execution failure.
- Prefer immutable inputs and outputs. Keep mutable state local to a call. Concurrent
  requests can enter the same synchronous function from different threads.
- Write blocking code as a synchronous function. UF runs it on a bounded thread pool
  when serving HTTP, MCP or gRPC. A function returning `Lwt.t` must yield while waiting.
  Wrapping a blocking call in `Lwt.return` still blocks the server.
- Keep lazy `Seq.t` producers independent of thread-local state. Each pull can run
  on a different thread. Use a finite sequence and keep each row small.
- A direct OCaml call runs in the caller's context. CLI calls and durable steps
  execute in their own process context. The server deadline applies only when serving. Explicit policy limits also apply to CLI calls and worker steps.

The [Lwt thread pool documentation](https://ocsigen.org/lwt/latest/api/Lwt_preemptive)
explains which operations can run safely on detached threads. This model keeps
blocking waits off the event loop. It offers no process isolation, hard CPU quotas
or guarantee of parallel execution for CPU-heavy OCaml code.

## 2. Set the defaults once

Keep shared decisions in [policies.ml](../examples/policies/policies.ml).
Use a small project default for requirements every entry point shares,
then narrow individual modules or functions. Put the default before the
first operation. The [finance example](../examples/policies/functions.ml)
illustrates both levels.

| Design decision | Review check |
| --- | --- |
| Project access | Verify the default also applies to every mounted RPC. |
| Module access | Remove one grant at a time. Discovery must hide the function and invocation must fail. |
| Private steps | Check the union of workflow grants and the live grant for each step. |
| Shared dependencies | Bind one `Pool.named` value per bottleneck. Select the same value in each consumer. |
| Function overrides | Lower the timeout or argument budget for cheaper calls. Try an invalid increase during review. |
| Deployments | Compare `uf diff` against the previous catalog. Drain jobs with their original build. |

Use stable, case-sensitive grants. A caller needs every grant, in any order.
For the database capability map, store each operation's own grants in sorted
order separated by one space. The [bank example](../examples/bank/init.sql)
checks all grant tokens before returning a capability. A direct OCaml call
bypasses the adapters. Keep helper functions private and apply the necessary
grants to the entry point that calls them.

Size a shared pool against downstream capacity across all replicas. For
example, two server processes with a pool of three can admit six calls.
Independent CLI and worker processes add their own load. Pool limits are
ceilings. A four-slot pool still competes for the four global synchronous
handler slots. Acquiring a second pool never releases the first one.
Submission and worker execution are separate admissions. An active stream
holds capacity until its producer finishes, including outstanding detached work.

Keep policy values deterministic. UF snapshots effective security and resource
settings at build time and refuses to start on drift. A build failure leaves
the previous binary available. Ensure obsolete binaries stop serving when
tightening access. Only the current database grants can revoke access live
in the supplied database examples.

Read [OAuth scope syntax](https://www.rfc-editor.org/rfc/rfc6749.html#section-3.3)
and [OWASP authorization guidance](https://cheatsheetseries.owasp.org/cheatsheets/Authorization_Cheat_Sheet.html#deny-by-default).
UF's all-grants rule and canonical database format are local decisions.

## 3. Bound work before accepting more

The defaults live in [limits.ml](limits.ml) and [main.ml](main.ml).

| Boundary | Default | Behavior at the boundary |
| --- | ---: | --- |
| Authenticated routes, including authentication and body reads | 32 active requests | Reject excess requests with HTTP 503 |
| Synchronous handler calls | 4 active | Reject excess work before entering the handler |
| NDJSON responses | 4 active streams, 4 concurrent pulls | Separate capacity for generating rows |
| POST body, including MCP envelope | 1 MiB | Count incoming chunks and return 413 on overflow |
| JSON result or individual NDJSON line | 4 MiB | Check after encoding, before writing |
| PostgREST and model responses | 4 MiB | Count bytes while reading |
| HTTP request through response creation | 30 seconds | Return 503 on deadline |
| NDJSON production after response creation | 30 seconds | Interrupt the stream |
| gRPC operation input / encoded result | 1 MiB / 4 MiB | Reject with `RESOURCE_EXHAUSTED` |
| gRPC operation execution | 32 active requests, 30 seconds | Admit before invoking; report `RESOURCE_EXHAUSTED` or `DEADLINE_EXCEEDED` |
| Each PostgREST round trip | 5 seconds | Report a dependency timeout |

The request gate releases when the handler returns a response. Streams have a
separate lifetime. Discovery documents and static HTML have separate serving paths
from function results. These limits do not bound allocations inside a handler,
the memory needed to encode its output, open sockets or HTTP headers. gRPC
message checks run after the transport has assembled the message; they do not
bound HTTP/2 frame buffering. Put connection, header and transport body limits
on a gateway when exposing either loopback listener to a network.

A timed-out synchronous call keeps its slot until it actually returns. Never
assume a timeout canceled a payment, email or other side effect. Set shorter
timeouts on downstream calls and retain capacity for recovery. If all four
threads hang indefinitely, replace the process. A supervisor should enforce
the final shutdown deadline.

See [Google SRE on overload](https://sre.google/sre-book/handling-overload/)
and [Lwt cancellation semantics](https://ocsigen.org/lwt/latest/api/Lwt#VALprotected).

## 4. Keep failures predictable

Reject invalid UTF-8, duplicate JSON keys at any level, non-finite numbers and
values nested more than 64 levels below the root. UF checks the nesting depth
after parsing. The byte budget applies while reading HTTP input. The JSON checks
also apply to `uf call` and model-selected arguments.

| Observation | Caller action |
| --- | --- |
| 400, 413 or 422 | Correct the input. Inspect a declared business error before trying again. |
| 401 or 403 | Check the token and current grants. Avoid a retry loop. |
| 409 on submission | Check whether the same key was used with a different input, schedule or build. |
| 500 | Investigate handler failure or excessive output. Keep exception text out of responses. |
| 502, 503 or 504 | Inspect dependencies and capacity. Retry only when repeating the operation is safe. |

MCP callers must check the transport status and the tool's `isError` flag.
Once NDJSON headers have been sent, a failure can leave the consumer with a
prefix of the result. Check expected counts or application-level completeness
before committing downstream effects. Avoid logging tokens, arguments and results.

The status guidance follows [HTTP semantics](https://www.rfc-editor.org/rfc/rfc9110.html#section-15).
[JSON interoperability guidance](https://www.rfc-editor.org/rfc/rfc8259.html#section-4)
explains why duplicate names are ambiguous.

## 5. Separate submission, execution and recovery

1. Generate one idempotency key per logical submission. Persist it before sending.
   If the response is lost, repeat the same operation, identity, key, arguments,
   schedule and build. Record the returned run ID.
2. Handle repeated execution independently. A database lease fences the completion
   record. It cannot undo an external write. Pass a stable business key to the
   destination or enforce uniqueness there before declaring `[@@idempotent]`.
3. Keep each step comfortably below its 30-second lease and the original token
   expiry, including the final database call. The database checks grants again
   at claim and completion. Late completion loses its lease.
4. Keep the old worker binary running until its build's jobs drain. Rebuilding
   after a runtime source change produces a new fingerprint.

[Continuous workers](poll.ml) back off after transient dependency failures.
The delay starts between 250 and 500 ms. Its upper bound doubles to 15 seconds,
with jitter on every failure. A successful poll resets the delay. The worker
resumes polling without replaying an uncertain finish. A stale finish receives
409 and is discarded. A refused claim stops the worker on 401 or 403.
`uf worker --once` returns failures to its caller.

Send SIGTERM or SIGINT for a graceful worker stop. Allow the in-flight poll,
step and completion to finish. A claim already in flight can still return a job.
If a forced stop interrupts a step, recovery follows the database lease and
retry policy. Review [jobs.ml](jobs.ml) and the
[transactional queue](../examples/platform/platform.sql) together.

See [AWS on retry safety and jitter](https://aws.amazon.com/builders-library/timeouts-retries-and-backoff-with-jitter/)
and [Google Cloud on idempotent functions](https://docs.cloud.google.com/run/docs/tips/functions-best-practices#write_idempotent_functions).

### Checkpoint the effect and keep the wiring pure

Treat a `let%workflow` body as code that can execute many times. Record every
external observation in a durable step. Branch on that recorded value.
An action requiring a human decision can use the existing run-level approval.
The planner does not persist arbitrary local variables. Reusing a task key
with a different operation, input, map group or dependency list fails the run.

For a strict join, test one rejected child and assert the reducer never runs.
For a partial join, check the rejected positions and the exact total.
Complete siblings in reverse order. Expire a live lease and try to commit
from its old owner. Complete a sibling between a planner's read and write.
The next plan must include that completion. These are different failure cases.

The [PostgreSQL example](../examples/platform/platform.sql) locks the parent
before a task transition and records each state change in the same transaction.
The [workflow test](../test/workflows.ml) exercises these races. Microsoft's
[pg_durable](https://github.com/microsoft/pg_durable) provides a useful comparison
for checkpointing and parallel work. UF runs OCaml steps in its own workers.

## 6. Verify every change at the failure boundary

Run these from the repository root after setting up the OCaml switch.
The core checks use OCaml, `protoc` and OpenSSL. Database suites also need Docker
Compose. Run `./test/run local` or `./test/run integration`; `./test/run` runs both.
The [test guide](../test/readme.md) explains the coverage and pruning decisions.
The [CI workflow](../.github/workflows/check.yml) records the selected tool versions.
TypeScript and desktop consumers are optional examples, outside the core gate.

| Check | Evidence |
| --- | --- |
| `./uf --version` then `UF_BIN="$PWD/_build/uf-bootstrap" test/native.sh` | Clean project, no Python or Node on PATH, build, call, check and diff |
| `./test/run policies` | Cumulative grants, exposure, pool contention, streaming, timeout retention, invalid overrides, mounted defaults and startup drift |
| `./test/run limits` | Dropped connection, HTTP 503, stale finish, shutdown during finish, permanent refusal, malformed input, fixed/chunked body overflow, interrupted stream, saturation, recovery and a real 30-second timeout |
| `./test/run events` with Docker | Publication deduplication, lane ordering, atomic output completion, competing pools and revocation |
| `./test/run workflows` with Docker | Typed wiring, bounded parallel maps, strict and partial joins, retry fencing, concurrent planning, fallback and revocation |
| `./test/run execution` with Docker | 16 concurrent submissions, competing workers, lease recovery, revocation, checkpoints, retry budget and deployment compatibility against the platform fixture |
| `./test/run grpc` | gRPC byte limits, synchronous policy rejection, saturation before handler effects and recovery |
| `./test/run visibility` with Docker | Protocol profiles, anonymous discovery and authenticated visibility across HTTP, MCP and gRPC |
| `./test/run contracts` | Startup, development reload, CLI collisions, protobuf identities and compatibility |
| `./test/run execution` | Separately compiled OCaml consumer and typed deferred outcomes |
| `./test/run oidc` and `./test/run keycloak` with Docker | Key rotation, issuer, audience, token lifetime and real issuer integration |

For each new failure, write the smallest reproducer, assert the observable
outcome and verify that the next valid call succeeds. Update this table and
the relevant generated contract in the same change. When changing capacity,
measure tail latency, memory and rejected calls under representative load.
These regression tests establish behavior under specific failures. They do
not establish a production throughput target.

## 7. Prepare a deployment and a release

The server binds HTTP and gRPC to loopback. For network access, supply a
TLS gateway with connection, header, body and idle-time limits. Admission
limits are per process; size replicas and workers against downstream capacity.
Choose the issuer, audience and grants for the deployment, keep credentials out
of source and logs, and exercise revocation and issuer-key rollover.

Run durable services with supervised workers and a backed-up PostgreSQL
database. Test restoring that database and draining workers from the previous
build before upgrading. Use representative traffic to establish latency,
memory and recovery targets; the regression suite does not establish them.

Use `[@@queue "name"]` to place durable work and start matching workers with
`uf worker --queue name`. Each worker needs the same compiled build and database;
queue names do not isolate credentials or code. Keep the coordinator queue staffed
as well as task queues. Use the aggregate query in [queues](../docs/queues.md) for
external scaling, with a dedicated metrics login and graceful worker termination.

Configure [OpenTelemetry](../docs/telemetry.md) at the server and worker boundary
when you need traces across invocations, attempts, DAG joins and topic deliveries.
Export is bounded and best effort. Keep recovery decisions in durable state,
exclude payloads and credentials from telemetry, and test collector failure without
failing application work. Instrument user-owned outgoing library calls separately.

The runtime pins Lwt 6.1.2: a clean macOS OCaml 5.4.1 switch with Lwt 6.1.4
hangs on an outbound Cohttp request, including its timeout. Keep the pin until
the HTTP and durable quickstarts pass with a replacement version.

For publication, build and test the exact source revision on each advertised
platform, include the root MIT `license` notice, and review dependency notices
for redistributed binaries. The Homebrew formula pins a source commit; advance
that pin to the tested revision when shipping, and retain the notice in its
payload. `runtime/uf.opam` is the runtime dependency manifest used by
`uf setup`, not evidence of publication in the opam registry. Hosted CI must
pass for the selected revision before describing it as a tested release.


For pure topic transformations, use `let%stream` with `Event_stream.from`,
`filter`, `map`, `filter_map`, `flat_map` and a terminal `publish`. Keep callbacks
deterministic and free of I/O: each input is one ordinary durable job and may be
re-evaluated. All output publications and the input checkpoint commit together.
The operation is internal; grant its consumer both the pipeline scope and the
output publisher scope. `uf init --pipelines review` supplies an example, and
`uf preview NAME --input JSON` evaluates trusted local code without persistence.
Keep batches below 128 values per stage, 8 KiB per output and 64 KiB total.
