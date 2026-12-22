#!/usr/bin/env bash
# test-magnitude.sh — the engine switch, and what the Magnitude proxy refuses.
# No Magnitude, no podman, no model: a stub upstream on a free port.
set -uo pipefail
PIPELINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
check() { if [ "$2" = "$3" ]; then printf '  ok    %s\n' "$1"; PASS=$((PASS+1)); else printf '  FAIL  %s: expected %s, got %s\n' "$1" "$2" "$3"; FAIL=$((FAIL+1)); fi; }

source "$PIPELINE_DIR/engine.sh"
R="$PIPELINE_DIR/roles.json"
check "default engine is ollama" ollama "$(unset FACTORY_ENGINE; role_engine "$R" developer)"
check "magnitude moves the developer" magnitude "$(FACTORY_ENGINE=magnitude role_engine "$R" developer)"
check "a role with no block stays on ollama" ollama "$(FACTORY_ENGINE=magnitude role_engine "$R" judge)"

mkdir -p "$WORK/home"; echo 'MAGNITUDE_NETWORK_KEY=s3cret' > "$WORK/home/.env"
cat > "$WORK/stub.py" <<'PY'
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def log_message(s, *a): pass
    def do_POST(s):
        req = json.loads(s.rfile.read(int(s.headers['Content-Length'])))
        other = req['messages'][0]['content'] == 'swap'
        b = json.dumps({'model': 'other' if other else req['model'], 'auth': s.headers['Authorization'],
                        'top_k': req.get('top_k'), 'choices': [{'finish_reason': 'stop'}],
                        'usage': {'prompt_tokens': 3, 'completion_tokens': 2},
                        'timings': {'predicted_ms': 100, 'predicted_per_second': 20}}).encode()
        s.send_response(200); s.send_header('Content-Type', 'application/json')
        s.send_header('Content-Length', str(len(b))); s.end_headers(); s.wfile.write(b)
srv = http.server.HTTPServer(('127.0.0.1', 0), H)
open(sys.argv[1], 'w').write(str(srv.server_address[1])); srv.serve_forever()
PY
python3 "$WORK/stub.py" "$WORK/up" &
for _ in $(seq 1 50); do [ -s "$WORK/up" ] && break; sleep 0.1; done
FACTORY_MAGNITUDE_DIR="$WORK/home" FACTORY_MAGNITUDE_PORT="$(cat "$WORK/up")" \
  python3 "$PIPELINE_DIR/magnitude.py" serve --model local:m --port-file "$WORK/port" --log "$WORK/calls.jsonl" --tag step=spec &
for _ in $(seq 1 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
U="http://127.0.0.1:$(cat "$WORK/port")"
code() { curl -s -o "$WORK/body" -w '%{http_code}' "$@"; }
chat() { code "$U/inference/v1/chat/completions" -H 'Content-Type: application/json' -d "{\"model\":\"$1\",\"messages\":[{\"role\":\"user\",\"content\":\"$2\"}]}"; }

check "the role's model is answered" 200 "$(chat local:m hi)"
check "the proxy adds the key" "Bearer s3cret" "$(jq -r .auth "$WORK/body")"
check "sampling is pinned" 20 "$(jq -r .top_k "$WORK/body")"
check "another model is refused" 403 "$(chat nope hi)"
check "a substituted answer is refused" 502 "$(chat local:m swap)"
check "the management route is refused" 403 "$(code -X POST "$U/rpc" -d '{}')"
check "GET is refused" 403 "$(code "$U/inference/v1/models")"
check "the call was recorded with its speed" 20 "$(head -1 "$WORK/calls.jsonl" | jq -r .decode_tok_s)"
check "the key is not in the record" 0 "$(grep -c s3cret "$WORK/calls.jsonl")"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
