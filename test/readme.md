# UF contract tests

The core test harness and fixtures are OCaml. They build disposable UF projects
and test observable behavior through the CLI, HTTP, MCP, gRPC and PostgreSQL.
No Node or Python is required for the core gate.

The optional Recollect adapter suite uses Docker and a Recollect executable
supporting request-bound append receipts. Set `UF_RECOLLECT_BIN` to that binary
(or put `recollectd` on PATH), then run `./test/run recollect`. It starts an
isolated destination and exercises real topic delivery, commit-before-response
loss, automatic/manual retries, conflicts and malformed acknowledgements. The
ordinary test groups do not require Recollect.

After `./uf setup`, use the same opam switch and install `protoc` and OpenSSL:

```sh
./test/run local         # no Docker
./test/run integration   # disposable Docker Compose databases
./test/run               # both groups
./test/run queues        # one suite
./test/run keycloak      # optional real issuer; Docker required
```

The runner retains the selected opam switch across temporary directories.
Every suite runs in a separate process. Databases, worker processes and temporary
projects are owned by the suite and cleaned up on completion or failure.

| Suite | Distinct contract |
| --- | --- |
| contracts | Cold project, CLI name collisions, protobuf compatibility/tombstones, file permissions and diagnostics |
| policies | Cumulative scopes, shared pools, stream/timeout slot retention, invalid overrides and policy drift |
| oidc | Real signed access tokens, claim validation, rotation and trusted metadata |
| limits | Malformed input, fixed/chunked body bounds, redaction, admission before effects, real timeout, worker recovery and graceful shutdown |
| grpc | Encoded/decoded size limits, shared pool and request admission, recovery |
| execution | Compiled OCaml consumer, transport parity, idempotency race, ownership, approval/checkpoints, leases/retries and deployment compatibility |
| visibility | Protocol profiles plus per-user grants, anonymous discovery, invalid credentials and revocation |
| workflows | Typed composition, ordered fan-in, stale leases, concurrent planner snapshots, bounded maps, distributed workers and recovery |
| events | Publication deduplication, schema reapply, fan-out, atomic completion, competing pools, skip/retry, revocation and shutdown |
| pipelines | Typed composition, bounded preview, transactional output batches and idempotent redelivery |
| queues | Placement, runnable/active/cleanup metrics, map width, scheduled/approval/lane eligibility, scaler permissions and lost workers |
| telemetry | Trace context through transports, jobs, DAG joins, topic chains and retries; metrics, redaction and exporter failure |

## What was pruned

- Combined standalone smoke, CLI and protobuf checks into `contracts`. Removed
  repeated bank business examples from the infrastructure gate; their examples
  and application checks remain available.
- Reduced the submission race from 100 requests to 16 concurrent requests. It
  still verifies one persisted run and one execution; this is a correctness
  check, not a throughput benchmark.
- Removed generated-source substring checks and repeated catalog/happy-path
  assertions where compiled clients or protocol behavior cover the contract.
- Removed the duplicate workflow sample run before the topology tests and
  repeated success assertions after equivalent completion checks.
- Reused one fixture/process/HTTP helper module instead of copying setup into
  each suite. Durable invariants still have separate SQL and worker checks
  where those exercise different enforcement boundaries.
- Moved TypeScript and desktop adapters to optional examples. Their language
  runtimes are not prerequisites for testing UF's core.

The reduced suites were also run against two deliberately faulty, isolated copies:
accepting any required scope instead of all, and allowing a worker to claim from
the wrong queue. The policy and queue suites rejected those faults respectively.

There is no blanket assertion-count target. Keep a test when it detects a
specific regression that the remaining checks would miss. A schema reapply
check is not a historical release-to-release migration guarantee.

The independent protobuf compiler checks wire encoding; the gRPC helper uses
UF's installed HTTP/2 libraries. Its writer flushes before ending a large
request and recognizes both initial-header and trailer gRPC status.

## Optional consumers

- [TypeScript](../examples/platform/typescript-consumer/readme.md): typed client
  compilation and live HTTP submit/resume, plus retry/cancellation behavior.
- [Desktop](../examples/desktop/readme.md): generated bundle and Node stdio adapter.
- `UF_BIN="$PWD/_build/uf-bootstrap" test/native.sh`: an installed/native driver
  with a fresh cache and a restricted PATH.
