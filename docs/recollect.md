<p align="center"><img src="logo.svg" alt="Recollect logo" width="72"></p>

# Recollect storage and typed topics

UF integrates with [Recollect (`ufs`)](https://github.com/Percolation-Labs/ufs) in two ways:

1. **Direct stateful functions (`Recollect.Log`)** backed by a project-local `.ufs/` daemon or a
   shared remote Recollect server — no PostgreSQL required.
2. **Durable topic deliveries (`Recollect.record`)** that forward typed UF topic events into
   Recollect entity history via the durable worker queue.

## Local stateful apps (zero Postgres)

Scaffold a working stateful project with:

```sh
uf init --conversations chat
cd chat
uf build
```

Setting `"recollect": "local"` in `uf.json` tells UF to manage a project-local `recollectd`
instance storing data in `.ufs/data` (git-ignored automatically by `uf init`). You can verify
binary resolution with `uf doctor` — UF checks `UF_RECOLLECT_BIN`,
`~/.cache/uf/recollect/<version>/recollectd`, and `PATH` (`brew install percolation-labs/ufs/recollectd`
or `uf setup`).

To point the same functions at a shared server instead of `.ufs/`, set:

```json
{
  "recollect": { "url": "https://recollect.example.com", "namespace": "chat-prod" }
}
```

Supply credentials via `UF_RECOLLECT_TOKEN` in the environment (never in `uf.json`).

### Typed logs with `Recollect.Log`

Define typed logs directly in `functions.ml` (see
[examples/conversations/functions.ml](../examples/conversations/functions.ml) and
[examples/webhooks/functions.ml](../examples/webhooks/functions.ml)):

```ocaml
type message_payload = { body : string } [@@deriving yojson]

let message_log =
  Recollect.Log.define ~name:"messages" ~version:1
    ~encode:message_payload_to_yojson ~decode:message_payload_of_yojson ()
```

Handlers can then read and write without Postgres or topic subscriptions:

- `Recollect.Log.append ?request_id ?expected_rev ?expected_lsn ?valid_from_ms ?valid_to_ms ?refs log ~key value` — append with optional optimistic concurrency (`expected_rev:0L` enforces create-once / webhook deduplication) and graph reference edges.
- `Recollect.Log.pack` + `Recollect.Log.append_batch ~atomic:true items` — commit heterogeneous records atomically across logs.
- `Recollect.Log.latest`, `after`, `before`, `keys` — read current state, paginated history, and key listings.
- `Recollect.Log.graph`, `reconstruct`, `replay` — query `/v1/graph`, bitemporal `/v1/reconstruct`, and `/v1/replay`.

### Managed subprocesses (`uf exec`) and CLI inspection (`uf recollect`)

`uf exec` starts or attaches to the project's local `.ufs/` daemon, injects `UF_RECOLLECT_URL`,
`UF_RECOLLECT_NAMESPACE`, and `UF_RECOLLECT_TOKEN` into the child process, and shuts down cleanly
when done. Add `--serve` to also start `uf serve` for the duration of the command (injecting
`UF_URL` and a local `UF_TOKEN`):

```sh
uf exec --serve -- ./scripts/smoke.sh
```

Apply JSON events (a single event object, an array, or `{"events": [...]}`) or traverse entity
graphs directly from the CLI:

```sh
uf recollect apply events.json
cat events.json | uf recollect apply -
uf recollect graph sensor.temp machine-4 --direction both --depth 2
# optional bitemporal coordinates: --valid-at MS --known-at LSN
```

---

## Typed topics into Recollect (`Recollect.record`)

```text
typed topic → UF durable delivery job → Recollect.record → committed record
                 retry / lease             HTTP               history
```

UF owns publication, subscriber identity, authorization, leases and retries.
Recollect owns entity history and temporal reconstruction. The subscriber uses
the existing durable worker; there is no second queue or scheduler.

## Declare a subscriber

Use the [complete example](../examples/recollect/functions.ml) in a UF project:

```ocaml
type reading = { sensor_id : string; temp_c : int; valid_from_ms : int }
[@@topic "sensors.readings"] [@@version 1]

type stored = { recorded : string }

let%universal remember : reading -> (stored, string) result Lwt.t =
 fun reading ->
  Lwt.map (Result.map (fun () -> { recorded = reading.sensor_id }))
    (Recollect.record reading_topic ~entity_type:"sensor.temp"
       ~key:(fun r -> r.sensor_id)
       ~valid_from:(fun r -> Int64.of_int r.valid_from_ms) reading)
[@@description "Retain a reading in Recollect."]
[@@scope "memory:write"] [@@execution Durable] [@@retry 3]
[@@idempotent]
[@@exposure Internal]
[@@subscribe reading_topic] [@@subscription "memory.readings"]
```

UF operations return records, so the example maps the adapter's `unit` success
to a small acknowledgement. The explicit idempotent declaration permits retries;
Recollect's request identity makes that promise hold for the append.
Keep the subscriber internal; the topic publisher
is the public entry point. Payloads do not need a request-ID field. To model a
bounded correction, pass `~valid_to:(fun reading -> Some (Int64.of_int reading.end_ms))` and
include that field in the topic type, using a new wire contract when necessary.

## Run it

Start a Recollect HTTP server separately from
[Percolation-Labs/ufs](https://github.com/Percolation-Labs/ufs) — for example, a
single-node server via:

```sh
dune exec bin/recollectd.exe -- --dir /tmp/recollect-data --port 7420
```

The server must support the `request_id` field on committed append receipts and
record provenance (`schema` and `author`). For a fresh UF project, run `uf init --events
memory-demo`, replace its `functions.ml` with the example, and append the
[example grants](../examples/recollect/grants.sql) to `init.sql` before creating
the database. Then run from that project directory:

```sh
uf key
docker compose up -d --wait
uf build
uf subscriptions activate --subject consumer
export UF_RECOLLECT_URL=http://127.0.0.1:7420
export UF_RECOLLECT_NAMESPACE=machine-demo-v1
uf serve --consumers 4
```

For an existing database, apply the grants with `docker compose exec -T db psql
-U postgres -v ON_ERROR_STOP=1` instead of editing initialization SQL. Workers
need an endpoint reachable from their own process/container. Configure the same
namespace and destination for every worker consuming this subscription.

In a second terminal in the UF project:

```sh
export UF_TOKEN="$(uf token sam)"
uf submit --topic sensors.readings --idempotency-key reading-123 \
  --input '{"sensor_id":"machine-4","temp_c":42,"valid_from_ms":900}'
uf subscriptions
curl -s 'http://127.0.0.1:7420/v1/history?type=sensor.temp&key=machine-4&limit=10'
```

The publication receipt identifies the accepted event. `uf subscriptions` shows
lane completion, lag and a blocked head job; its `run_id` can be inspected with
`uf status RUN_ID`. Recollect history contains the typed JSON as the record's
payload string. Repeating the same publication key and payload returns the same
event; redelivering its subscriber job returns the same Recollect record.

After fixing an outage, use `uf retry RUN_ID` to retry an exhausted job. Use
`uf skip RUN_ID` only when deliberately abandoning that delivery. A sink can
have committed before either action, so inspect destination history first.

## Delivery contract

`Recollect.record` accepts any typed topic plus pure entity-key and valid-time
mappings. Its asynchronous handler returns `(unit, string) result Lwt.t`.
Successful completion requires a validated committed receipt from Recollect,
including an exact echo of the submitted `request_id`. Use a server supporting
that receipt field; an older server's incomplete response cannot complete a job.
The payload is the topic codec's JSON, serialized with stable object-key order.
The entity type defaults to the topic name; the interval is half-open.
Each record names its schema as `uf.topic:NAME@VERSION` from the topic
descriptor and its author as the sink namespace and subscription, so history
shows which contract and which subscriber asserted it. An older server accepts
these appends but discards both fields, so use one that records provenance.

The adapter obtains the publication ID and subscription from trusted worker
context, never from user payload. The configured namespace, subscription and
publication ID form one unambiguous request identity. Retries, lease changes
and worker restarts preserve it. The topic descriptor must match the subscribed
operation. Direct calls and ordinary non-delivery jobs cannot use this sink.
The subscriber must return or await the adapter's promise: detached sends are
outside the durable completion guarantee. Context is trusted runtime provenance,
not a sandbox for untrusted application code.

Use a stable, deployment-specific `UF_RECOLLECT_NAMESPACE` and server-only
`UF_RECOLLECT_URL`. An optional `UF_RECOLLECT_TOKEN` supplies a bearer credential
sent in the `Authorization: Bearer ...` header. Use it with Recollect's built-in
grants authentication (for example, `recollectd --auth-mode dev-hs256`, which
requires the `recollect:write` grant and optional `recollect:stream:<name>`
scope) or with an authenticated reverse proxy. HTTP and HTTPS are supported. Do
not expose these settings as function
arguments or forward a publishing user's credentials to the destination.
The namespace separates request identities, not entity histories or access
control. When sharing a destination across tenants, choose appropriately scoped
entity types/keys or separate server streams.

Transient transport failures, timeouts, rate limits, server errors and malformed
success receipts use UF's existing job retries. Configuration, invalid mappings
and explicit destination rejection return a terminal domain error. Exhausted
retries or rejected jobs retain their subscription's lane position until an
operator resolves them. A publication receipt proves UF acceptance, not sink
completion; observe the subscriber's job and destination history separately.

There is no transaction spanning UF and Recollect. If Recollect commits before
the worker loses its response or lease, retrying the same identity must recover
the original receipt without another record. Keep endpoint, namespace and mapping
stable while a delivery is outstanding. Change subscription identity deliberately
for a new projection; do not silently change a pending delivery's meaning.
One publication per subscription produces one record. Use separate subscriptions
for independent projections rather than calling this sink twice with different
records under the same delivery identity.
