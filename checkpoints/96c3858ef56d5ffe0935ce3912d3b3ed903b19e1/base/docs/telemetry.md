# Tracing UF execution with OpenTelemetry

UF's optional instrumentation exports OTLP/HTTP JSON to a collector. Function
handlers do not need tracing wrappers. The runtime records invocation spans,
durable job attempts and workflow-task execution, propagating context through
stored requests and topic publications.

```sh
export OTEL_SERVICE_NAME=reports
export OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318
uf serve
# Set the same environment in each worker deployment:
uf worker --queue default
```

A base endpoint gets `/v1/traces` and `/v1/metrics` appended. Signal-specific
`OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` and `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT`
override it. The older `UF_OTLP_URL` still supplies an exact traces URL.
`OTEL_SDK_DISABLED=true` disables export. Without a configured endpoint, no
telemetry is exported. This is a small runtime exporter, not an implementation
of every OTel SDK environment variable. Configure batching, retry, authentication,
sampling policy and backends in a local collector; UF does not implement OTLP/gRPC,
exporter credential headers or a durable telemetry spool.

## What the spans describe

| Execution | Trace relationship |
| --- | --- |
| Immediate call | Invocation span, with success or error status. |
| Durable submission | Producer span; its context is stored with the accepted run. |
| Job attempt | Consumer span parented to the stored context, with run ID and attempt number. |
| Workflow task | Its own attempt and execution spans; context comes from the planner that scheduled it. |
| Workflow continuation | Planner attempt links to recorded completed task attempts, representing fan-in. |
| Topic publication | Producer invocation span; retained event preserves its context. |
| Topic delivery | Consumer attempt retains event ID, topic and subscription; emitted events carry that attempt's context. |

Span names identify the role as well as the operation: `uf.report submit`,
`uf.coordinate report [control] attempt 1`, `uf.task double [cpu] attempt 1`,
or `uf.consume acknowledge [archive] attempt 1`. A nested `uf.double execute`
span times the handler. Queue names and bounded attempt numbers are included;
run IDs, task node keys and payload values stay out of span names. Use
`uf.execution=attempt` to select all attempts regardless of their display name.

A trace is not the authoritative job journal. Each retry has a new span ID but
retains the request's trace ID and run ID. A crash may leave a missing span;
saved state and lease recovery remain correct. Duplicate submissions keep the
original job/event context. Their new invocation spans carry the same run/event
identifier, but do not reparent previously accepted work.

HTTP and MCP-over-HTTP accept W3C `traceparent`; gRPC accepts the same metadata
key. UF supports version `00`, ignores invalid context, and preserves the
sampled flag. A valid unsampled context propagates without exporting spans.
No baggage or tracestate is persisted. A new call without a parent starts a new
trace when export is enabled. Automatic tracing covers admitted invocations;
it is not an access log for rejected authentication or unknown routes. Streaming
invocation spans cover setup rather than the entire streamed response.

Spans use UF-specific attributes, including `uf.operation`, `uf.execution`,
`uf.build`, `uf.run_id`, `uf.node`, `uf.attempt`, `uf.queue`, `uf.outcome`,
`uf.event_id`, `uf.topic` and `uf.subscription` where applicable. UF does not
export arguments, results, tokens, claims or exception messages. Operational
identifiers can still be sensitive; configure collector access and retention.
Library calls inside a handler are not automatically instrumented by UF.

## Export cannot decide whether work succeeds

At most eight exports are in flight per process, each with a 500 ms timeout.
When capacity is exhausted, telemetry is dropped. Collector errors are swallowed;
UF does not retry exports. CLI completion and graceful server/worker shutdown
flush pending exports within their existing timeout. No export participates in
the database transaction, and lost telemetry never causes job resubmission.

For optional queue gauges, run one `uf observe --queue NAME` process per queue
and build. It samples every 15 seconds, or once with `--once`. Gauges are
`uf.queue.runnable`, `uf.queue.running`, `uf.queue.cleanup` and
`uf.queue.oldest_wait_seconds`, labelled by `uf.queue` and `uf.build`.
These are metrics, separate from traces. External scaling is described in
[queue placement](queues.md); it is not part of the tracing runtime.

`test/telemetry.ml` uses an OTLP HTTP receiver and checks context across HTTP,
MCP, gRPC, persisted topic chains, DAG joins and retries; it also checks sampling,
redaction, metric snapshots and that an unavailable collector does not fail work.
The payload format follows the [OTLP JSON specification](https://opentelemetry.io/docs/specs/otlp/),
and propagation follows [W3C Trace Context](https://www.w3.org/TR/trace-context/).
