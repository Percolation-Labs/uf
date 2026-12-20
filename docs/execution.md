# Execution, jobs and workflows

[Universal Functions](../readme.md)

- [Run locally, then serve the same build](#run-locally-then-serve-the-same-build)
- [Submit once across transports](#submit-once-across-transports)
- [Compose durable workflows](#compose-durable-workflows)
- [Optional model and tracing](#optional-model-and-tracing)

## Run locally, then serve the same build

An asynchronous function keeps its OCaml signature. UF recognizes `Lwt.t`
and waits for the result in each adapter. You write one function and one
example. You can run both before starting the web server.

```ocaml
let%universal quote : order -> (total, string) result Lwt.t =
 fun q -> Lwt.map (fun () -> calculate q) (Lwt.pause ())
[@@description "Calculate a quote asynchronously."]
[@@scope "quote:read"]
[@@agent]
```

Try the [complete example](../examples/platform/functions.ml) with Docker
Compose. PostgreSQL stores grants and durable runs. Async functions and
streams also work in standalone projects without PostgreSQL.

```sh
uf init --platform platform
cd platform
uf key
docker compose -p uf-exec up -d --wait
uf build
export UF_TOKEN="$(uf token sam)"
uf run quote --units 3 --price 4
uf run installments --units 3 --price 4
uf check
uf serve --port 8788
```

Expect `{"amount":12}` followed by three installment records. In another terminal in `platform`, run `uf token sam`
and paste the token into the [playground](http://127.0.0.1:8788/docs).
The [offline reference](../examples/platform/reference.html) and
[OpenAPI document](../examples/platform/openapi.json) show the same operations.

| Local contract | HTTP | MCP |
| --- | --- | --- |
| Plain result or Lwt result | 200 with JSON | Structured result |
| `[@@execution Stream]` with `Seq.t` | One JSON record per line | Omitted |
| `[@@execution Durable]` | 202 with run ID and state | Same receipt |
| `[@@execution Scheduled]` | 202 receipt, requires `X-UF-Run-At` | Same receipt when public |
| `[@@execution Workflow]` | Receipt for the whole chain | Same receipt |
| `let%workflow` | Receipt for the typed graph | Same receipt |

`[@@exposure Http]` keeps a function callable locally and over HTTP.
`[@@exposure Internal]` restricts a registered function to workflow steps.
Public is the default for marked functions. Private helpers use plain `let`.
Direct calls such as `estimate q` execute the handler immediately in trusted
OCaml code. Both `uf run` and `uf call` apply authorization, validation and queue semantics.

## Submit once across transports

The [example](../examples/platform/functions.ml) reuses the same calculation
for a durable estimate. UF generates the submission and status interfaces.

```ocaml
let%universal estimate : order -> (total, string) result = calculate
[@@description "Persist a quote calculation for a worker."]
[@@scope "quote:read"]
[@@execution Durable]
[@@idempotent]
[@@retry 2]
```

From the same directory, with the server running in another terminal,
submit locally and retry over HTTP. Both responses contain the same run ID.

```sh
export UF_TOKEN="$(uf token sam)"
order='{"units":3,"price":4}'
uf run estimate --units 3 --price 4 --key order-17
curl -s http://127.0.0.1:8788/estimate \
  -H "Authorization: Bearer $UF_TOKEN" -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: order-17' -d "$order"
uf worker --once
```

A continuous worker backs off after a temporary database outage and discards
late completions. SIGTERM lets the current poll or step finish. Keep the old
worker available to drain earlier builds. See the [recovery guide](../runtime/best-practices.md).

Use `uf status <run_id>` or authenticated `GET /runs/<run_id>` to read
the result. The playground has a **Refresh run** button. MCP adds
`idempotency_key` to the arguments. Reusing a key for the same subject
and operation with different arguments, schedule or build returns HTTP 409.

### Voice fast path and detailed follow-up

For voice interactions, treat the durable receipt as the spoken fast path and
the run status as later detail. A Durable or Workflow tool returns
`{"run_id":"…","state":"queued"}` immediately. A voice client can answer
“Queued; I’ll bring back the result” and retain `run_id` as the response
identity. It can call the generated `uf_status` MCP tool with that ID when the
user asks for progress or when it is ready to explain the outcome. The tool
returns the same authorized run status as `uf status` and `GET /runs/{id}`.

When a local UI such as BotBoard Studio is connected, stage one pending review
using the same `run_id`, current selection and a short title. After
`uf_status`, update that review with the terminal state, result or error detail.
Do not hold the initial voice turn open while work runs, and do not resubmit the
Durable or Workflow operation to retrieve its result. Reuse the run ID so
reconnects and retries can find the same review. Keep the durable run as the
source of truth; the UI review is a compact, inspectable presentation of it.

- **Schedule** with `uf run later --units 3 --price 4 --key order-18 --at $(($(date +%s)+30))`.
  This schedules one run. Start `uf worker` in the same project to process it when due.
  HTTP uses `X-UF-Run-At` in Unix seconds. Public scheduled tools use
  `run_at`. The sample selects HTTP exposure for `later`.
- **Review** with `uf run review --units 3 --price 4 --key order-19`.
  The trusted local operator runs `uf approve <run_id>` or `uf reject <run_id>`.
  After approval, one worker invocation checkpoints the internal
  `normalize` step. Another finishes the calculation. Run `uf worker`
  to process steps continuously.
- **Recover** by restarting a worker with the same build. Each step must
  finish within its 30-second lease and the original token lifetime.
  Retries require `[@@idempotent]`. The developer must make repeated
  effects safe. A single run ID can still involve multiple attempts.

Recurring schedules and independent job identities are outside UF 0.5.
The platform example sets `"durable": true` in [uf.json](../examples/platform/uf.json)
and installs [platform.sql](../examples/platform/platform.sql) when creating
its database. Use a fresh example database. Building applies no migrations.
Stop the sample with `docker compose -p uf-exec down`.

## Compose durable workflows

A `let%workflow` is a typed OCaml function that describes work. You can
use ordinary records, `if`, `match`, lists and local functions to connect steps.
Declare the steps as internal `let%universal` functions first, in the same
module. Inside the workflow the compiler binds their names to durable calls.
Outside it, the original functions are available for direct unit tests.

Here is the strict version of the [report example](../examples/workflows/functions.ml).
The two branches have different output types. OCaml checks their use in the join.

```ocaml
let%workflow report : batch -> summary Workflow.t =
 fun b ->
  let items = List.map (fun amount -> { amount }) b.amounts in
  let* lines = Workflow.map ~concurrency:2 price items
  and* submitted = count_lines b in
  let add n item =
    if n < 0 || item.amount > max_int - n then -1 else n + item.amount
  in
  let total = List.fold_left add 0 lines in
  summarise { total; count = submitted.count; rejected = 0 }
[@@description "Check each line and validate the total."]
```

```text
             ┌─ price 0 ──────┐
             ├─ price 1 ──────┤
batch ───────┼─ price 2 ──────┼─ summarise → summary
             ├─ price 3 ──────┤
             └─ count_lines ──┘
```

At most two prices can run concurrently across workers for this map.
`count_lines` can run alongside them. The reducer receives the lines in input
order even if workers finish them out of order. A reduction that performs
I/O belongs in its own step. Pure `List.fold_left` runs in the planner.

| OCaml expression | Durable behavior |
| --- | --- |
| `let* x = a q in b x` | Start `b` after `a` succeeds. |
| `let* x = a q and* y = b q in ...` | Make both branches eligible and join them. Nest bindings for unequal branches. |
| `Workflow.map ~concurrency:2 f xs` | Wait for all children. Propagate a failure after siblings settle. |
| `Workflow.collect ~concurrency:2 f xs` | Return an ordered list of `Ok value` or `Error cause` for per-item handling. |
| `Workflow.attempt (f q)` | Turn a step or branch failure into a matchable result. |
| `Workflow.recover (f q) ~with_:fallback` | Run a fallback of the same output type on failure. |
| `Workflow.return x` | Finish a pure expression without scheduling a task. |

For example, a workflow can recover an unavailable price from a cached price.
Both `live_price` and `cached_price` would be internal functions returning
the same output type.

```ocaml
let* quote =
  Workflow.recover (live_price request)
    ~with_:(fun _cause -> cached_price request)
in
summarise_quote quote
```

Use `Workflow.attempt` and `match` to distinguish `Rejected`, `Exhausted`,
`Lease_expired` and `Output_limit`. A rejected input bypasses retries.
An exception can retry only on a step marked `[@@idempotent]` with an
explicit `[@@retry n]` budget. Root approval uses `[@@approval true]`.

### Run the example

Use an unused directory and a fresh Docker Compose project. This template
shares port 3392 with the platform example. Stop the other sample first if
necessary. The new [SQL schema](../examples/platform/platform.sql) is for fresh
installations. `uf build` does not migrate an existing database.

```sh
uf init --workflows reports
cd reports
uf key
docker compose -p uf-reports up -d --wait
uf build
export UF_TOKEN="$(uf token sam)"
uf check
uf run report --amounts '[2,4,-3,6]' --strict false --key sample
uf worker
```

The check and the command reuse one submission. Start more `uf worker`
processes in the same project for parallel execution. In another terminal,
run `export UF_TOKEN="$(uf token sam)"` and `uf status RUN_ID` in the
project directory. Expect `{"count":4,"total":12,"rejected":1}`. Set
`--strict true` with a new key to see the failed child block the reducer.

Run `uf serve` and open [the playground](http://127.0.0.1:8787/docs).
Submit a report and choose **Refresh run** to see the graph. Status includes
the actual nodes, dependencies, attempts, transition history and a Mermaid
diagram. The status view omits intermediate payloads. See the
[offline reference](../examples/workflows/reference.html) and
[OpenAPI document](../examples/workflows/openapi.json).

### What survives recovery

The planner recomputes the pure OCaml wiring from the original input and
checkpointed step results. **Keep effects, clocks and randomness inside
steps.** A choice based on outside information should be a step whose
result you match. Successful tasks are reused. A worker that dies after
an external write but before committing its result can leave an uncertain
effect. Use a stable business key at the destination.

A run supports up to 128 materialized tasks, a map width from 1 to 32,
one level of dynamic mapping and 8 KiB per task input or result measured
as PostgreSQL JSONB text. Use references for large documents. Each claim
has a 30-second lease. The original authorization deadline still applies.
The union of all referenced steps' grants is required, including fallback
branches. Direct `[@@steps ...]` chains remain supported.

Read the [typed interface](../runtime/workflow.mli) and the
[recovery guide](../runtime/best-practices.md). Stop the workers and use
`docker compose -p uf-reports down` when finished.

## Optional model and tracing

Mark an immediate public function with `[@@agent]` to let a local model
choose it. Set `UF_MODEL_URL` to a loopback chat completions endpoint such
as `http://127.0.0.1:8080/v1/chat/completions` and `UF_MODEL` to its model ID.
With `UF_TOKEN` set, try `echo 'Quote 3 units at 4 each' | uf agent`.
The model receives the prompt and permitted tool schemas. UF checks the
single proposed call against current grants and validates its arguments.

Set `UF_OTLP_URL` to an OTLP HTTP traces endpoint on the caller or worker
to export operation spans. See the [design notes](../design.md) for the
execution, authority and recovery contracts.
