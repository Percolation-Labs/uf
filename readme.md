# uf

Write a typed OCaml function in [functions.ml](examples/functions.ml), derive
its JSON codecs and schemas, and register it with one scope. The build emits
a native server, OpenAPI, MCP tools, HTML and an OCaml client in `.uf/`.

## Start

Use the local Homebrew tap or put this checkout on PATH. The build driver
uses Python 3.13 and opam. Applications run as compiled OCaml executables.
With a configured opam switch (tested on OCaml 5.4.1), run `uf setup` once.

```sh
uf init hello
cd hello
uf build
uf token
uf serve
```

Paste the one-hour local JWT into [the playground](http://127.0.0.1:8787/docs).
Try `split` with 100 credits and 3 people. Or from the project directory run

```sh
curl -H "Authorization: Bearer $(uf token)" -H 'Content-Type: application/json' \
  -d '{"total":100,"people":3}' http://127.0.0.1:8787/split
```

Use the same bearer header at `POST /mcp` (Streamable HTTP) or
`GET /openapi.json`. Standalone access uses signed scopes. The generated
`.uf/client.ml` takes a `~post` callback for transport and authentication.
The callback accepts a path and JSON body and returns JSON in Lwt.
Rebuild and restart after a source change.

## Mount PostgREST

Stop the first server. In a new directory with Docker Compose available run

```sh
uf init --bank bank
cd bank
uf key
docker compose -p uf-bank up -d --wait
uf build
uf token
uf serve
```

The [bank example](examples/bank) exposes native `double` and mounted
`get_account` (try account 1). Both require the JWT scope and a current
`uf.grants` row. The database also checks ownership. Currency comes from
`uf.settings`. To see discovery narrow, try `uf token sam --scopes quote:read`.
Use `docker compose -p uf-bank down` to stop the disposable sample database.

List RPCs, scopes and expected result fields in `uf.json`. PostgREST describes
the inputs but omits JSON result fields. `uf lock` captures the selected POST
contracts. Review and commit `uf.lock`. Builds check for drift by default.
`uf build --offline` trusts the lock. Runtime calls still require the database.
Typed RPC bindings are in `.uf/app/mounted.ml`.

## Limits

Local read-only starter. Required flat string and integer records only.
No hosted identity provider, write replay, agent runtime or tracing.
Keep `.env` and tokens private. The token issuer is a local operator command.
Use `uv run test/check.py` in this checkout. Add `--bank` only with the
checkout's seeded test database running. It temporarily removes a grant.
