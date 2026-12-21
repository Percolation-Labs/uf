# Typed topics into Recollect

```text
typed topic → UF durable delivery job → Recollect.record → committed record
                 retry / lease             HTTP               history
```

UF owns publication, subscriber identity, authorization, leases and retries.
Recollect owns entity history and temporal reconstruction. The subscriber uses
the existing durable worker; there is no second queue or scheduler.

## Delivery contract

`Recollect.record` accepts any typed topic plus pure entity-key and valid-time
mappings. Its asynchronous handler returns `(unit, string) result Lwt.t`.
Successful completion requires a validated committed receipt from Recollect,
including an exact echo of the submitted `request_id`. Use a server supporting
that receipt field; an older server's incomplete response cannot complete a job.
The payload is the topic codec's JSON, serialized with stable object-key order.
The entity type defaults to the topic name; the interval is half-open.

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
for an authenticated reverse proxy; it does not add authentication to Recollect
itself. HTTP and HTTPS are supported. Do not expose these settings as function
arguments or forward a publishing user's credentials to the destination.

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
