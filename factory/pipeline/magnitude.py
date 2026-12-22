#!/usr/bin/env python3
"""magnitude.py — the factory's host-side half of the Magnitude engine.

  check   refuse (exit 5) unless Magnitude is local-only, pinned and closed
  serve   the only route a worker has to Magnitude: one path, one model

`serve` exists because Magnitude's network key also signs in to its management
app, where an external provider can be added. So the worker never holds the key
and never reaches the port: this proxy allows POST chat completions for one
model id, adds the key itself, refuses an answer from any other model (Magnitude
serves an unknown id with whatever is loaded), and records each call.

Stdlib only, like every pipeline tool.
"""
from __future__ import annotations

import argparse
import http.client
import http.server
import json
import os
import subprocess
import sys
import threading
import time
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

CHAT = "/inference/v1/chat/completions"
HOME = Path(os.environ.get("FACTORY_MAGNITUDE_DIR", str(Path.home() / "workspace/LocalAI")))
PORT = int(os.environ.get("FACTORY_MAGNITUDE_PORT", "10100"))
VERSION = os.environ.get("FACTORY_MAGNITUDE_VERSION", "0.3.49")
CONTAINER = "magnitude"
# What Ollama's Modelfile for the developer sets. Pi sends none of these, so
# without them the two engines would be sampling differently.
SAMPLING = {"temperature": 1, "top_k": 20, "top_p": 0.95, "min_p": 0, "repeat_penalty": 1}


def key() -> str:
    for line in (HOME / ".env").read_text().splitlines():
        name, _, value = line.partition("=")
        if name == "MAGNITUDE_NETWORK_KEY" and value:
            return value.strip()
    raise SystemExit("magnitude: no MAGNITUDE_NETWORK_KEY in .env")


def check() -> list[str]:
    """Every reason not to trust this Magnitude. Anything unreadable is a reason."""
    why = []
    try:
        cfg = json.loads((HOME / "engines/magnitude/data/.magnitude/config.json").read_text())
        if cfg.get("providers"):
            why.append("external providers are configured")
    except (OSError, ValueError) as e:
        why.append(f"config.json unreadable ({type(e).__name__})")
    try:
        info = json.loads(subprocess.run(["podman", "inspect", CONTAINER], capture_output=True,
                                         text=True, timeout=30, check=True).stdout)[0]
        if not info["ImageName"].endswith(":" + VERSION):
            why.append(f"image is {info['ImageName']}, the pin is {VERSION}")
        if "magnitude.dev:127.0.0.1" not in (info["HostConfig"].get("ExtraHosts") or []):
            why.append("magnitude.dev is not pointed at loopback")
        binds = [b["HostIp"] for v in (info["HostConfig"].get("PortBindings") or {}).values() for b in v]
        if binds != ["127.0.0.1"]:
            why.append(f"port is bound to {binds}, not 127.0.0.1 only")
    except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError) as e:
        why.append(f"cannot inspect the container ({type(e).__name__})")
    try:
        req = urllib.request.Request(f"http://127.0.0.1:{PORT}/inference/v1/models",
                                     headers={"Authorization": "Bearer " + key()})
        with urllib.request.urlopen(req, timeout=30) as r:
            ids = [m["id"] for m in json.load(r)["data"]]
        remote = [i for i in ids if not i.startswith(("local:", "hf:"))]
        if remote:
            why.append(f"models that are not local: {remote}")
    except (OSError, ValueError, KeyError) as e:
        why.append(f"cannot list models ({type(e).__name__})")
    return why


class Proxy(http.server.BaseHTTPRequestHandler):
    model = ""
    secret = ""
    log_file = ""
    tags: dict = {}
    lock = threading.Lock()

    def log_message(self, *a):
        pass

    def refuse(self, code: int, why: str) -> None:
        print(f"magnitude-proxy: refused {self.command} {self.path}: {why}", file=sys.stderr, flush=True)
        body = json.dumps({"error": {"message": why}}).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def do_GET(self):
        self.refuse(403, "only chat completions are served here")

    do_PUT = do_DELETE = do_PATCH = do_GET

    def do_POST(self):
        self.close_connection = True
        if self.path != CHAT:
            return self.refuse(403, "only chat completions are served here")
        try:
            req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            assert isinstance(req, dict)
        except (TypeError, ValueError, AssertionError):
            return self.refuse(400, "body is not a JSON object with a length")
        if req.get("model") != self.model:
            return self.refuse(403, f"this run may only use {self.model}")
        req = {**SAMPLING, **req}
        self.save(req)
        t0, ttft, last, answered = time.monotonic(), None, {}, False
        conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=3600)
        status = 502
        try:
            conn.request("POST", CHAT, json.dumps(req).encode(),
                         {"Authorization": "Bearer " + self.secret, "Content-Type": "application/json"})
            r = conn.getresponse()
            status = r.status
            ctype = r.getheader("Content-Type") or "application/json"
            stream = "event-stream" in ctype
            for chunk in (iter(r.readline, b"") if stream else [r.read()]):
                data = chunk[5:].strip() if stream and chunk.startswith(b"data:") else (b"" if stream else chunk)
                if data and data != b"[DONE]":
                    obj = json.loads(data)
                    if status == 200 and obj.get("model", self.model) != self.model:
                        if not answered:
                            return self.refuse(502, f"Magnitude answered with {obj.get('model')}")
                        break
                    if ttft is None and obj.get("choices"):
                        ttft = time.monotonic() - t0
                    for k in ("usage", "timings"):
                        if obj.get(k):
                            last[k] = obj[k]
                    for c in obj.get("choices") or []:
                        if c.get("finish_reason"):
                            last["done"] = c["finish_reason"]
                if not answered:
                    self.send_response(status)
                    self.send_header("Content-Type", ctype)
                    self.send_header("Connection", "close")
                    self.end_headers()
                    answered = True
                self.wfile.write(chunk)
                self.wfile.flush()
        except (OSError, ValueError, http.client.HTTPException) as e:
            if not answered:
                self.refuse(502, f"Magnitude failed: {type(e).__name__}")
        finally:
            conn.close()
            self.record(status, stream_flag=bool(req.get("stream")), wall=time.monotonic() - t0,
                        ttft=ttft, last=last)

    def save(self, req):
        """The exact request, for replaying this work against another setting."""
        if not self.log_file:
            return
        d = os.path.join(os.path.dirname(self.log_file), "requests")
        try:
            os.makedirs(d, exist_ok=True)
            Path(d, f"{time.time_ns()}-{self.tags.get('step', 'call')}.json").write_text(json.dumps(req))
        except OSError as e:
            print(f"magnitude-proxy: request not saved: {e}", file=sys.stderr, flush=True)

    def record(self, status, stream_flag, wall, ttft, last):
        if not self.log_file:
            return
        t, u = last.get("timings") or {}, last.get("usage") or {}

        def s(ms):
            return round(ms / 1000, 6) if isinstance(ms, (int, float)) else None

        rec = {"ts": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
               "path": CHAT, "engine": "magnitude", "model": self.model, "tags": self.tags,
               "stream": stream_flag, "status": status, "wall_s": round(wall, 3),
               "ttft_s": round(ttft, 3) if ttft is not None else None,
               "prompt_eval_count": u.get("prompt_tokens"), "cached_tokens": t.get("cache_n"),
               "prompt_eval_duration_s": s(t.get("prompt_ms")), "eval_count": u.get("completion_tokens"),
               "eval_duration_s": s(t.get("predicted_ms")), "prefill_tok_s": t.get("prompt_per_second"),
               "decode_tok_s": t.get("predicted_per_second"), "draft_n": t.get("draft_n"),
               "draft_n_accepted": t.get("draft_n_accepted"), "done_reason": last.get("done"),
               "metrics_source": "magnitude" if t else None}
        with self.lock, open(self.log_file, "a") as fh:
            fh.write(json.dumps(rec) + "\n")


def serve(a) -> None:
    Proxy.model, Proxy.secret, Proxy.log_file = a.model, key(), a.log or ""
    Proxy.tags = dict(kv.split("=", 1) for kv in a.tag)
    if a.log:
        os.makedirs(os.path.dirname(os.path.abspath(a.log)), exist_ok=True)
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Proxy)
    Path(a.port_file).write_text(str(srv.server_address[1]))
    if a.parent_pid:
        def watch():
            while os.path.exists(f"/proc/{a.parent_pid}"):
                time.sleep(2)
            os._exit(0)
        threading.Thread(target=watch, daemon=True).start()
    srv.serve_forever()


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("check")
    s = sub.add_parser("serve")
    s.add_argument("--model", required=True)
    s.add_argument("--port-file", required=True)
    s.add_argument("--log")
    s.add_argument("--tag", action="append", default=[])
    s.add_argument("--parent-pid", type=int)
    a = ap.parse_args()
    if a.cmd == "serve":
        return serve(a)
    why = check()
    for w in why:
        print(f"MAGNITUDE REFUSED  {w}", file=sys.stderr)
    sys.exit(5 if why else 0)


if __name__ == "__main__":
    main()
