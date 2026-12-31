# Magnitude as a second inference engine (proposal)

**Status:** proposed 2026-12-22, awaiting owner approval. Nothing built, no factory code changed.
**Probed with:** Magnitude 0.3.49, Qwen4 35B-A3B Q4_K_M (the only model it has), Pi 0.85.1.

## Headline

1. **The judge cannot move.** `models show` on the gpt-oss 120B and 20B repos: "No kernels for the
   gpt-oss architecture". Judge and smoke stay on Ollama unless their models change.
2. **The developer can probably move.** The Qwen 3.8 architecture is supported and developer decode
   is ~85% of GPU time, so that is where any gain is. Our actual Q8 file is not yet loaded.
3. **The existing gateway pattern is not safe for Magnitude.** It forwards bytes to the whole port.
   Magnitude's key also signs in to its management app, which can add external providers.

## Compatibility

| Factory need | Result | Evidence / consequence |
|---|---|---|
| Developer model loads | **Not verified** | Needs the weights copied (below) |
| Judge, smoke models load | **No** | gpt-oss unsupported |
| Chat completions, streaming, usage | Yes | Also returns `timings` with durations |
| Ollama `/api/*` | **No** | Returns **200 with the web page**; a status check is fooled |
| JSON schema output | Yes | Judge's real schema held, thinking none and low; enum, required, maxLength honoured. Ollama's `format` field is silently ignored |
| Pi's read, write, edit, bash | Yes | One short contained session, `--network=none`, through the gateway; 6 turns |
| Parallel tool calls, streamed arguments | Yes | |
| Thinking level | Partly | `none/low/medium/high/xhigh` accepted, bogus is 400. Effect of `medium` not verified |
| Context per model | Yes | Fixed rungs; 262144 = 256k. Set by CLI, not per request |
| Context overflow | Yes, better | 400 `context_length_exceeded`; output is clipped to what is left |
| Unknown model id | **Unsafe** | Answered by another model with 200; only the response `model` field shows it |
| Two concurrent requests | Yes | Ran in parallel, ~42 tok/s each vs 47 solo |
| Two models resident | Not verified | One model available; docs imply one active |
| keep_alive / idle unload | Not verified | `models load` / `models stop` exist |
| Model digest | **No** | The API gives an id with a short hash; hash the GGUF ourselves |
| Long sessions, compaction | Not verified | Prefix cache worked across a few turns |
| External providers | None configured | `providers` absent from `config.json`; edits apply live |

## Ollama dependencies

| Where | Depends on |
|---|---|
| `ensure-loaded.sh` | `/api/ps`, `/api/tags`, `/api/generate`, `/api/chat`, `num_ctx`, `keep_alive` |
| `judge.sh` | `/api/chat` (`format`, `think`, `options`), `ollama list` |
| `intake.py` | `/api/chat`, `OLLAMA_HOST_URL` |
| `run-step.sh`, `new-run.sh`, `audit-check.sh`, `bin/factory` | `ollama list` for digests and doctor |
| `lib.sh`, `model-gateway.sh`, `worker-sandbox.sh`, `worker-image/*` | port 11434, `ollama.sock` |
| `inference-recorder.py`, `telemetry-summary` inputs, `bench/inference-*` | `/api/*` and `/v1` paths, Ollama duration fields |
| `roles.json` | provider allowlist, provider `ollama` |
| `preflight.sh` | Pi catalogue entry per role |
| `deploy/` | `ollama.service`, `OLLAMA_HOST` |
| `bench/judge-*`, `format-support`, `harmony-conformance`, `phase0*` | native API; judge-only or historical, left alone |
| tests | `fake-ollama.py` and the ensure-loaded, judge, recorder, role-routing, preflight, cli, new-run, worker suites |

## Design

- **One setting:** `FACTORY_ENGINE=ollama|magnitude`, default `ollama`. Under `magnitude`, a role
  uses it only if `roles.json` gives it a Magnitude model id; today that is the developer alone.
  Preflight prints the engine per role.
- **One adapter** (`pipeline/engine.sh`): digest, loaded, load, unload, chat address. Before loading
  on one engine it unloads the other. Judge and intake keep their Ollama code.
- **Filtering gateway:** a host-side proxy between the existing socket bridge and the engine. It
  allows only `POST` chat completions, requires the role's exact model id, checks the id in the
  response, and injects the key, so the worker never holds it. The container is unchanged.
- **Fail closed** (preflight and each load): refuse if `config.json` is unreadable or has
  `providers`, if any listed model is not `local:`/`hf:`, if the version differs from the pin, if
  `magnitude.dev` is not on loopback, or if the port is not bound to 127.0.0.1.
- **Records:** GGUF sha256 as digest; recorder learns the new path and `timings`.
- **Pi:** the controller writes a `magnitude` provider into the contained agent directory only.

## Plan (branch `magnitude-engine`)

1. Copy the weights, load them, rerun the probes on the real developer model. Stop if it fails.
2. Filtering gateway, with tests.
3. Adapter, setting, preflight checks, `fake-magnitude.py`; existing tests stay green.
4. Recorder and telemetry.
5. Compare the developer only, judge fixed on Ollama: same GGUF, 256k, pinned sampling (Ollama's
   Modelfile uses temperature 1, top_k 20, top_p 0.95). First a fixed prompt set, then beans from
   `benchmark/`: pass rate, wall time per bean, tok/s, failures, peak temperature. Drafter `none`
   first, then `auto`. ROCm against Vulkan cannot be separated from the engine.
6. Report and recommend. The judge fitness bench cannot run on Magnitude.

## Decisions needed

1. **Judge stays on Ollama** (mixed engines). Recommended: yes; it is ~3% of GPU time.
2. **Developer weights.** Recommended: reflink copy of Ollama's files, so weights are identical. The
   second file is referenced by both Qwen 3.8 tags; its role (projector or drafter) is not verified.
3. **Filter Ollama's gateway too.** Recommended: yes. By reading the code (not tested), the worker
   can reach `/api/pull` and `/api/delete` today, so it could fetch from outside or remove models.
4. **Pin Magnitude** (`magnitude update pin`). Recommended: yes; a CLI-only
   install updates itself while serving.

Commands for decision 2, run by Gregg:

    sudo cp --reflink=always /usr/share/ollama/.ollama/models/blobs/sha256-2bb22714289826d7b9e0ba376c3ce47d08bce39abe598745857c44d88c09bdbf /home/gregg/workspace/LocalAI/models/gguf/qwen3.8-27b-q8_0.gguf
    sudo cp --reflink=always /usr/share/ollama/.ollama/models/blobs/sha256-ac3714bfdddeca31351f2752bf1a63f266f4df87c0b68c895e44945ca704448e /home/gregg/workspace/LocalAI/models/gguf/qwen3.8-27b-extra-ac3714.gguf
    sudo chown gregg:gregg /home/gregg/workspace/LocalAI/models/gguf/qwen3.8-27b-q8_0.gguf /home/gregg/workspace/LocalAI/models/gguf/qwen3.8-27b-extra-ac3714.gguf

## 2026-12-31: engine replay, and the v4 run

Six saved developer requests, two passes each, output capped at 500 tokens
(`bench/engine-replay.py`, `bench/results/engine-replay-20261231.jsonl`):

| | Magnitude | Ollama |
|---|---|---|
| Decode, ordinary samples | 12–28 tok/s | 13–21 tok/s |
| Cold prefill | 260–470 tok/s | 300–400 tok/s |

No clear winner. It is not a clean comparison: Ollama counted fewer prompt tokens for the same
request (28,851 against 44,912 at the widest), and samples that mostly repeat earlier text ran at
44–120 tok/s on both. So the v3 build being 36% faster than v2 is not shown to come from the engine.
The developer stays on Magnitude for v4, to keep it comparable with v3.

v4 = `seating-planner-py-v4`, beans 001–010 of bean set v2, `FACTORY_HARDEN=1`, pytest in the worker,
the word-match check as a warning. Baseline is v3's same ten beans: 972 model minutes, 8 blocked at
first review. Target: 4 or fewer blocked, no stop over names.
