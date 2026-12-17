# Universal Functions

Write a typed function, describe what it does and declare who can use it.
Run `uf build` to generate its interfaces. Start with one file for a standalone
app. Add the bank example for live grants per user.

## Start with one function

Install the CLI from this repository with Homebrew.

```sh
brew tap percolation-labs/uf https://github.com/Percolation-Labs/uf.git
brew install percolation-labs/uf/uf
```

If Homebrew asks for trust, review [the formula](Formula/uf.rb), then run
`brew trust --formula percolation-labs/uf/uf` and retry the install.

Alternatively, clone the repository and put its root on PATH. The build
driver uses Python 3.13 and opam. The server runs as a native OCaml executable.
With an active opam switch (tested on OCaml 5.4.1), run `uf setup` once.
If you are new to opam, run `opam init --bare` and
`opam switch create uf-demo 5.4.1` first.

```sh
uf init hello
cd hello
uf build
uf token
uf serve
```

Paste the token into [the playground](http://127.0.0.1:8787/docs), click
**Load functions**, and run `split` with 100 credits and 3 people.
Expect 33 each with 1 left over. To change the port, run `uf serve --port 8888`
and open the corresponding loopback URL.

Every build also writes a self-contained OpenAPI reference to `.uf/index.html`.
Open it directly to search by group, operation ID, description or scope, filter by OCaml or
PostgreSQL, inspect schemas and copy example calls. It lists every published
function and explicitly mounted RPC. The live playground adds **Run request**
and filters the list using the current token. Use **Download JSON** for
the matching OpenAPI 3.1 document.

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
  tool name, client method and grant key. Changing it requires updating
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
   With a mount, the [runtime](runtime/main.ml) forwards the bearer token to
   `POST /rpc/capabilities` on every protected request. It expects a JSON
   map from function name to scope. Both native and mounted functions
   require the exact scope in the JWT and the current map.
4. **Check the resource** — the bank RPC checks the grant again and compares
   the row owner with the signed subject. When adding an RPC, enforce its
   grant and row access in SQL so direct PostgREST calls stay protected.

**Local operator only.** Anyone with the signing key can mint a token for any
subject and scope. The sample also uses this key for database passwords.
Keep `.env` and tokens private. Use separate credentials and a trusted issuer
before deploying beyond this local demo.

## Compare HTTP and MCP access

The build writes the shared function catalog to `.uf/functions.json`.
Each function becomes a REST endpoint at `POST /<operation_id>` and a tool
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
them and embeds them in the OpenAPI request bodies. HTTP, cURL and MCP share
these examples. Use fictional data because the offline file includes them.

For an MCP client choose Streamable HTTP, set the endpoint to
`http://127.0.0.1:8787/mcp` and configure the same bearer header.
Calling a hidden tool by name also fails.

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
Pass the generated OCaml client a `~post` callback that adds the bearer header,
accepts a path and JSON body, and returns JSON in Lwt.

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
