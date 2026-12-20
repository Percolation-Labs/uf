# One call, then durable work

[Universal Functions](../readme.md)

With UF installed, an active opam switch and Docker running:

```sh
uf setup
uf doctor
uf init --platform demo
cd demo
uf key
docker compose up -d --wait
uf doctor --postgrest http://127.0.0.1:3392
uf build
export UF_TOKEN="$(uf token sam)"
uf quote --units 3 --price 4
# {"amount":12}
uf estimate --units 3 --price 4 --key first-estimate
# A receipt containing run_id and state: queued
```

Copy the receipt's `run_id`. With no worker running, the work stays in the
database. You can close the terminal, reopen this directory and continue:

```sh
export UF_TOKEN="$(uf token sam)"
uf worker --once
uf status YOUR_RUN_ID
# state: succeeded, result: {"amount":12}
```

`uf worker` runs continuously; Ctrl-C stops it after its current step.
Restart it to pick up queued work. If a worker crashes mid-step, another
worker can reclaim the job after its lease expires. Effects must be
idempotent because a reclaimed step may run again.

Run `uf serve` in another terminal. HTTP and MCP are on port 8787, gRPC
on 8788. Resume this same operation over HTTP:

```sh
curl -H "Authorization: Bearer $UF_TOKEN" \
  'http://127.0.0.1:8787/estimate?run_id=YOUR_RUN_ID'
# {"amount":12}
```

The MCP equivalent is `estimate` with `{"run_id":"YOUR_RUN_ID"}`.
The gRPC equivalent is the generated `Estimate` RPC's `resume` case.
Neither starts a second job. Commit `uf-proto.lock` with your source to keep
protobuf identities stable across builds.

Stop `uf serve` with Ctrl-C. `docker compose stop` preserves this demo's
container data for `docker compose start`; `docker compose down` removes
the demo containers; a later `up` starts a fresh demo database. Use a persistent database for
real work. See [execution and upgrades](execution.md#upgrading-with-unfinished-work)
for deployment boundaries.
