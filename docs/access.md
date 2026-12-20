# Shared policies and authentication

[Universal Functions](../readme.md)

- [Share grants and resource pools](#share-grants-and-resource-pools)
- [Choose protocols and discovery](#choose-protocols-and-discovery)
- [Connect Keycloak or another OIDC issuer](#connect-keycloak-or-another-oidc-issuer)

## Share grants and resource pools

A finance team can require `staff` for the whole project and `finance:access`
for every function in its finance module. An audit also requires `audit:read`.
Both operations share a single slot for the reporting service.

Define the shared values in optional [policies.ml](../examples/policies/policies.ml).

```ocaml
let standard = Policy.security (Security.require [ "staff" ])
let finance = Security.require [ "finance:access" ]
let compute = Pool.named "compute" ~concurrency:1 ~timeout:5 ~max_input_bytes:4096
let reporting = Policy.create ~security:finance ~pool:compute
```

In [functions.ml](../examples/policies/functions.ml), put one `[@@@policy ...]`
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

From the source checkout, try the [example](../examples/policies) with two different tokens.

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
  See [runtime limits](../runtime/best-practices.md) for concurrency and timeout behavior.

Inspect `uf run audit --help`, the [reference](../examples/policies/reference.html)
or the [OpenAPI file](../examples/policies/openapi.json). The `x-scopes` array
lists the grants for a security context or a multi-grant operation. `x-resources` describes the pools and limits.
The MCP tool input schema includes the same extensions. Discovery and
invocation check the same effective grants.

## Choose protocols and discovery

Use named policies in `policies.ml` to curate the protocols for an operation.
The [profiles example](../examples/profiles) keeps all four operations on HTTP,
three on gRPC and two on MCP:

```ocaml
let standard = Policy.security (Security.require [ "read" ])
let agent_tools = Policy.protocols [ Http; Mcp; Grpc ]
let backend = Policy.protocols [ Http; Grpc ]
let rest_only = Policy.protocols [ Http ]
```

Apply `[@@policy backend]` to a function or `[@@@policy backend]` inside a
module, before its declarations. A project default works the same way.
`Policy.combine` composes protocol profiles with security and resource policies.
Each level intersects the allowed protocols; a child cannot restore a protocol
removed by its parent. For example, applying `agent_tools` inside a `backend`
module still excludes MCP. Use a broad project default and narrower modules or
functions when only selected operations should become tools.

| Operation in the example | HTTP | MCP | gRPC | Required grants |
| --- | --- | --- | --- | --- |
| `quote` | yes | yes | yes | `read` |
| `audit` | yes | yes | yes | `read`, `audit:read` |
| `reconcile` | yes | no | yes | `read` |
| `report` | yes | no | no | `read` |

The protocol surface is resolved at build time. Discovery and invocation then
intersect that surface with the caller's signed scopes and, when configured,
live subject grants. A logged-in caller with only `read` sees `quote` in MCP,
while one with both grants sees `quote` and `audit`. Neither sees `reconcile`
or `report` in MCP. Every call and durable resume checks the same restrictions;
knowing an operation name or run ID does not grant access.

The generated OpenAPI, MCP catalogue, protobuf service and HTTP clients follow
these selections. `.uf/functions.json` records each operation's effective
`protocols`; `uf diff` reports changes. Temporarily disabling gRPC retains the
locked wire identities, so re-enabling it still checks against the published types. `Policy.protocols []` leaves a published
operation available to the authenticated local runner only. It does not make
it an internal workflow step: use `[@@exposure Internal]` for that.
Streaming operations remain HTTP-only. For compatibility, the older
`[@@exposure Http]` excludes MCP but still permits gRPC; prefer explicit
protocol sets for new profiles. With no profile, the existing defaults remain.

### Anonymous discovery

Discovery requires authentication by default. Opt in independently for each
protocol in `uf.json`, then rebuild and restart:

```json
{"anonymous_discovery": ["http", "mcp", "grpc"]}
```

Use a subset of this list to enable only those protocols, or `[]` to disable
anonymous discovery. Merge the setting into any existing configuration.

| Protocol | Listing endpoint |
| --- | --- |
| HTTP | `GET /openapi.json` |
| MCP | `tools/list` at `POST /mcp`; initialization and ping also work anonymously |
| gRPC | `uf.discovery.v1.Discovery/List`, described by `.uf/discovery.proto` |

Without credentials, an enabled listing describes all operations published on
that protocol, regardless of user grants. With valid credentials, it shows
only the operations that caller may access. Invalid or expired credentials
are rejected rather than downgraded to anonymous. Anonymous discovery publishes
names, descriptions and contract metadata; it never enables invocation,
durable submission, resume or run-status access.

The gRPC listing is a unary UF discovery service returning names, descriptions
and required scopes. It is not the standard gRPC server-reflection service.
Generate a client from `.uf/discovery.proto` with the same compiler used for
`.uf/uf.proto`. An authenticated listing works even when anonymous discovery
is disabled.

Run the real transport and grant-revocation checks with
`uv run test/visibility.py`. They use disposable Docker containers and also
exercise profiles inherited by modules, protocol-specific durable operations,
generated contracts and clients, and the default-deny discovery setting.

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
