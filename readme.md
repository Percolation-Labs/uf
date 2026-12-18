# Universal Functions

**Write the business logic once in OCaml. Call it locally, from a terminal,
over HTTP or from an agent.** UF builds those interfaces from the function
you already test.

Consider splitting 100 credits among three people. The rule for the leftover
credit belongs in one place.

```ocaml
type request = { total : int; people : int }
type receipt = { each : int; remainder : int }

let%universal split : request -> (receipt, string) result =
 fun q ->
  if q.total < 0 || q.people <= 0 then Error "Invalid group or total"
  else Ok { each = q.total / q.people; remainder = q.total mod q.people }
[@@description "Split whole credits evenly and report the remainder."]
[@@scope "quote:read"]
```

Run `uf build`. Each of these callers gets 33 credits per person and a
remainder of 1.

| Caller | Invocation |
| --- | --- |
| OCaml | `split { total = 100; people = 3 }` |
| Terminal | `uf run split --total 100 --people 3` |
| HTTP client | `POST /split` with `{"total":100,"people":3}` |
| MCP agent | Call the `split` tool with the same JSON object |

The direct OCaml call runs trusted code. The CLI, HTTP and MCP adapters
check the caller's token and `quote:read` scope before invoking the handler.
UF also generates the typed client, OpenAPI document and playground.

[Quickstart](#start-with-one-function) · [Surface engineering](#surface-engineering-with-people-and-agents) · [Shared policies](#share-grants-and-resource-pools) · [Orders and errors](#model-orders-and-errors) · [OIDC](#connect-keycloak-or-another-oidc-issuer) · [CLI](#call-functions-from-the-terminal) · [Serve and connect MCP](#serve-the-api-and-connect-an-mcp-client) · [Durable jobs](#submit-once-across-transports) · [Workflow DAGs](#compose-durable-workflows) · [PostgREST](#mount-postgrest) · [Reliability guide](runtime/best-practices.md) · [Design](design.md)

## Start with one function

Install UF 0.5 with Homebrew. For a source install, clone the repository
and run `export PATH="$PWD:$PATH"` from its root instead.

```sh
brew tap percolation-labs/uf https://github.com/Percolation-Labs/uf.git
brew install percolation-labs/uf/uf
uf --version
```

For an existing installation, run `brew update` and `brew upgrade percolation-labs/uf/uf`.
If Homebrew asks for trust, review [the formula](Formula/uf.rb), then run
`brew trust --formula percolation-labs/uf/uf` and retry the install.

The CLI, build driver and application server run as native OCaml executables.
UF uses opam and Dune to build projects. Python is only used by the repository's
independent integration tests.
Use an active opam switch (tested on OCaml 5.4.1).
If you are new to opam, run `opam init --bare` and
`opam switch create uf-demo 5.4.1` first.

```sh
uf setup
uf init hello
cd hello
uf build
uf token
uf serve
```

Paste the token into [the playground](http://127.0.0.1:8787/docs), click
**Load functions**, and run `split` with 100 credits and 3 people.
Expect 33 each with 1 left over. To change the port, run `uf serve --port 8888`
and open the corresponding loopback URL. Stop the server with Ctrl-C.

Every build also writes a self-contained OpenAPI reference to `.uf/index.html`.
Open it directly to search by group, operation ID, description or scope, filter by OCaml or
PostgreSQL, inspect schemas and copy example calls. It lists every published
function and explicitly mounted RPC. The live playground adds **Run request**
and filters the list using the current token. Open **CLI** on a function to
copy its `uf run` command. Run it from the project directory with `UF_TOKEN` set. Use **Download JSON**
for the matching OpenAPI 3.1 document.

## Surface engineering with people and agents

A **surface** is the contract another person, program or agent can depend
on. Agree on the inputs, results, possible errors, access rules and execution
behavior first. Then the people building each side can work independently.

Take the [orders example](examples/orders/functions.ml). The team agrees
that requesting 11 units of tea must return `Insufficient_stock "tea"`.
That single example lets three contributors work in parallel.

| Owner | Work they can do against the agreed contract |
| --- | --- |
| Function author | Implement the stock rule and test it with a direct OCaml call. |
| Client author | Handle the typed error and show which item needs attention. |
| Test author | Record the rejected order in [checks.json](examples/orders/checks.json) and verify the response across CLI, REST and MCP. |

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

Execution is part of the contract. The [platform example](examples/platform/functions.ml)
shares one calculation across an async quote, a durable estimate and a
one-off scheduled job. Each declares the behavior its callers should
expect. A quote returns a value. A job returns a run ID. A worker can
finish that job after the submitting process exits.

## Call functions from the terminal

After `uf build`, run these in the project directory. The local command
uses the compiled application directly. You can leave the HTTP server off.

```sh
uf run --help
uf run split --help
export UF_TOKEN="$(uf token sam)"
uf run split --total 100 --people 3
# {"each":33,"remainder":1}
```

Every published operation has a command under `uf run`. Use this form in
scripts. For names that are free at the top level, `uf split` is shorthand
for `uf run split`. Built-ins keep their meaning. For example, `uf serve`
starts the server, `uf run serve` calls a function named `serve`, and
`uf run run` calls a function named `run`.

The input record supplies the required flags and types. Both `--account-id` and `--account_id` map to
`account_id`. Help shows the build catalog, including mounted operations.
Execution checks your token and current grants. Internal steps stay hidden.

For pipelines or sensitive inputs, pass JSON on stdin with
`uf call split`. For a field that conflicts with a CLI option, use the spelling
shown by help, such as `--field.key` alongside a durable submission's `--key`.

## Serve the API and connect an MCP client

`uf serve` listens on `127.0.0.1:8787`. Use `uf serve --port 8788` to
choose another port. The same process serves the playground, REST and MCP.
Rebuild and restart it when the function declarations change.

| Path | How to use it |
| --- | --- |
| [`/docs`](http://127.0.0.1:8787/docs) | Open in a browser and paste a project token to load functions. |
| `GET /openapi.json` | Fetch the OpenAPI document for the current caller. |
| `POST /<operation_id>` | Send the input record as JSON. |
| `POST /mcp` | Connect with an MCP Streamable HTTP client. |
| `GET /runs/{id}` | Read your deferred run's state and result when durable execution is enabled. |

In a second terminal, enter the same project directory. For the standalone
example, send the same input you used at the CLI.

```sh
export UF_TOKEN="$(uf token sam)"
curl -sS http://127.0.0.1:8787/split \
  -H "Authorization: Bearer $UF_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"total":100,"people":3}'
```

The server accepts up to 32 active requests and runs up to four synchronous
handlers concurrently. Keep shared state thread-safe. Use nonblocking I/O in
`Lwt.t` handlers. Requests have a 1 MiB body limit and a 30-second deadline.
A timed-out handler can still finish. Check the [runtime limits and retry guidance](runtime/best-practices.md)
before retrying an operation with side effects.

In your MCP client, choose **Streamable HTTP**. Use
`http://127.0.0.1:8787/mcp` as the server URL. Set the header to
`Authorization: Bearer <token>`, replacing `<token>` with the output of
`uf token sam`. Use the client's secret store.
Refresh the token after an hour. The client must be able to reach the machine's
loopback interface. A cloud-hosted client cannot reach your laptop at this address.

Connect and list tools. For the standalone project, call `split` with
`{"total":100,"people":3}`. Expect `{"each":33,"remainder":1}` in
`structuredContent`. With the platform example on port 8788, connect to
`http://127.0.0.1:8788/mcp` using a token from that project. Sam can call
`quote`, `estimate` and `review`.

**Streamable HTTP** describes how MCP messages travel. UF replies with JSON.
Functions that yield a sequence stream records through HTTP NDJSON and the
CLI. UF leaves these functions out of the MCP tool list.

## Configure a native function

Edit [functions.ml](examples/functions.ml). Use `let%universal` for each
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

**Upgrading from 0.1** — use the declaration above, remove the explicit
deriving attributes and registration list, and move the scope onto each
function. Run `uf setup`, rebuild and restart. Existing names keep their routes.

## Share grants and resource pools

A finance team can require `staff` for the whole project and `finance:access`
for every function in its finance module. An audit also requires `audit:read`.
Both operations share a single slot for the reporting service.

Define the shared values in optional [policies.ml](examples/policies/policies.ml).

```ocaml
let standard = Policy.security (Security.require [ "staff" ])
let finance = Security.require [ "finance:access" ]
let compute = Pool.named "compute" ~concurrency:1 ~timeout:5 ~max_input_bytes:4096
let reporting = Policy.create ~security:finance ~pool:compute
```

In [functions.ml](examples/policies/functions.ml), put one `[@@@policy ...]`
before the first published declaration at each level. The project default also
covers mounted RPCs. A module's policy stays inside that module.

```ocaml
open Policies
[@@@policy standard]

type invoice = { amount : int; paid : int }
type balance = { due : int }
type finding = { overpaid : bool }

module Finance = struct
  [@@@policy reporting]

  let%universal balance : invoice -> (balance, string) result =
   fun q ->
    if q.amount < 0 || q.paid < 0 then Error "Expected nonnegative amounts"
    else Ok { due = max 0 (q.amount - q.paid) }
  [@@description "Calculate outstanding credits on an invoice."]

  let%universal audit : invoice -> (finding, string) result =
   fun q -> Result.map (fun _ -> { overpaid = q.paid > q.amount }) (balance q)
  [@@description "Flag an overpaid invoice."]
  [@@scope "audit:read"]
  [@@timeout 2]
  [@@max_input_bytes 512]
end
```

| Function | Every required grant | Shared pool | Time | Argument bytes |
| --- | --- | --- | --- | --- |
| `balance` | `staff`, `finance:access` | compute | 5 s | 4096 |
| `audit` | `staff`, `finance:access`, `audit:read` | compute | 2 s | 512 |

From the source checkout, try the [example](examples/policies) with two different tokens.

```sh
cd examples/policies
uf build
export UF_TOKEN=$(uf token)
uf check
uf run audit --amount 80 --paid 90
export UF_TOKEN=$(uf token sam --scopes "staff finance:access")
uf run balance --amount 80 --paid 40
uf run audit --amount 80 --paid 90  # denied, missing audit:read
```

### Resolve a policy

- Use `[@@policy reporting]` on one function, `[@@security finance]` for grants
  alone or `[@@pool compute]` for capacity alone. `Policy.pool compute` creates
  a pool-only default. Existing declarations with just `[@@scope "..."]` still work.
- Each level adds grants. Every published function needs at least one.
  `Security.require ~exposure:Http ["staff"]` keeps a group out of MCP.
  An explicit function exposure may narrow the inherited one.
- Additional pools impose additional limits. A call must fit all of them.
  Reusing the same pool twice consumes one slot. Capacity is shared per
  process. A pool limits parallel calls and reserves no CPU or memory.
- The tightest inherited time and byte limits apply. A function can lower
  them further. UF rejects invalid limits, duplicate pool names and wider
  function overrides at build time. Keep policies deterministic. Each process
  checks the resolved policy against the compiled snapshot before running.
- Pool timeouts apply to execution and separately to stream production.
  Input limits measure compact JSON arguments after separating protocol
  controls. The server also checks the entire request against its own cap.
  See [runtime limits](runtime/best-practices.md) for concurrency and timeout behavior.

Inspect `uf run audit --help`, the [reference](examples/policies/reference.html)
or the [OpenAPI file](examples/policies/openapi.json). The `x-scopes` array
lists the grants for a security context or a multi-grant operation. `x-resources` describes the pools and limits.
The MCP tool input schema includes the same extensions. Discovery and
invocation check the same effective grants.

## Model orders and errors

The [orders example](examples/orders/functions.ml) runs without Docker, a database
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
inspect the [offline reference](examples/orders/reference.html) and
[OpenAPI contract](examples/orders/openapi.json).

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

Use a named variant for typed errors on synchronous or Lwt immediate
functions. Each constructor takes zero or one payload. A rejected order
produces the following body.

```json
{"error":{"code":"Insufficient_stock","details":"tea"}}
```

HTTP returns 422. The CLI writes the JSON to stderr and exits with code 1.
MCP sets `isError` and includes the body in `structuredContent` and text.
Input validation errors retain the string format, such as
`{"error":"Invalid arguments"}`. The OpenAPI 422 response describes both.
For streams and deferred operations, keep the existing string error type.

In the generated OCaml client, supply a `~post` callback that returns
`(status, body)` in Lwt for a function with typed errors. Match a failure
with ``Error (`Domain (Insufficient_stock sku))``. Other failures are tagged
`Decode` or `Http`. Functions with string errors keep the body-only callback.
See the [compiled consumer test](test/contracts.py).

## Connect Keycloak or another OIDC issuer

UF verifies bearer access tokens. Your provider handles login, consent,
token issuance and renewal. With a Keycloak realm named `shop`, configure
an audience mapper for `uf-orders` and a client scope named `orders:read`
that is included in the token's scope. In the orders project add `uf.json`.

```json
{
  "auth": {
    "issuer": "https://auth.example.com/realms/shop",
    "audience": "uf-orders",
    "scope_claim": "scope"
  }
}
```

Replace the issuer with your realm's exact issuer URL. Use HTTPS. Plain HTTP
is allowed for local tests on `127.0.0.1`. Run `uf build` and restart the
service. Supply the provider's access token as `UF_TOKEN` for local commands,
as `Authorization: Bearer <token>` for HTTP and MCP, or paste it into the
playground. Use your secret manager to set the environment variable.
`uf token` is disabled when external authentication is configured.

- The verifier reads the issuer's [discovery document](https://www.keycloak.org/securing-apps/oidc-layers)
  and loads signing keys from a same-origin `jwks_uri`. It accepts RS256
  access tokens with a `kid`, an `at+jwt` or `application/at+jwt` header
  type, or the Keycloak access-token marker `typ: Bearer` in the payload
  with a JWT or absent header type. ID tokens and opaque tokens are unsupported.
- The signed issuer must match exactly. The audience must equal the configured
  value or include it in an array. UF requires a nonempty subject and expiry
  and checks `nbf` when supplied. Set `scope_claim` to a top-level claim
  containing a space-separated string or a list of strings.
- Invalid credentials return HTTP 401. A valid caller lacking the operation
  scope receives HTTP 403 on a direct REST call. Discovery hides the operation.
  The CLI's static help describes the build. Execution always checks grants.
- External authentication works without a database. A mounted PostgREST
  service must independently accept the issuer's tokens, expose the expected
  capabilities RPC and enforce row permissions. Set `UF_TOKEN` for online
  lock and build operations against such a mount. The included database
  demos use local credentials. The demo durable queue requires local auth.

Run `python3 test/keycloak.py` from the checkout with Docker to issue and use
a real service account token in a temporary realm. Run `uv run test/oidc.py`
for local key rotation and rejection cases.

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

`uf check` replays [shared examples](examples/orders/checks.json) and removes
each required top-level input in turn to verify HTTP validation. Use
`"expected"` for a successful result or `"error"` for the inner business error
object. Run `uv run test/contracts.py` to exercise a separate compiled OCaml
client, the watcher and the compatibility check.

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

Try the [complete example](examples/platform/functions.ml) with Docker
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
The [offline reference](examples/platform/reference.html) and
[OpenAPI document](examples/platform/openapi.json) show the same operations.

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

The [example](examples/platform/functions.ml) reuses the same calculation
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
worker available to drain earlier builds. See the [recovery guide](runtime/best-practices.md).

Use `uf status <run_id>` or authenticated `GET /runs/<run_id>` to read
the result. The playground has a **Refresh run** button. MCP adds
`idempotency_key` to the arguments. Reusing a key for the same subject
and operation with different arguments, schedule or build returns HTTP 409.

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
The platform example sets `"durable": true` in [uf.json](examples/platform/uf.json)
and installs [platform.sql](examples/platform/platform.sql) when creating
its database. Use a fresh example database. Building applies no migrations.
Stop the sample with `docker compose -p uf-exec down`.

## Compose durable workflows

A `let%workflow` is a typed OCaml function that describes work. You can
use ordinary records, `if`, `match`, lists and local functions to connect steps.
Declare the steps as internal `let%universal` functions first, in the same
module. Inside the workflow the compiler binds their names to durable calls.
Outside it, the original functions are available for direct unit tests.

Here is the strict version of the [report example](examples/workflows/functions.ml).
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
necessary. The new [SQL schema](examples/platform/platform.sql) is for fresh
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
[offline reference](examples/workflows/reference.html) and
[OpenAPI document](examples/workflows/openapi.json).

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

Read the [typed interface](runtime/workflow.mli) and the
[recovery guide](runtime/best-practices.md). Stop the workers and use
`docker compose -p uf-reports down` when finished.

## Test the behavior once

Put shared examples in [checks.json](examples/platform/checks.json).

```json
[{"operation":"quote","input":{"units":3,"price":4},"expected":{"amount":12}}]
```

`uf check` starts a temporary loopback server and compares each expected
result with local, HTTP and eligible MCP calls. For streams, supply an
ordered array. For deferred work, supply `key` and, when scheduled, `at`
instead of `expected`. UF compares run IDs. Test the eventual business
result once in your worker tests. These calls are real. Use test data
because immediate handlers can run up to three times per example.

Keep domain edge cases in OCaml. UF's [runtime suite](test/execution.py)
covers transport mapping, authorization, replay, leases and checkpoints.
Run it with `uv run test/execution.py` and Docker. Add application tests
for your own grant rules, effects and workflow recovery boundaries.

## Optional model and tracing

Mark an immediate public function with `[@@agent]` to let a local model
choose it. Set `UF_MODEL_URL` to a loopback chat completions endpoint such
as `http://127.0.0.1:8080/v1/chat/completions` and `UF_MODEL` to its model ID.
With `UF_TOKEN` set, try `echo 'Quote 3 units at 4 each' | uf agent`.
The model receives the prompt and permitted tool schemas. UF checks the
single proposed call against current grants and validates its arguments.

Set `UF_OTLP_URL` to an OTLP HTTP traces endpoint on the caller or worker
to export operation spans. See the [design notes](design.md) for the
execution, authority and recovery contracts.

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

## Mount PostgREST

Stop the standalone server. From a parent directory with Docker Compose available,
create the banking project. Skip creation if you already have the sample running.
Run the remaining examples from the **bank project directory**.

```sh
uf init --bank bank
cd bank
uf key
docker compose -p uf-bank up -d --wait
uf build
uf serve
```

Try these examples in the playground using a fresh `uf token sam` from the
bank directory. The [OCaml functions](examples/bank/functions.ml) and
[PostgreSQL functions](examples/bank/init.sql) share one [OpenAPI document](examples/bank/openapi.json).
Open the [offline reference](examples/bank/reference.html) locally to explore all five.

| Function | Example input | Expected result |
| --- | --- | --- |
| `double` | `{"amount":4}` | 8 credits |
| `savings_timeline` | `{"target":1000,"saved":225,"monthly":100}` | 775 remaining, 8 deposits |
| `format_money` | `{"minor_units":-7,"currency":"gbp"}` | `GBP -0.07` |
| `get_account` | `{"account_id":1}` | Sam's 100 GBP balance |
| `preview_debit` | `{"account_id":1,"amount":120}` | Shortfall of 20, no balance change |

The preview uses whole credits. Its separate `payments:preview` scope allows
the caller to see the projected balance. Grant it only to users who may see
the balance. [uf.json](examples/bank/uf.json) selects the RPCs to expose.

```json
{
  "postgrest": "http://127.0.0.1:3391",
  "mount": {
    "get_account": {
      "group": "Accounts",
      "scope": "accounts:read",
      "output": {"owner": "string", "balance": "integer", "currency": "string"}
    },
    "preview_debit": {
      "group": "Planning",
      "scope": "payments:preview",
      "output": {"outcome": "string", "projected_balance": "integer"}
    }
  }
}
```

- **Endpoint** — use a loopback URL of the form `http://127.0.0.1:PORT`.
  The [Compose file](examples/bank/compose.yaml) exposes the `api` schema.
- **Contract** — the build imports required arguments from the PostgREST
  Swagger POST operation. Declare the JSON result fields under `output`.
  The generated decoder checks them when the RPC returns.
- **Changes** — after a deliberate contract change, run `uf lock`, inspect
  `git diff -- uf.lock`, then rebuild and restart. Commit the reviewed lock.
  Normal builds reject drift. `uf build --offline` skips live comparison.
  Mounted applications still need PostgREST at runtime.
- **Shared configuration** — [init.sql](examples/bank/init.sql) seeds
  `uf.settings` with the currency, `uf.grants` with per-user permissions,
  and `bank.accounts` with Sam's balance. These tables stay private.
  Editing the seed file affects fresh databases. Apply SQL directly for live changes.

## How local bank authentication works

Run these commands in another terminal in the same bank directory.

```sh
base=http://127.0.0.1:8787
full=$(uf token sam)
limited=$(uf token sam --scopes quote:read)
curl -sS -H "Authorization: Bearer $full" -H 'Content-Type: application/json' \
  -d '{"account_id":1}' "$base/get_account"
```

Expect `{"owner":"sam","balance":100,"currency":"GBP"}`.
Repeat with `$limited` to see HTTP 403. The lookup still requires account
ownership, so Sam cannot read another user's balance by changing the ID.

1. **Issue** — `uf key` creates a local `.env` containing a random 64-hex-digit
   `UF_SECRET`. The CLI reads this file from the working directory.
   `uf token` signs a one-hour HS256 JWT. It defaults to subject `sam` and
   all scopes in the built function catalog. Pass a quoted, space-separated
   list to `--scopes` to choose scopes explicitly.
2. **Verify** — send the JWT as `Authorization: Bearer <token>`.
   The [server](runtime/auth.ml) checks the signature, issuer `uf-local`,
   audience `uf`, expiry, nonempty subject and optional start time.
   The demo token's database role is `member_user`.
3. **Authorize** — standalone functions require every effective scope in the token.
   In the bank example, the [runtime](runtime/registry.ml) forwards the bearer token to
   `POST /rpc/capabilities` on every protected request. It expects a JSON
   map from operation ID to the sorted, space-separated grant string.
   For example, store `finance:access staff` for `balance`. Existing single
   grants stay unchanged. For multiple grants, update the database capability
   query to check all of them as in [bank SQL](examples/bank/init.sql).
   Each database entry must match the operation's own grants exactly.
   In durable mode the runtime uses a service credential for `uf_access`
   and queue operations. The signed subject must hold live grants for the
   workflow and all its steps. The workflow catalog includes the union. To set explicit scopes use
   `uf token sam --scopes "quote:read promotion:apply"`.
4. **Check the resource** — the bank RPC checks the grant again and compares
   the row owner with the signed subject. When adding an RPC, enforce its
   grant and row access in SQL so direct PostgREST calls stay protected.

**Local operator only.** Anyone with the signing key can mint a token for any
subject and scope. The sample also uses this key for database passwords.
Keep `.env` and tokens private. Use separate credentials and a trusted issuer
before deploying beyond this local demo.

## Compare HTTP and MCP access

The build writes the shared function catalog to `.uf/functions.json`.
By default, each immediate function becomes a REST endpoint at `POST /<operation_id>` and a tool
with the same ID. The same JSON object serves as the HTTP body or tool arguments.
HTTP returns the result object. MCP returns it in `structuredContent`.
The build applies this mapping to native and mounted functions alike.

Use the same token for discovery and execution. In the bank example, the
authorization rules give these results.

| Caller | HTTP routes and MCP tools |
| --- | --- |
| Sam with default scopes and seeded grants | All five bank functions |
| Sam with only `planning:read` | `savings_timeline` |
| Sam with only `quote:read` | `double` |
| A new subject with no grant rows | Empty list |
| Missing, expired or invalid token | HTTP 401 |

```sh
curl -sS -H "Authorization: Bearer $limited" "$base/openapi.json"
curl -sS -H "Authorization: Bearer $limited" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' "$base/mcp"
```

### Run a tool from the reference

Open [the live reference](http://127.0.0.1:8787/docs), load Sam's full
token, find the **Planning** section and select **MCP** on `preview_debit`.
Choose **Copy** for the JSON-RPC payload or **Run MCP call** to execute it.
The **Request** tab switches back to HTTP. Edit the input fields to try a
different amount. The static reference supports copying examples offline.

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "tools/call",
  "params": {
    "name": "preview_debit",
    "arguments": {"account_id": 1, "amount": 120}
  }
}
```

The example returns `{"outcome":"shortfall","projected_balance":-20}`
in `result.structuredContent`. The actual balance stays at 100.

To customize examples, add [requests.json](examples/bank/requests.json) in
the project root. Map public IDs to sample input objects. The build validates
them and embeds them in the OpenAPI request bodies. The CLI, HTTP, cURL and MCP tabs share
these examples. Use fictional data because the offline file includes them.

UF checks authorization again on invocation, including calls made by name.

## Grant and revoke without rebuilding

Use a fresh example subject in the seeded bank. Keep the same JWT throughout.
The first call returns 403. Adding a row makes it return `{"doubled":8}`.
Deleting the row restores 403. Sam's grants are unchanged.

```sh
demo=$(uf token guide_demo --scopes quote:read)
call_double() {
  curl -sS -w ' HTTP %{http_code}\n' -H "Authorization: Bearer $demo" \
    -H 'Content-Type: application/json' -d '{"amount":4}' "$base/double"
}
bank_sql() {
  docker compose -p uf-bank exec -T db psql -U postgres -v ON_ERROR_STOP=1 -c "$1"
}
call_double
bank_sql "insert into uf.grants values ('guide_demo','double','quote:read')"
call_double
bank_sql "delete from uf.grants where subject='guide_demo' and fn='double'"
call_double
```

## Build outputs and troubleshooting

The `.uf/` directory contains `server`, `functions.json`, `openapi.json`, `mcp.json`,
`index.html` and `client.ml`. These files describe the whole build.
The live playground and discovery endpoints show the caller's current access.
For immediate calls with string errors, pass the generated OCaml client a `~post` callback that adds the bearer header,
accepts a path and JSON body, and returns JSON in Lwt. The client takes a `~stream` callback for streams
and a `~submit` callback with `~key` and optional scheduling controls for jobs.

| Symptom | Check |
| --- | --- |
| 401 | Use a fresh token from the configured issuer or run `uf token` in the local demo directory. |
| 403 | Compare the JWT scopes, registered scope and subject's grant row. |
| 404 on account lookup | Check the account ID and ownership. |
| 422 | Inspect the declared business error or check required fields and types. |
| 502 | Check PostgREST availability and the declared output fields. |

Stop the server with Ctrl-C. Run `docker compose -p uf-bank down` to remove
the disposable bank containers. For tests, run `uv run test/check.py` in the
source checkout. Add `--bank` only against this checkout's seeded test
database. It temporarily removes and restores a grant.
