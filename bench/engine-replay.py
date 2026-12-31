#!/usr/bin/env python3
"""engine-replay.py — the same saved developer requests on Ollama and on Magnitude.

inference-replay.sh changes one Ollama option; this changes the engine. Requests
are the ones magnitude.py saved (<run>/inference/requests/*.json). Both engines
are timed by the same client clock from the stream (first token to last), since
Ollama's /v1 reports no durations. Output is capped with max tokens, so a run is
decode and prefill speed only, not quality.

usage: engine-replay.py --engine ollama|magnitude --model ID --max-tokens N
                        --passes N --out FILE request.json...
The caller loads the model first and makes sure nothing else holds the GPU.
"""
import argparse, http.client, json, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "factory/pipeline"))
import magnitude  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--engine", choices=["ollama", "magnitude"], required=True)
ap.add_argument("--model", required=True)
ap.add_argument("--max-tokens", type=int, default=500)
ap.add_argument("--passes", type=int, default=2)
ap.add_argument("--out", required=True)
ap.add_argument("files", nargs="+")
a = ap.parse_args()

port, path, head = (11434, "/v1/chat/completions", {}) if a.engine == "ollama" else \
    (magnitude.PORT, magnitude.CHAT, {"Authorization": "Bearer " + magnitude.key()})
bad = 0
with open(a.out, "a") as out:
    for f in a.files:
        for p in range(1, a.passes + 1):
            req = json.loads(Path(f).read_text())
            req["model"] = a.model
            req.pop("max_completion_tokens", None)
            req["max_tokens"] = a.max_tokens
            t0 = time.monotonic(); first = last = None; usage, timings, finish = {}, {}, None
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=1800)
            c.request("POST", path, json.dumps(req).encode(), {**head, "Content-Type": "application/json"})
            r = c.getresponse()
            if r.status != 200:
                print(f, r.status, r.read()[:300], file=sys.stderr); bad += 1; continue
            for line in iter(r.readline, b""):
                if not line.startswith(b"data:") or line[5:].strip() == b"[DONE]":
                    continue
                o = json.loads(line[5:])
                usage, timings = o.get("usage") or usage, o.get("timings") or timings
                for ch in o.get("choices") or []:
                    finish = ch.get("finish_reason") or finish
                    d = ch.get("delta") or {}
                    if any(d.get(k) for k in ("content", "reasoning", "reasoning_content", "tool_calls")):
                        last = time.monotonic(); first = first or last
            n = usage.get("completion_tokens") or 0
            rec = {"engine": a.engine, "file": Path(f).name, "pass": p, "prompt": usage.get("prompt_tokens"),
                   "out": n, "finish": finish, "ttft_s": round((first or t0) - t0, 2), "wall_s": round(time.monotonic() - t0, 2),
                   "tok_s": round((n - 1) / (last - first), 2) if first and last > first else None,
                   "server_tok_s": timings.get("predicted_per_second"), "draft_n": timings.get("draft_n"),
                   "draft_ok": timings.get("draft_n_accepted")}
            print(json.dumps(rec), flush=True); out.write(json.dumps(rec) + "\n"); out.flush()
sys.exit(1 if bad else 0)
