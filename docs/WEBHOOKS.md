# Webhook payloads and a sample receiver

Every request carries these headers:

| Header | Meaning |
|---|---|
| `Idempotency-Key` | Delivery ID (lower-case UUID). **Identical on every retry.** De-duplicate on it. |
| `X-Capture-Id` | Capture ID (UUID) |
| `X-Capture-Delivery-Id` | Same value as the idempotency key |
| `X-Capture-Type` | `text` or `voice` |
| `X-Capture-Created-At` | ISO 8601 UTC |
| `X-Capture-Test: true` | Only on *Test Connection* requests. Do not store these. |
| `Authorization` | Per destination: `Bearer <token>` or `Basic …` |

Respond **2xx** to acknowledge. 408/429/5xx are retried (honouring `Retry-After`); 401/403/404/other 4xx are treated as permanent until the user fixes the destination and taps Retry.

## Text note

`Content-Type: application/json`
```json
{"createdAt":"2026-11-24T20:31:00Z","id":"0d7c5f0e-3c1a-4d0e-9b1f-2a6f4f1b7a10","source":"iphone","text":"The original captured thought.","type":"text"}
```

`Content-Type: text/markdown` (YAML front matter optional)
```markdown
---
id: 0d7c5f0e-3c1a-4d0e-9b1f-2a6f4f1b7a10
type: text
createdAt: 2026-11-24T20:31:00Z
source: iphone
---

The original captured thought.
```

`Content-Type: text/plain`: the text, unmodified.

## Voice note

Metadata object (sent as the `metadata` part, in the JSON body, or as the folder sidecar):
```json
{"createdAt":"2026-11-24T20:31:00Z","durationSeconds":84.2,"filename":"2026-11-24_20-31-00_0d7c5f0e-3c1a-4d0e-9b1f-2a6f4f1b7a10.m4a","id":"0d7c5f0e-3c1a-4d0e-9b1f-2a6f4f1b7a10","mimeType":"audio/mp4","source":"iphone","type":"voice"}
```

**Multipart (default)**: `multipart/form-data` with part `metadata` (`application/json`) and part `file` (`audio/mp4`, filename as above). Field names are configurable per destination.

**Raw M4A**: body is the audio file, `Content-Type: audio/mp4`, plus `Content-Disposition: attachment; filename="…"`, `X-Capture-Filename`, `X-Capture-Duration-Seconds`.

**JSON + Base64**: the metadata object with one extra key, `audioBase64`. Opt-in only; the file is streamed to disk in chunks while being encoded, but your server must buffer it.

**Folder destinations** write `<timestamp>_<uuid>.m4a` and `<timestamp>_<uuid>.json`; the sidecar is written last, so its presence implies a complete audio file. Text notes are written as `<timestamp>_<uuid>.txt|.md|.json`. Names are deterministic, so a retry overwrites rather than duplicates.

## Sample receiver

[`examples/receiver.py`](examples/receiver.py): standard-library Python, handles every format above, checks a bearer token, and de-duplicates on `Idempotency-Key`.

```bash
python3 docs/examples/receiver.py --port 8787 --token secret123 --out ./inbox
```

In the app: Settings → Add Destination → Webhook
- URL `http://<your-mac>.local:8787/hook` (plain HTTP is accepted only for local hosts: `localhost`, `*.local`, IP addresses)
- Authentication → Bearer token → `secret123`
- Tap **Test Connection**; the receiver prints `test connection OK`.

For anything off your local network use HTTPS (a reverse proxy or a tunnel in front of the receiver).

Quick check without the app:
```bash
curl -H "Authorization: Bearer secret123" -H "Idempotency-Key: demo-1" -H "Content-Type: application/json" \
     -d '{"id":"demo","type":"text","createdAt":"2026-11-24T20:31:00Z","text":"hello","source":"iphone"}' \
     http://localhost:8787/hook
```
