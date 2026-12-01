#!/usr/bin/env bash
# Browse the docs rendered, with search: docs/serve.sh [port]   (default 8000, localhost only)
# index.html renders the Markdown in the browser (docsify from a CDN): nothing to install, needs internet.
set -euo pipefail
cd "$(dirname "$0")/.."
URL=http://127.0.0.1:${1:-8000}/
open=$(command -v open || command -v xdg-open || true)
[[ -z $open ]] || (sleep 1; "$open" "$URL") &
echo "docs at $URL (Ctrl-C to stop)"
exec python3 -m http.server "${1:-8000}" --bind 127.0.0.1
