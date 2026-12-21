# Topics on the durable job core

Topics are submission destinations. A subscription turns each new publication
into an ordinary durable UF job. Workers use the same claim, lease, retry,
authorization and completion paths as directly submitted jobs.

## Run the example

```sh
uf init --events payments
cd payments
uf key
docker compose up -d --wait
uf build
uf subscriptions activate --subject consumer
export UF_TOKEN="$(uf token sam)"
uf serve --consumers 4
```

In another terminal in the same project, set `UF_TOKEN` and submit a payment:

```sh
export UF_TOKEN="$(uf token sam)"
uf submit --topic payments.received --idempotency-key payment-123 \
  --input '{"payment_id":"payment-123","cents":12000}'
uf subscriptions
```

The example has two independent subscribers: `ledger.record` and `audit.record`.
The former validates the payment and emits `payments.recorded`. It is a contract
example, not a banking ledger implementation. Supply an idempotent application
adapter for a real external ledger.

`uf serve` defaults to **zero consumers**. `--consumers N` starts 0–32 workers
inside the server process. Existing `uf worker` processes can consume the same
queue concurrently. There is no separate event router or broker to run.

To retain typed publications as entity history, use the
[Recollect subscriber adapter](recollect.md). It reuses these delivery jobs and
their retry identity rather than introducing another queue.

## Typed declarations

```ocaml
type payment = { payment_id : string; cents : int }
[@@topic "payments.received"]
[@@version 1]
```

This declares `payment_topic : payment Topic.t` and generates `publish_payment`.
The ordinary UF adapters publish that operation. For example, HTTP accepts
`POST /publish_payment` with the payment body and `Idempotency-Key` header. MCP
accepts the payment fields plus `idempotency_key`. gRPC uses the generated
submission envelope. Generated TypeScript clients accept `{submit, key}`;
generated OCaml clients take `~post ~key`, where `post ~key path json` supplies
the authenticated HTTP transport and returns the successful JSON response.

Topic publishers inherit the surrounding policy, including protocol profiles
and resource limits, and require `topic:payments.received:publish` plus inherited
grants. Signed user scopes and live database grants both apply. Anonymous
protocol discovery remains metadata-only. `uf topics` is local build inspection.

```ocaml
let%universal record : payment -> (recorded, string) result = Ledger.record
[@@description "Record a payment."]
[@@execution Durable]
[@@scope "ledger:write"]
[@@subscribe payment_topic]
[@@subscription "ledger.record"]
[@@emit recorded_topic]
```

The compiler unifies topic and handler payload types. Build validation rejects
conflicting topic contracts, duplicate subscriptions, publication cycles and
subscriptions on scheduled, workflow, immediate or HTTP-streaming operations.
The build writes `.uf/events.json` for all topic and subscription contracts,
including private handlers. Keep a release copy and use `uf diff old-events.json`
to check it before activation.

A registered topic contract is immutable in this increment: use a new wire name
for a changed version or schema.

Subscriptions cannot use legacy steps or approval. `[@@emit]` is optional; it
requires a subscribed durable handler and a matching success type.

A direct call to `record` still submits an ordinary job. It does not fabricate
an event, advance a subscription or emit a subscribed result.

## Durable guarantees

**EVENT-1 — publication.** A successful receipt identifies a committed event,
not completion by any consumer. The same producer, topic, version and key with
the same payload returns the original receipt. Conflicting key reuse returns
409. The event and all active subscriber jobs commit together. A new subscriber
starts after the latest committed publication; activation is serialized with
publishing. Worker replicas never add logical recipients.

**JOB-LANE-1 — ordering.** Each subscription owns one durable job lane. A worker
can claim only the next ordinal after that lane's completed position. Creation
of a job does not acknowledge it. Each topic has one ordered partition in this
version. A locked transactional counter assigns positions; allocation and commit
cannot be observed in different orders.

**JOB-COMMIT-1 — completion.** Completion checks the current lease and live
consumer grants. Success, an optional output publication with its subscriber
jobs, and the completed lane position share one transaction. An invalid output
or failed transaction advances nothing. Emissions have a stable delivery key
and source-event cause. A stale lease cannot commit an output or result.

**EVENT-2 — authority.** Activation pins a service subject, required grants and
build to each subscription. Delivery jobs use that configured identity, never
the publisher's credentials. The service subject has no login-token lifetime;
live grants are checked on claim and completion. Revocation parks affected
work. Emitting a topic also requires its publication grant.

**JOB-POOL-1 — lifecycle.** Consumers poll for eligible jobs and back off on
transient dependency failures. No notification service is required. SIGINT or
SIGTERM stops new claims and allows in-flight jobs to finish for up to 35 seconds.
Unfinished jobs retain their database leases for expiry/recovery. Consumer count
is separate from HTTP request admission; synchronous consumers and requests
share the existing four-slot blocking pool. Capacity refusals requeue the job
without spending its execution retry budget. Existing 30-second job leases still
apply: bound downstream calls and handler work accordingly.

## Inspect and resolve

`uf subscriptions` shows each subscription's build, consumer subject, completed
position, lag and next job, including its failure. A rejection or exhausted
retry parks that head job. An output rejected by the topic boundary parks the
job as `output_rejected` without stopping the consumer pool. Other subscriptions continue.

```sh
uf retry RUN_ID  # retry the same parked job after repairing the cause
uf skip RUN_ID   # explicitly acknowledge the failure and release the next job
```

These are operator commands using the local durable service credentials, like
`uf worker` and `uf approve`; they are not public user endpoints. Retry preserves
job identity and input while renewing its attempt budget. Skip is recorded in
job history. Retrying a skipped job is refused.

Activation is explicit and repeatable for the same build. Redeployment with
outstanding work is refused: drain or resolve jobs using their original worker,
then activate the new build. Changing a subscription's source, operation or
subject in place is refused. To remove one, drain it and run
`uf subscriptions retire NAME` before deploying a manifest without it. Retired
identities cannot be silently reactivated; use a new subscription name.

## Storage and bounds

Install `examples/platform/platform.sql` followed by
`examples/platform/topics.sql` as the schema owner. Both can be reapplied and
notify PostgREST to reload its schema. Apply both files in that order when
upgrading. Stop consumers while applying the schema files; the core file installs the fail-closed completion hook which the
topic adapter supplies. Back up the database before an upgrade. Existing run IDs,
results and leases are preserved, including compatibility with four-argument
completion callers. One UF application owns each database schema.

Publications use `uf.publications`; `uf.events` remains private run history.
The initial bounds are 8 KiB per encoded publication, 128 subscribers per topic
and 4,096 outstanding positions per active subscription. Full lanes reject a
new publication atomically with 503. No automatic event retention or deletion
runs: provision and monitor storage. No ordered partition resizing, routing keys,
replay generations or keyed state are implemented yet.

Handler execution remains at least once. A crash after an external effect can
repeat that effect. Deduplicate using the application event identity or reconcile
it before retrying; a database completion transaction cannot make a remote API
exactly once.

Run `./test/run events` with Docker to exercise these contracts. The existing
execution, workflow and hardening suites continue to cover the shared core.


## Pure pipelines

A pipeline transforms one topic input into zero or more outputs using one ordinary
subscription job. There are no intermediate queues or worker pools. The completion
transaction appends every output and advances the input checkpoint together;
a failed completion commits neither. Output order follows the list order, with
stable delivery-and-index idempotency keys. Filtering everything out still
completes the input. Redelivery reruns the transformations.

```ocaml
let%stream flag_large_payments =
  Event_stream.(
    from payment_topic
    |> filter (fun p -> p.cents >= 100_000)
    |> map (fun p -> { payment_ref = p.payment_id; reason = "Large payment" })
    |> publish review_topic)
[@@subscription "review.large-payments"]
[@@scope "review:write"]
```

`from` and `publish` use typed topic descriptors. `map`, `filter`, `filter_map`
and `flat_map` compose ordinary OCaml functions, with compiler checks at each
boundary. `flat_map` returns a list; `filter_map` returns an option. Both topics
must be declared in the application, and topic cycles are rejected at build time.
`publish` declares the destination; constructing a pipeline does not publish.

Callbacks must be deterministic and free of I/O. OCaml does not enforce purity,
and callbacks can still allocate or loop before returning. Each stage is limited
to 128 values; encoded output payloads are limited to 8 KiB each and 64 KiB total.
The worker checks compact JSON sizes; PostgreSQL also checks its JSON text sizes,
which can be slightly larger. The database is the final guard. A callback error
or exceeded budget rejects the whole input and parks its delivery for resolution.
These are intentionally small per-input transformations, not bulk analytics.

Pipeline operations are internal. The consumer needs both the pipeline scope
(default `pipeline:SUBSCRIPTION`) and its destination publisher grant. Existing
policy, security, pool, timeout, input-size and retry settings apply; execution is
always durable. Only the publisher operations are protocol entry points.

Run the complete [example](../examples/pipelines/functions.ml):

```sh
uf init --pipelines review
cd review
uf key
uf build
uf preview flag_large_payments --input '{"payment_id":"p1","cents":120000}'
# {"outputs":[{"payment_ref":"p1","reason":"Large payment"}]}
docker compose up -d --wait
export UF_TOKEN=$(uf token)
uf subscriptions activate --subject consumer
uf submit --topic payments.received --idempotency-key p1 \
  --input '{"payment_id":"p1","cents":120000}'
uf worker --once
uf subscriptions
```

Preview runs the compiled transformations locally without a database, token,
publication or checkpoint change. It is trusted-code evaluation, not a sandbox:
a callback that violates the no-I/O contract can still have effects. Native code
can call `Event_stream.preview pipeline json` to get a result containing the
ordered output list. Use `uf serve --consumers N` for a listening consumer pool.

Run `./test/run pipelines` with Docker to check preview, typed composition,
batch bounds, rollback, output order and repeated completion.
