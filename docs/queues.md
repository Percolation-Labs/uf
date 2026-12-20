# Queue placement and external scaling

Queues select workers for durable work. They do not create a second executor,
start infrastructure or change a workflow's dependencies. A queue name is a
placement contract, such as `cpu`, `gpu` or `network`; deployment configuration
supplies those resources. Ordinary immediate calls still execute in their caller's
runtime. A queue declaration takes effect for durable runs and workflow tasks.

```ocaml
let%universal embed : document -> (embedding, string) result = embed_document
[@@description "Embed one document."]
[@@exposure Internal]
[@@queue "gpu"]

let%workflow index : document -> receipt Workflow.t =
 fun document -> let* vector = embed document in save vector
[@@description "Embed, then save."]
[@@queue "control"]
```

The example assumes the named types and internal `save` step are declared earlier.
The workflow planner uses `control`, `embed` uses `gpu`, and `save` uses its own
queue (default `default`). Each queued task retains its input, lease, attempts
and result in the existing tables. Completion makes the coordinator runnable
again; a worker slot is not held while waiting for prerequisites.

Use `[@@queue "name"]` per function, or `Policy.queue "name"` in an inherited
policy. A more local queue overrides the inherited one. Names contain 1–64
lowercase letters, digits, dots, underscores or hyphens. Existing work defaults
to `default`. Legacy `[@@steps]` chains require one queue; use typed workflows
when steps need different workers. Topic subscriptions also persist their
consumer's queue at explicit activation. Pure pipeline callbacks stay in one job.

```sh
uf worker --queue control
# Separate processes or deployments:
uf worker --queue gpu
uf worker --queue default
```

`uf worker --once --queue NAME` performs one claim. `uf serve --consumers 2
--queue cpu` embeds two consumers for that queue. Workers use the same compiled
application build and database. Queue selection is not an authorisation boundary
or a mechanism to distribute different subsets of handlers: workers still hold
service credentials and the whole application. Per-process `Pool` limits remain
separate from placement. Map widths are enforced by PostgreSQL across workers.

## Topics, work queues and pools

A topic is a typed publication contract. A subscription turns each retained event
into a delivery job on the consumer's selected work queue. Several subscriptions
can use different queues; several topics and workflow tasks can share one queue.
A work queue is the durable backlog and routing name, not a subscriber or worker.
It does not guarantee strict FIFO completion. Ordered topic lanes are separate.

A worker pool is a deployment group of processes claiming that work queue. On
Kubernetes, a Deployment typically runs the compiled workers in pods, and KEDA
scales its replicas from queue demand. Queue state stays in PostgreSQL when the
replica count changes. The coordinator queue also needs a worker pool.

`Pool.named` is different: it limits concurrency/resources within one process.
Map width limits task concurrency in one workflow across processes. Replica count
controls how many worker processes exist. Keep these three controls distinct.

The queue field and indexes reuse existing run/task storage. Claims and metrics
share eligibility rules; short claim transactions use row locks and SKIP LOCKED,
and handlers run outside those transactions. Graph claims serialize briefly on
the parent run to enforce map limits. Query cost, contention and processing
throughput need measurement under production load; functional tests are not a
throughput benchmark.

## Workers consume; external infrastructure manages their lifetime

The intended lifecycle is work arrival, worker activation, consumption and
scale-down. A running worker claims eligible work, executes it, records the
outcome and immediately attempts the next claim. While work is available it
drains the queue. Durable requests remain saved independently of worker replicas.

Only an empty claim introduces a brief sleep before another attempt. With
scale-to-zero configured, this idle phase normally bridges the delay until KEDA
or another external controller removes idle replicas. The scaler independently
samples queue demand. UF does not terminate workers on empty claims: cooldowns,
minimum replicas and fixed deployments can keep them idle longer. Configure that
lifetime deliberately; indefinite empty-queue polling is not the intended
autoscaled operating model.

## Metrics reflect eligible work

```sh
uf queue-stats --queue gpu
uf observe --once --queue gpu  # export a metric snapshot to an OTLP collector
uf observe --queue gpu         # export every 15 seconds; no job execution
```

`observe` requires `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT` or
`OTEL_EXPORTER_OTLP_ENDPOINT`. Use one observer per build/queue for one gauge
series. It is optional; a scaler can query PostgreSQL directly without OTel.

`uf.queue_metrics(BUILD, QUEUE)` always returns one row:

| Field | Meaning |
| --- | --- |
| runnable | Currently eligible claim candidates, including recoverable expired leases. |
| running | Unexpired run or task leases; a workflow merely waiting for children is not running work. |
| cleanup | Eligible claims that will record revocation or retry exhaustion instead of executing a handler. |
| oldest_wait_seconds | Age since the oldest runnable candidate became due; zero when none are runnable. |

Claims and metrics share the `uf.dispatch` eligibility view. Future scheduled
work, pending approval, later positions in an ordered subscription and blocked
workflow continuations do not count as runnable. A map's available slots limit
its eligible queued candidates per queue. Workers from different queues still
compete for the shared map limit; snapshots are not reservations. Failed,
completed and cancelled work does not create demand.

Use runnable + running + cleanup for scaling demand. Including active leases
avoids scale-to-zero simply because workers have claimed every task. Cleanup
allows a scaled-to-zero deployment to wake and settle revoked or exhausted work.
Scale-down still needs graceful shutdown and idempotent external effects:
metrics cannot prevent Kubernetes from terminating a particular busy pod.

## KEDA owns scaling

The [KEDA PostgreSQL scaler](https://keda.sh/docs/2.21/scalers/postgresql/)
accepts a query returning one numeric value. The
[ScaledObject example](../examples/queues/scaledobject.yaml) uses:

```sql
SELECT runnable + running + cleanup
FROM uf.queue_metrics('REPLACE_WITH_BUILD', 'cpu');
```

Replace the build literal with `.uf/events.json`'s `build` field. Configure a
separate Deployment and ScaledObject for each queue/build that must run. The
coordinator queue needs its own worker deployment too. Do not combine old and
new build demand: new workers cannot execute old work. Retain old deployments
until their builds drain. Configure each deployment's CPU/memory/GPU requests
and give worker termination enough time for the existing shutdown drain.

Provision a dedicated PostgreSQL login and grant it only the `uf_metrics` role.
That role can execute the aggregate function but cannot read job payloads,
claim jobs or mutate tables. Supply its connection string through a Kubernetes
Secret referenced by `UF_METRICS_DATABASE_URL` in the scale target. UF does not
create the login, hold scaler passwords or call the Kubernetes API.

Apply the current `platform.sql` and then `topics.sql` with workers stopped.
The migration preserves existing jobs, defaults old rows to `default`, and
keeps one-argument claims and older completion calls working. Queue placement
is part of the frozen build contract. `test/queues.py` exercises dispatch,
metrics, schedules, approvals, topic lanes, recovery and the read-only role.
The KEDA manifest is an integration example; the test does not start Kubernetes.
