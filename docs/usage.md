# Installing and running UF

[Universal Functions](../readme.md)

- [Start with one function](#start-with-one-function)
- [Call functions from the terminal](#call-functions-from-the-terminal)
- [Serve the API and connect an MCP client](#serve-the-api-and-connect-an-mcp-client)
- [Install the Claude Desktop extension](#install-the-claude-desktop-extension)
- [Build outputs and troubleshooting](#build-outputs-and-troubleshooting)

## Start with one function

Choose Homebrew or the source checkout below. Both need an opam switch
and the protobuf compiler to build your functions. Docker is only needed
for the database-backed examples.

### Homebrew

```sh
brew tap percolation-labs/uf https://github.com/Percolation-Labs/uf.git
brew install percolation-labs/uf/uf
uf --version
```

For checkout and PATH diagnostics, run `type -a uf` and `uf --build-info`.
The latter prints the resolved executable, its digest and the source directory.
`--version` includes a build identifier covering the launcher and installed CLI/runtime files.
It distinguishes changed source payloads as well as launchers. Older binaries
without this suffix do not prove an installed copy contains
unreleased checkout changes. If an older binary rejects a documented command,
use the checkout's absolute `uf` path or upgrade the installed package.
The executable digest identifies the bootstrap binary, not the entire source tree.

`uf init .` can add a scaffold to an existing directory, including one initialized
by BotBoard. It refuses existing scaffold filenames before writing anything and
preserves existing `.gitignore` entries.

For an existing installation, run `brew update` and `brew upgrade percolation-labs/uf/uf`.
If Homebrew asks for trust, review [the formula](../Formula/uf.rb), then run
`brew trust --formula percolation-labs/uf/uf` and retry the install.

### From source

On macOS, install the build tools, then clone UF:

```sh
brew install opam ocaml protobuf zlib
git clone https://github.com/Percolation-Labs/uf.git
cd uf
export PATH="$PWD:$PATH"
```

Keep this checkout: the `uf` launcher uses its adjacent `cli`, `runtime` and
`examples` directories. This PATH change applies to the current terminal;
use the same installation in any second terminal.

### Prepare the compiler and build

The CLI, build driver and application server run as native OCaml executables.
UF uses opam and Dune to build projects. Its core integration tests are also
OCaml; TypeScript and desktop clients are separate optional examples.
Use an active opam switch (tested on OCaml 5.4.1).
If you do not have a switch yet:

```sh
opam init --bare
opam switch create uf-demo 5.4.1
eval "$(opam env --switch=uf-demo --set-switch)"
```

With an existing switch, activate it using `eval "$(opam env)"` instead.
The first `uf setup` downloads and builds dependencies and can take several
minutes. Allow opam to install any system libraries it reports as missing.
Later projects reuse them. Run setup again after upgrading UF.
Choose a new directory name if `hello` already exists.

```sh
uf setup
uf doctor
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

`uf serve` listens on `127.0.0.1:8787` (HTTP/MCP) and `127.0.0.1:8788` (gRPC).
`uf serve --port P` always binds both `P` (HTTP/MCP) and `P+1` (gRPC), so use
`uf serve --port 8789` (or `--port 8888`) when running a second server alongside
the default one. The same process serves the playground, REST and MCP.
Rebuild and restart it when the function declarations change.

| Path | How to use it |
| --- | --- |
| [`/docs`](http://127.0.0.1:8787/docs) | Open in a browser and paste a project token to load functions. |
| `GET /openapi.json` | Fetch the OpenAPI document for the current caller. |
| `POST /<operation_id>` | Send the input record as JSON. |
| `GET /<operation_id>?run_id=<id>` | Resume the same durable operation and receive its typed output when ready. |
| `POST /mcp` | Connect with an MCP Streamable HTTP client. |
| `GET /runs/{id}` | Read your run's discriminated state and typed result when durable execution is enabled. |

UF also listens for gRPC on the next loopback port (for example, HTTP 8787
and gRPC 8788). `.uf/uf.proto` contains the generated operation-specific
messages and service. Send the same bearer token as gRPC metadata:
`authorization: Bearer <token>`. Durable RPCs accept a submit or resume
request case and return a typed protobuf `oneof` outcome. Infrastructure
failures use standard gRPC status codes. Stream operations remain available
over HTTP NDJSON and are omitted from the generated gRPC service.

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
`structuredContent`. With the platform example on port 8789, connect to
`http://127.0.0.1:8789/mcp` using a token from that project. Sam can call
`quote`, `estimate` and `review`.

Durable MCP tools return a typed `Pending` result with the operation name and
run ID. Call that same tool with `{"run_id":"..."}` to resume; it returns a
typed pending or terminal result. A generic `GET /runs/{id}` view is available
for clients such as Studio that need cross-operation status browsing.

**Streamable HTTP** describes how MCP messages travel. UF replies with JSON.
Functions that yield a sequence stream records through HTTP NDJSON and the
CLI. UF leaves these functions out of the MCP tool list.

## Install the Claude Desktop extension

### From a UF project on your Mac

Claude Desktop launches a local extension. Its adapter forwards MCP requests
to your running UF server. Only the port and a scoped bearer token go in
the extension settings. Your project stays on your Mac.

```text
Claude Desktop → local stdio adapter → http://127.0.0.1:8787/mcp → authorized UF tools
```

Use the source checkout for this recipe until your installed CLI supports
`uf bundle --help`. From the checkout root, with an active opam switch, run
the following once. Setup installs the camlzip dependency.

```sh
export PATH="$PWD:$PATH"
uf setup
uf doctor
uf init hello
cd hello
uf build
open -a Claude .uf/desktop.mcpb
uf serve
```

For an existing project, skip `uf init hello` and change to the directory
containing your `functions.ml`. Leave the server running. In another
terminal, use the same UF installation and project directory to create a
token. For the starter project on macOS, copy it directly to the clipboard.

```sh
uf token sam --scopes quote:read | pbcopy
```

1. Review the extension in Claude Desktop and confirm installation. If
   opening the file did not start the installer, use the local extension
   manager in [Claude Desktop settings](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop).
2. Set **UF port** to `8787`, or your custom `uf serve --port` value.
   Paste the token into **Access token** without the Bearer prefix. Use a
   port served by your own trusted UF process. With OIDC, use a token
   from your configured issuer instead.
3. In a new chat, ask Claude to use the `split` tool to divide 100 credits
   among 3 people. Expect 33 each with 1 left over. Check the tool invocation
   in the conversation to confirm Claude actually called UF.

### What changes after a rebuild?

Each successful `uf build` writes `.uf/desktop.mcpb`. It contains only a
manifest and a Node adapter. It contains no function code, tool list or
credentials. UF applies the caller’s current grants when Claude lists or
calls tools. After changing a function, rebuild, restart UF and reconnect
the extension to refresh discovery. Reinstall when the adapter changes.
Use distinct project folder names and ports for simultaneous projects.

| Symptom | Check |
| --- | --- |
| Missing bundle | Check which `uf` is on PATH and run `uf build` from the project directory. |
| Connection error | Start `uf serve` on the configured loopback port. Verify effects before retrying a write. |
| Authorization error | Replace the token in extension settings. Local demo tokens expire after one hour. |
| Tool missing | Check scopes and live grants. Streaming and internal functions are excluded. |

### Package a standalone Node server

A project with its own stdio MCP server can reuse the archive writer.
That project owns its build instructions, credentials and runtime. From
a separate packaging directory, run the following with a self-contained
CommonJS entry point.

```sh
uf bundle --node entry.cjs my-server
open -a Claude .uf/desktop.mcpb
```

This command replaces the bundle at that path. It embeds the supplied
file verbatim with a generated manifest. Bundle dependencies first and
inspect the file for credentials. Claude runs it directly without `uf serve`.

## Build outputs and troubleshooting

Run `uf doctor` to inspect the selected opam compiler, Dune, protobuf compiler,
runtime libraries and the two loopback ports. It works even before `uf setup`
succeeds and reports when the shell uses a different OCaml compiler. An occupied
port may simply mean your server is already running. Use `--port 8888` to check
another HTTP/gRPC pair, or `--postgrest http://127.0.0.1:3392` to probe a database
API. The probe checks reachability, not queue migrations or application grants.
It makes no configuration or credential changes.

The generated gRPC adapter supports records, nested records, optional fields,
flat arrays, scalar values, string enums and declared domain-error cases.
Nested arrays and other unsupported schema shapes fail with the generated
operation/type path. Stream operations use HTTP NDJSON. Serving is loopback
only; TLS termination, remote routing and production database operations are
deployment responsibilities, not an automatic UF hosting service.


The `.uf/` directory contains `server`, `functions.json`, `openapi.json`, `mcp.json`,
`desktop.mcpb`, `index.html`, `client.ml`, `client.ts` and `uf.proto`.
Commit the generated `uf-proto.lock` in the project root; keep `.uf/` ignored.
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
the disposable bank containers. For tests, run `./test/run contracts` in the
source checkout. `./test/run integration` creates its own disposable databases
and exercises grant revocation without touching the bank demo.
