# Installing and running UF

[Universal Functions](../readme.md)

- [Start with one function](#start-with-one-function)
- [Call functions from the terminal](#call-functions-from-the-terminal)
- [Serve the API and connect an MCP client](#serve-the-api-and-connect-an-mcp-client)
- [Install the Claude Desktop extension](#install-the-claude-desktop-extension)
- [Build outputs and troubleshooting](#build-outputs-and-troubleshooting)

## Start with one function

Install UF 0.5 with Homebrew. For a source install, clone the repository
and run `export PATH="$PWD:$PATH"` from its root instead.

```sh
brew tap percolation-labs/uf https://github.com/Percolation-Labs/uf.git
brew install percolation-labs/uf/uf
uf --version
```

For an existing installation, run `brew update` and `brew upgrade percolation-labs/uf/uf`.
If Homebrew asks for trust, review [the formula](../Formula/uf.rb), then run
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
A timed-out handler can still finish. Check the [runtime limits and retry guidance](../runtime/best-practices.md)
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

## Install the Claude Desktop extension

The source checkout writes `.uf/desktop.mcpb` on every successful build.
Run `uf setup` after upgrading the source driver to install the camlzip
dependency. Building the bundle needs no Node installation. Its two files
are a manifest and a small Node entry point for the desktop host.

1. Launch `uf serve` in the built project.
2. Open `.uf/desktop.mcpb` in Claude Desktop. On macOS, run
   `open .uf/desktop.mcpb` from the project directory. Review the local
   extension and confirm installation.
3. Set the port to the one used by your trusted UF server (default 8787).
   Enter a scoped token in the sensitive access token field without a
   Bearer prefix. For the starter, run `uf token sam --scopes quote:read`
   in another terminal. Replace the demo token after one hour. For OIDC,
   use your issuer's token.
4. Ask Claude to list the tools and split 100 credits between 3 people.

The desktop host starts the adapter over stdio. It forwards messages only
to `127.0.0.1` on the configured port at `/mcp`. It never starts a
server, follows a redirect, mints a token or retries a call. UF still filters
discovery and execution for the caller. Rebuild, restart UF and reconnect the
client to refresh tools. The bundle name uses the project folder name.
Use distinct names and ports for projects you connect simultaneously.

For an existing Node stdio server outside UF, run
`uf bundle --node entry.cjs my-server` in a separate packaging directory.
It writes the same output path and packages exactly that self-contained
CommonJS file with a generated manifest. Bundle dependencies first.
Inspect the file for credentials and trust its behavior before installing.
It runs directly and owns its own authentication and access policy.

## Build outputs and troubleshooting

The `.uf/` directory contains `server`, `functions.json`, `openapi.json`, `mcp.json`,
`desktop.mcpb`, `index.html` and `client.ml`.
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
