#!/usr/bin/env python3
"""Minimal Capture webhook receiver (Python 3.9+, standard library only).

    python3 receiver.py --port 8787 --token secret123 --out ./inbox

Accepts every delivery format Capture can send:
  * text   : application/json | text/markdown | text/plain
  * voice  : multipart/form-data (fields `metadata` + `file`), raw audio/mp4 body, or JSON with `audioBase64`

It de-duplicates on the Idempotency-Key header, which Capture keeps identical across retries.
Delivery is at-least-once: exactly-once *processing* is this receiver's job, and the key is how you do it.

For a phone on the same Wi-Fi use the Mac's address, e.g. http://my-mac.local:8787/hook. Plain HTTP is accepted by
the app only for local hosts. For anything else use HTTPS (e.g. a tunnel or reverse proxy).
"""
import argparse, base64, json, os, sys
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

args = None
seen = set()


class Handler(BaseHTTPRequestHandler):
    def _reply(self, code, body=b"ok"):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if args.token and self.headers.get("Authorization") != f"Bearer {args.token}":
            return self._reply(401, b"bad token")
        length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(length)
        key = self.headers.get("Idempotency-Key", "")
        ctype = self.headers.get("Content-Type", "")
        cid = self.headers.get("X-Capture-Id", "unknown")

        if self.headers.get("X-Capture-Test") == "true":
            print("test connection OK")
            return self._reply(200, b"test received")
        if key and key in seen:
            print(f"duplicate delivery {key}: acknowledged, not reprocessed")
            return self._reply(200, b"duplicate")

        os.makedirs(args.out, exist_ok=True)
        if ctype.startswith("multipart/form-data"):
            msg = BytesParser(policy=policy.default).parsebytes(
                b"Content-Type: " + ctype.encode() + b"\r\n\r\n" + body)
            for part in msg.iter_parts():
                name = part.get_param("name", header="content-disposition")
                payload = part.get_payload(decode=True)
                if name == "metadata":
                    meta = json.loads(payload)
                    with open(os.path.join(args.out, meta["filename"] + ".json"), "wb") as f:
                        f.write(payload)
                elif name == "file":
                    filename = part.get_filename() or cid + ".m4a"
                    with open(os.path.join(args.out, os.path.basename(filename)), "wb") as f:
                        f.write(payload)
            print(f"stored voice note {cid} (multipart)")
        elif ctype.startswith("audio/"):
            name = self.headers.get("X-Capture-Filename", cid + ".m4a")
            with open(os.path.join(args.out, os.path.basename(name)), "wb") as f:
                f.write(body)
            print(f"stored voice note {cid} (raw)")
        elif ctype.startswith("application/json"):
            doc = json.loads(body)
            if "audioBase64" in doc:
                audio = base64.b64decode(doc.pop("audioBase64"))
                with open(os.path.join(args.out, os.path.basename(doc["filename"])), "wb") as f:
                    f.write(audio)
                with open(os.path.join(args.out, doc["filename"] + ".json"), "w") as f:
                    json.dump(doc, f, indent=2)
                print(f"stored voice note {cid} (json+base64)")
            else:
                with open(os.path.join(args.out, f"{doc['id']}.json"), "w") as f:
                    json.dump(doc, f, indent=2, ensure_ascii=False)
                print(f"stored text note {doc['id']}: {doc['text'][:60]!r}")
        else:  # text/plain, text/markdown
            ext = "md" if "markdown" in ctype else "txt"
            with open(os.path.join(args.out, f"{cid}.{ext}"), "wb") as f:
                f.write(body)
            print(f"stored text note {cid} ({ext})")
        if key:
            seen.add(key)           # use a database in production
        self._reply(200)

    do_PUT = do_POST

    def log_message(self, *a):      # keep notes out of the log
        pass


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, default=8787)
    p.add_argument("--token", default="")
    p.add_argument("--out", default="./inbox")
    args = p.parse_args()
    print(f"listening on :{args.port}, writing to {args.out}", file=sys.stderr)
    ThreadingHTTPServer(("", args.port), Handler).serve_forever()
