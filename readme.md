# Universal Functions

Write a typed OCaml function with a description and a scope. Run `uf build`
to get a CLI command, a REST endpoint, an MCP tool for eligible operations,
a typed client and an interactive OpenAPI reference. Start with a single
file. Add PostgreSQL for live grants or durable work.

[CLI](#call-functions-from-the-terminal) · [Serve and connect MCP](#serve-the-api-and-connect-an-mcp-client) · [Durable jobs](#submit-once-across-transports) · [PostgREST](#mount-postgrest) · [Design](design.md)

## Start with one function

Install UF 0.4 with Homebrew.

```sh
brew tap percolation-labs/uf https://github.com/Percolation-Labs/uf.git
brew install percolation-labs/uf/uf
uf --version
```

If Homebrew asks for trust, review [the formula](Formula/uf.rb), then run
`brew trust --formula percolation-labs/uf/uf` and retry the install.

For a source install, clone the repository and run `export PATH="$PWD:$PATH"`
from its root. The build driver uses Python 3.13 and opam. The server runs as a native OCaml executable.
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

The build discovers each marked declaration and derives codecs and schemas
from the records. Add another declaration to publish another function.
Keep the records flat, with required string or integer fields. Rebuild and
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
uf init --platform orders
cd orders
uf key
docker compose -p uf-exec up -d --wait
uf build
export UF_TOKEN="$(uf token sam)"
uf run quote --units 3 --price 4
uf run installments --units 3 --price 4
uf check
uf serve --port 8788
```

Expect `{"amount":12}` followed by three installment records. In another terminal in `orders`, run `uf token sam`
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

Use `uf status <run_id>` or authenticated `GET /runs/<run_id>` to read
the result. The playground has a **Refresh run** button. MCP adds
`idempotency_key` to the arguments. Reusing a key for the same subject
and operation with different arguments, schedule or build returns HTTP 409.

- **Schedule** with `uf run later --units 3 --price 4 --key order-18 --at $(($(date +%s)+30))`.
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

The platform example sets `"durable": true` in [uf.json](examples/platform/uf.json)
and installs [platform.sql](examples/platform/platform.sql) when creating
its database. Use a fresh example database. Building applies no migrations.
Stop the sample with `docker compose -p uf-exec down`.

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

## How authentication works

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
3. **Authorize** — standalone functions require the signed scope.
   In the bank example, the [runtime](runtime/registry.ml) forwards the bearer token to
   `POST /rpc/capabilities` on every protected request. It expects a JSON
   map from function name to scope. Both native and mounted functions
   require the exact scope in the JWT and the current map.
   In durable mode the runtime uses a service credential for `uf_access`
   and queue operations. The signed subject must hold live grants for the
   workflow and all its steps. Include any distinct internal scopes with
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
For immediate calls, pass the generated OCaml client a `~post` callback that adds the bearer header,
accepts a path and JSON body, and returns JSON in Lwt. The client takes a `~stream` callback for streams
and a `~submit` callback with `~key` and optional scheduling controls for jobs.

| Symptom | Check |
| --- | --- |
| 401 | Mint a fresh token in the directory where you started the server. |
| 403 | Compare the JWT scopes, registered scope and subject's grant row. |
| 404 on account lookup | Check the account ID and ownership. |
| 422 | Check required fields and types. Send integers without quotes. |
| 502 | Check PostgREST availability and the declared output fields. |

Stop the server with Ctrl-C. Run `docker compose -p uf-bank down` to remove
the disposable bank containers. For tests, run `uv run test/check.py` in the
source checkout. Add `--bank` only against this checkout's seeded test
database. It temporarily removes and restores a grant.
