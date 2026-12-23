# Webhooks Example (Inbound HMAC + Outbound Signed Delivery)

Demonstrates both sides of webhooks in UF with zero Postgres:

1. **Inbound (`receive_webhook`)**: declares `[@@webhook ("X-Hub-Signature-256", "WEBHOOK_SECRET")]`.
   UF verifies constant-time HMAC-SHA256 over the raw request bytes before running the handler,
   synthesizes a least-privilege actor (`webhook:receive_webhook`), and deduplicates retries via
   `Recollect.Log.append ~expected_rev:0L`.
2. **Outbound (`send_webhook`)**: signs outgoing JSON payloads with `OUTBOUND_WEBHOOK_SECRET`,
   delivers them over HTTP(S), and records delivery receipts in `Recollect.Log`.

## Quick start

```sh
cd examples/webhooks
uf build
WEBHOOK_SECRET=topsecret OUTBOUND_WEBHOOK_SECRET=topsecret uf serve --port 8787
```

Send a signed inbound webhook (no Bearer token required):

```sh
BODY='{"event_id":"evt-1","event_type":"push","source":"github","summary":"main updated"}'
SIG="sha256=$(printf '%s' "$BODY" | openssl dgst -sha256 -hmac topsecret -hex | awk '{print $NF}')"
curl -sS -X POST http://127.0.0.1:8787/receive_webhook \
  -H "Content-Type: application/json" \
  -H "X-Hub-Signature-256: $SIG" \
  -H "X-GitHub-Delivery: evt-1" \
  -d "$BODY"
```

Check health:

```sh
curl -sS http://127.0.0.1:8787/health
```
