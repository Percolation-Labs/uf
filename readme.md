# Configure Universal Functions

Write a typed OCaml function, register its scope and run `uf build`. The
same declaration drives the HTTP endpoint, MCP tool and client types.
Start with the standalone example to learn the build. Use the bank example
when you want to grant functions to individual users.

## Start with one function

With `uf` on PATH and an active opam switch (tested on OCaml 5.4.1), run
`uf setup` once. The Homebrew package provides the Python build driver.
The generated server runs as a native OCaml executable.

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

## Configure a native function

The standalone project needs only [functions.ml](examples/functions.ml).
The PPX reads the typed declaration. The final line registers the tool and
its required scope. To add another function, include its pair in the same list.

```ocaml
type request = { total : int; people : int } [@@deriving yojson, jsonschema]
type receipt = { each : int; remainder : int } [@@deriving yojson, jsonschema]

let%mcp.tool (split [@mcp.description "Split whole credits evenly."]) :
    request -> (receipt, string) result =
 fun q ->
  if q.total < 0 || q.people <= 0 then Error "Invalid group or total"
  else Ok { each = q.total / q.people; remainder = q.total mod q.people }

let functions = [ ("quote:read", split) ]
```

This exports `POST /split` and the MCP tool `split`. Both require
`quote:read`. Keep the fields flat and required, using strings or integers.
Run `uf build` and restart the server after changing code or scopes.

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

[uf.json](examples/bank/uf.json) selects the RPCs to expose. The example
combines native `double` with the database function `get_account`.

```json
{
  "postgrest": "http://127.0.0.1:3391",
  "mount": {
    "get_account": {
      "scope": "accounts:read",
      "output": {"owner": "string", "balance": "integer", "currency": "string"}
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
   all scopes in the built OpenAPI document. Pass a quoted, space-separated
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

Use the same token for discovery and execution. In the bank example, the
authorization rules give these results.

| Caller | HTTP routes and MCP tools |
| --- | --- |
| Sam with both scopes and seeded grants | `double`, `get_account` |
| Sam with only `quote:read` | `double` |
| A new subject with no grant rows | Empty list |
| Missing, expired or invalid token | HTTP 401 |

```sh
curl -sS -H "Authorization: Bearer $limited" "$base/openapi.json"
curl -sS -H "Authorization: Bearer $limited" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' "$base/mcp"
```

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

The `.uf/` directory contains `server`, `openapi.json`, `mcp.json`,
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
