# PostgREST and the bank example

[Universal Functions](../readme.md)

- [Mount PostgREST](#mount-postgrest)
- [How local bank authentication works](#how-local-bank-authentication-works)
- [Compare HTTP and MCP access](#compare-http-and-mcp-access)
- [Grant and revoke without rebuilding](#grant-and-revoke-without-rebuilding)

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
bank directory. The [OCaml functions](../examples/bank/functions.ml) and
[PostgreSQL functions](../examples/bank/init.sql) share one [OpenAPI document](../examples/bank/openapi.json).
Open the [offline reference](../examples/bank/reference.html) locally to explore all five.

| Function | Example input | Expected result |
| --- | --- | --- |
| `double` | `{"amount":4}` | 8 credits |
| `savings_timeline` | `{"target":1000,"saved":225,"monthly":100}` | 775 remaining, 8 deposits |
| `format_money` | `{"minor_units":-7,"currency":"gbp"}` | `GBP -0.07` |
| `get_account` | `{"account_id":1}` | Sam's 100 GBP balance |
| `preview_debit` | `{"account_id":1,"amount":120}` | Shortfall of 20, no balance change |

The preview uses whole credits. Its separate `payments:preview` scope allows
the caller to see the projected balance. Grant it only to users who may see
the balance. [uf.json](../examples/bank/uf.json) selects the RPCs to expose.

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
  The [Compose file](../examples/bank/compose.yaml) exposes the `api` schema.
- **Contract** — the build imports required arguments from the PostgREST
  Swagger POST operation. Declare the JSON result fields under `output`.
  The generated decoder checks them when the RPC returns.
- **Changes** — after a deliberate contract change, run `uf lock`, inspect
  `git diff -- uf.lock`, then rebuild and restart. Commit the reviewed lock.
  Normal builds reject drift. `uf build --offline` skips live comparison.
  Mounted applications still need PostgREST at runtime.
- **Shared configuration** — [init.sql](../examples/bank/init.sql) seeds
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
   The [server](../runtime/auth.ml) checks the signature, issuer `uf-local`,
   audience `uf`, expiry, nonempty subject and optional start time.
   The demo token's database role is `member_user`.
3. **Authorize** — standalone functions require every effective scope in the token.
   In the bank example, the [runtime](../runtime/registry.ml) forwards the bearer token to
   `POST /rpc/capabilities` on every protected request. It expects a JSON
   map from operation ID to the sorted, space-separated grant string.
   For example, store `finance:access staff` for `balance`. Existing single
   grants stay unchanged. For multiple grants, update the database capability
   query to check all of them as in [bank SQL](../examples/bank/init.sql).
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

To customize examples, add [requests.json](../examples/bank/requests.json) in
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
