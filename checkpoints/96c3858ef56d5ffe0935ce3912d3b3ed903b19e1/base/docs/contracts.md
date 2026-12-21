# Designing and testing functions

[Universal Functions](../readme.md)

- [Surface engineering with people and agents](#surface-engineering-with-people-and-agents)
- [Configure a native function](#configure-a-native-function)
- [Model orders and errors](#model-orders-and-errors)
- [Develop and check compatibility](#develop-and-check-compatibility)
- [Test the behavior once](#test-the-behavior-once)
- [Group functions and keep IDs stable](#group-functions-and-keep-ids-stable)

## Surface engineering with people and agents

A **surface** is the contract another person, program or agent can depend
on. Agree on the inputs, results, possible errors, access rules and execution
behavior first. Then the people building each side can work independently.

Take the [orders example](../examples/orders/functions.ml). The team agrees
that requesting 11 units of tea must return `Insufficient_stock "tea"`.
That single example lets three contributors work in parallel.

| Owner | Work they can do against the agreed contract |
| --- | --- |
| Function author | Implement the stock rule and test it with a direct OCaml call. |
| Client author | Handle the typed error and show which item needs attention. |
| Test author | Record the rejected order in [checks.json](../examples/orders/checks.json) and verify the response across CLI, REST and MCP. |

If the error gains a second piece of information, OCaml flags incompatible
uses when you recompile. Exhaustiveness warnings point to missing cases
in pattern matches. The compiler cannot tell whether the stock threshold
should be 10 or 100. The shared example catches that mistake.

Use `uf diff` to review changes to the published contract and `uf check`
to replay examples. Teams using BotBoard can record ownership, decisions
and test evidence on the board. UF works independently of BotBoard.

### Where the same code runs

Use a direct call for fast domain tests, `uf run` for a local command and
`uf serve` for an API. The same native executable also runs `uf worker`
for the optional PostgreSQL job queue. Build for the target OS and CPU
when moving between a laptop, server and container. You choose the database
and deployment environment.

Execution is part of the contract. The [platform example](../examples/platform/functions.ml)
shares one calculation across an async quote, a durable estimate and a
one-off scheduled job. Each declares the behavior its callers should
expect. A quote returns a value. A job returns a run ID. A worker can
finish that job after the submitting process exits.

## Configure a native function

Edit [functions.ml](../examples/functions.ml). Use `let%universal` for each
function you want to publish. Ordinary `let` helpers stay private.

The build discovers each marked declaration and derives codecs and schemas
from the records. Add another declaration to publish another function.
Use named records for input and output. Rebuild and
restart after changing the code, description or scope.

| You write | The build generates |
| --- | --- |
| Function name `split` | A stable public name and client method |
| Request and receipt types | Input validation, result schema and typed client records |
| Description | The same summary in every interface |
| Scope `quote:read` | A permission check for discovery and invocation |

The original function stays callable in OCaml as `split q`. A direct OCaml call
is ordinary application code. The runtime authorizes the published entry point.
Give each entry point the permissions needed for the work it performs.

**Upgrading from 0.1** — use the [starter declaration](../examples/functions.ml), remove the explicit
deriving attributes and registration list, and move the scope onto each
function. Run `uf setup`, rebuild and restart. Existing names keep their routes.

## Model orders and errors

The [orders example](../examples/orders/functions.ml) runs without Docker, a database
or an identity provider. Start in a fresh directory with UF 0.5.

```sh
uf init --orders orders
cd orders
uf build
export UF_TOKEN="$(uf token sam)"
uf run preview --customer Sam --priority Urgent \
  --delivery '{"city":"Bath","postcode":"BA1"}' \
  --items '[{"sku":"tea","quantity":3}]'
uf check
uf dev --port 8789
```

The result includes three units, the chosen priority and the destination.
Open [the playground](http://127.0.0.1:8789/docs) and use a token from this
project. Change the quantity to 11 and run the request again. You can also
inspect the [offline reference](../examples/orders/reference.html) and
[OpenAPI contract](../examples/orders/openapi.json).

```ocaml
type priority = Normal | Urgent
type address = { city : string; postcode : string }
type item = { sku : string; quantity : int }
type order = {
  customer : string;
  delivery : address;
  items : item list;
  priority : priority;
  notes : string option;
}

type order_error =
  | Empty_order
  | Invalid_quantity of string
  | Insufficient_stock of string
```

The operation's signature is `order -> (receipt, order_error) result`.
The compiler follows the types referenced by the input, output and error.
Declare named types separately, in dependency order. Keep input and output
records at the top level of each function signature.

| OCaml field | JSON and generated CLI |
| --- | --- |
| `int`, `float`, `bool`, `string` | Scalar values. Boolean flags take `true` or `false`. |
| Nested record | Object. Pass the CLI a quoted JSON object. |
| `item list` | Array. Pass the CLI a quoted JSON array. |
| `Normal \| Urgent` | Case-sensitive string enum, such as `"Urgent"`. |
| `string option` | Omit the field or flag for `None`. Explicit JSON `null` is invalid. |

Use a named variant for typed errors on synchronous, asynchronous, or durable
functions. Each constructor takes zero or one payload. A rejected order
produces the following body.

```json
{"error":{"code":"Insufficient_stock","details":"tea"}}
```

HTTP returns 422. The CLI writes the JSON to stderr and exits with code 1.
MCP sets `isError` and includes the body in `structuredContent` and text.
Input validation errors retain the string format, such as
`{"error":"Invalid arguments"}`. The OpenAPI 422 response describes both.
For a durable function, the worker records a typed domain error with the run.
Resuming the same operation distinguishes that completed rejection from an
execution failure such as an exhausted retry budget. The generated client
decodes the domain error with the same variant type used by immediate calls.

In the generated OCaml client, supply a `~post` callback that returns
`(status, body)` in Lwt for a function with typed errors. Match a failure
with ``Error (`Domain (Insufficient_stock sku))``. Other failures are tagged
`Decode` or `Http`. Functions with string errors keep the body-only callback.
See the [compiled consumer test](../test/contracts.ml).

## Develop and check compatibility

`uf dev` watches `functions.ml`, `policies.ml`, `uf.json`, `uf.lock` and `requests.json`.
It stops the current server before rebuilding, then serves the new build.
On a build failure it prints the error and waits for another edit. Use
`uf serve` to serve the last build without watching files.

```sh
uf build
cp .uf/functions.json baseline.json
# Edit functions.ml and rebuild
uf build
uf diff baseline.json
```

`uf diff` exits with code 1 for potential breaks. It detects removed operations,
lost tool access, changed scopes, execution or approval requirements, removed
input fields, newly required fields, narrowed enums, and changed output or
error schemas. Output and error comparisons are conservative. The check
cannot detect changes to handler behavior, issuer settings or database grants.

`uf check` replays [shared examples](../examples/orders/checks.json) and removes
each required top-level input in turn to verify HTTP validation. Use
`"expected"` for a successful result or `"error"` for the inner business error
object. Run `./test/run contracts` for the watcher and compatibility checks.
Run `./test/run execution` with Docker for the separate compiled OCaml consumer.

## Test the behavior once

Put shared examples in [checks.json](../examples/platform/checks.json).

```json
[{"operation":"quote","input":{"units":3,"price":4},"expected":{"amount":12}}]
```

`uf check` starts a temporary loopback server and compares each expected
result with local, HTTP and eligible MCP calls. For streams, supply an
ordered array. For deferred work, supply `key` and, when scheduled, `at`
instead of `expected`. UF compares run IDs. Worker tests should verify the
typed terminal result and domain-error status. These calls are real. Use test data
because immediate handlers can run up to three times per example.

Keep domain edge cases in OCaml. UF's [runtime suite](../test/execution.ml)
covers transport mapping, authorization, replay, leases and checkpoints.
Run it with `./test/run execution` and Docker. The
[TypeScript consumer](../examples/platform/typescript-consumer/readme.md) is a separate
optional example. Add application tests
for your own grant rules, effects and workflow recovery boundaries.

## Group functions and keep IDs stable

Place related declarations inside a named OCaml module in `functions.ml`.
The module supplies the default OpenAPI tag and the heading in the sidebar.
Here the implementation can change names while the public operation stays `double`.

```ocaml
module Planning = struct
  type request = { amount : int }
  type receipt = { doubled : int }

  let%universal double_credits : request -> (receipt, string) result =
   fun q ->
    if q.amount < 0 || q.amount > max_int / 2 then Error "Invalid amount"
    else Ok { doubled = q.amount * 2 }
  [@@operation_id "double"]
  [@@description "Double a whole number of credits."]
  [@@scope "quote:read"]
end
```

| Setting | Default | Override |
| --- | --- | --- |
| Group | Enclosing module, or `General` at the top level | `[@@group "Planning"]` |
| Public operation ID | OCaml binding name or PostgREST RPC name | `[@@operation_id "double"]` |

- **Groups** organize discovery. Changing a group leaves URLs and grants intact.
  A group can mix OCaml and database functions. The bank groups `format_money`
  and `get_account` under **Accounts**. **Planning** includes `double`,
  `savings_timeline` and `preview_debit`.
- **IDs** are unique across the whole build. Use lowercase identifiers such as
  `preview_debit`. The ID becomes the OpenAPI `operationId`, route segment,
  CLI command, eligible tool name, client method and grant key. Changing it requires updating
  callers, example keys and any live grant rows. Duplicate IDs fail the build.
- **Mounted RPCs** accept `group` and `operation_id` inside the mount entry.
  The key in `mount` still selects the original database RPC. Its SQL must
  check the public grant key if you supply an alias.

## Preserve protobuf identities

Generated names currently capitalize the first character while retaining
underscores: `validate_claim` produces `Validate_claimRequest` and the
`SubmitValidate_claim` method. These names are part of the published contract.
UF does not silently convert them to PascalCase on rebuild; that would rename
methods and invalidate existing clients and lock scopes.

`uf build` creates `uf-proto.lock` beside `functions.ml`. Commit it with the
source. It records field, enum and domain-error numbers, including removed
identities. Reordering declarations keeps the same wire encoding; additions
receive new numbers; removed fields emit protobuf `reserved` declarations.
Changing a field's protobuf type or reusing a removed name fails the build.
Retain an enum's zero value, even when the application stops using it.

For an existing project, build its **last published source** once with this
UF version and commit the resulting lock before editing contracts. The first
lock uses that source's existing declaration-order numbers. Do not delete or
hand-edit it to bypass a compatibility error. Give an incompatible field or
operation a new name and migrate callers deliberately.

```sh
cp uf-proto.lock baseline-proto.lock
# Edit and build
uf diff baseline-proto.lock
uf diff baseline.json
```

The first comparison checks protobuf identities, including removals. The
catalog comparison still checks application compatibility: adding a required
input can preserve protobuf encoding while breaking an old caller.
`uf diff` is conservative and cannot prove compatibility of business behavior.
`./test/run contracts` checks old encoded requests and failed migrations.

## Use the generated TypeScript client

Copy `.uf/client.ts` into your application. It uses standard `fetch`, needs
no UF runtime package, and generates input/output/error types for each
non-streaming operation.

```ts
import { createClient, waitFor } from './client';

const uf = createClient({
  baseUrl: 'http://127.0.0.1:8787',
  token: () => getCurrentToken(), // Your token provider; called for every request.
});
const controller = new AbortController();
let outcome = await uf.estimate({
  submit: { units: 3, price: 4 }, key: 'quote-123', signal: controller.signal,
});
if (outcome.kind === 'pending') {
  outcome = await waitFor(
    (runId, signal) => uf.estimate({ resume: runId, signal }),
    outcome, { signal: controller.signal, maxPolls: 60 },
  );
}
if (outcome.kind === 'completed') console.log(outcome.result.amount);
```

Submission is never automatically retried. On a lost response, reconcile or
retry deliberately using the same idempotency key and input. `waitFor` retries
only resume calls, with at most two consecutive transient failures by default.
Polling has a finite limit. Aborting cancels the local request or wait, **not**
the durable job; retain its run ID to resume later.

Outcomes distinguish pending, completion, domain rejection, approval decline,
idempotency conflict, run failure and other HTTP failures. Network and malformed
response errors throw. The OCaml client likewise leaves unmarked HTTP 409/503
responses as transport errors; only `approval_declined` and `run_failed` codes
select those terminal outcomes.

TypeScript types describe the generated contract; they are not a runtime
validator for an arbitrary server. JavaScript numbers must stay within the
safe integer range. This client omits streams; use HTTP NDJSON for them.
For a browser UI, serve through an authenticated same-origin backend: UF's
loopback server does not enable cross-origin browser access.
