#!/usr/bin/env bash
# Runs summarize-what-to-test.sh against a fake curl that records the request
# and replays a canned response, and against the real curl for its retry.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
script="${here}/summarize-what-to-test.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }
ok() { echo "ok: $1"; }

mkdir "$tmp/bin"
cat > "$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE_DIR/args"
output=/dev/stdout
while (($#)); do
  # The key header arrives as @<file descriptor>.
  [[ "$1" == @/dev/fd/* ]] && cat "${1#@}" > "$FAKE_DIR/key-header"
  [[ "$1" == --output ]] && output="$2"
  shift
done
cat > "$FAKE_DIR/request"
cat "$FAKE_DIR/response" > "$output"
exit "${FAKE_EXIT:-0}"
CURL
chmod +x "$tmp/bin/curl"

cat > "$tmp/notes.md" <<'NOTES'
<!-- Release notes generated using configuration in .github/release.yml at main -->

## What's Changed
### 🚀 Features
* feat(player): skip recaps automatically by @dev in https://github.com/Silo-Server/silo-apple/pull/764
### 🐛 Fixes
* fix(home): reload Home when the app returns by @dev in https://github.com/Silo-Server/silo-apple/pull/760

## New Contributors
* @newcomer made their first contribution in https://github.com/Silo-Server/silo-apple/pull/700

**Full Changelog**: https://github.com/Silo-Server/silo-apple/compare/a...b
NOTES

reply() { jq -n --arg text "$1" --arg stop "${2:-end_turn}" \
  '{stop_reason: $stop, content: [{type: "thinking", thinking: ""}, {type: "text", text: $text}]}' > "$tmp/response"; }
run() { PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp" ANTHROPIC_API_KEY="test-key" "$script" "$tmp/notes.md" "$@"; }

reply $'\nNew\n• Skip recaps automatically\n'
out="$(run)" || fail "summary succeeds"
[[ "$out" == $'New\n• Skip recaps automatically' ]] || fail "prints the trimmed text: $out"
ok "prints the summary"

content="$(jq -r '.messages[0].content' "$tmp/request")"
[[ "$content" == *"- feat(player): skip recaps automatically"* ]] || fail "sends the titles: $content"
[[ "$content" == *"Fixes:"* ]] || fail "sends section names: $content"
[[ "$content" != *"@dev"* && "$content" != *"https://"* && "$content" != *"newcomer"* ]] || fail "sends titles only: $content"
[[ "$(jq -r .model "$tmp/request")" == "claude-opus-5-5" ]] || fail "model"
grep -q "test-key" "$tmp/args" && fail "keeps the key off curl's command line"
[[ "$(cat "$tmp/key-header")" == "x-api-key: test-key" ]] || fail "passes the key header: $(cat "$tmp/key-header")"
ok "sends only titles, and the key only through a file descriptor"

reply "" refusal
out="$(run 2>&1)" && fail "a refusal fails"
[[ "$out" == *"stopped with refusal"* ]] || fail "refusal message: $out"
ok "refusal falls back"

reply "   "
run > /dev/null 2>&1 && fail "an empty summary fails"
reply "$(printf 'x%.0s' {1..50})"
out="$(run 20 2>&1)" && fail "a long summary fails"
[[ "$out" == *"50 characters; the limit is 20"* ]] || fail "length message: $out"
ok "empty and over-long summaries fall back"

reply $'New\n• Sign in at https://example.com/login'
out="$(run 2>&1)" && fail "a summary with a link fails"
[[ "$out" == *"contains a link"* ]] || fail "link message: $out"
ok "a summary with a link falls back"

echo '{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}' > "$tmp/response"
out="$(FAKE_EXIT=22 run 2>&1)" && fail "an API error fails"
[[ "$out" == *"request failed: Overloaded"* ]] || fail "API error message: $out"
ok "API errors fall back"

# The real curl, sent to a local server that answers 503 and then 200.
mkdir "$tmp/local"
cat > "$tmp/local/curl" <<'CURL'
#!/usr/bin/env bash
args=()
for arg in "$@"; do
  [[ "$arg" == https://api.anthropic.com/* ]] && arg="http://127.0.0.1:$(cat "$FAKE_DIR/port")/"
  args+=("$arg")
done
exec "$REAL_CURL" "${args[@]}"
CURL
chmod +x "$tmp/local/curl"
cat > "$tmp/server.py" <<'SERVER'
import http.server, os, sys

folder = sys.argv[1]
replies = [(503, "error"), (200, "response")]


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        status, name = replies.pop(0)
        with open(os.path.join(folder, name), "rb") as file:
            body = file.read()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
    with open(os.path.join(folder, "port.new"), "w") as file:
        file.write(str(server.server_port))
    os.rename(os.path.join(folder, "port.new"), os.path.join(folder, "port"))
    for _ in range(len(replies)):
        server.handle_request()
SERVER
mv "$tmp/response" "$tmp/error"
reply $'New\n• Skip recaps automatically'
python3 "$tmp/server.py" "$tmp" &
trap 'kill %1 2>/dev/null; rm -rf "$tmp"' EXIT
for _ in {1..100}; do [[ -s "$tmp/port" ]] && break; sleep 0.1; done
out="$(REAL_CURL="$(command -v curl)" PATH="$tmp/local:$PATH" FAKE_DIR="$tmp" ANTHROPIC_API_KEY="test-key" \
  "$script" "$tmp/notes.md" 2> "$tmp/stderr")" || fail "a retry that succeeds: $(cat "$tmp/stderr")"
[[ "$out" == $'New\n• Skip recaps automatically' ]] || fail "prints only the retried reply: $out"
ok "a failed first reply is retried"

out="$(PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp" ANTHROPIC_API_KEY="" "$script" "$tmp/notes.md" 2>&1)" && fail "a missing key fails"
[[ "$out" == *"not set"* ]] || fail "missing key message: $out"
ok "a missing key falls back"
