#!/usr/bin/env bash
# Both supported download clients must reject an untrusted HTTPS certificate.
set -euo pipefail
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
work=$(mktemp -d)
server=''
cleanup() {
    if [ -n "$server" ]; then kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; fi
    rm -rf -- "$work"
}
trap cleanup EXIT
export CLASH_RESOURCES_DIR="$work" CLASHCTL_SUB_UA=test CLASHCTL_SUB_RETRY=0
. "$repo/scripts/lib/convert.sh"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
    -addext subjectAltName=DNS:localhost -keyout "$work/key" -out "$work/cert" >/dev/null 2>&1
python3 - "$work" <<'PY' &
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import ssl, sys
root = Path(sys.argv[1])
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", "7")
        self.end_headers()
        self.wfile.write(b"fixture")
    def log_message(self, *args):
        pass
server = HTTPServer(("127.0.0.1", 0), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(root / "cert", root / "key")
server.socket = ctx.wrap_socket(server.socket, server_side=True)
(root / "port").write_text(str(server.server_port))
server.serve_forever()
PY
server=$!
for ((i=0; i<100; i++)); do
    [ ! -s "$work/port" ] || break
    kill -0 "$server" || exit 1
    sleep 0.05
done
url="https://localhost:$(cat "$work/port")/fixture"
export NO_PROXY=localhost no_proxy=localhost
if _download_raw_config "$work/download" "$url" >/dev/null 2>&1; then exit 1; fi
CURL_CA_BUNDLE="$work/cert" _download_raw_config "$work/download" "$url"
[ "$(cat "$work/download")" = fixture ]
# Force wget fallback and repeat with its trusted CA configuration.
curl() { return 1; }
if _download_raw_config "$work/download" "$url" >/dev/null 2>&1; then exit 1; fi
printf 'ca_certificate = %s\n' "$work/cert" >"$work/wgetrc"
WGETRC="$work/wgetrc" _download_raw_config "$work/download" "$url"
[ "$(cat "$work/download")" = fixture ]
