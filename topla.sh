#!/bin/bash
# Exports the configuration of a running CloudStack into site/data.json (read-only: only
# `cmk list ...`, nothing is written on the host). kur.sh then rebuilds exactly that system.
#   ./topla.sh root@<management host>     over SSH
#   ./topla.sh local                      on the management host itself
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck disable=SC1091
[ -f site/site.env ] && . site/site.env
TARGET="${1:-${SITE_SOURCE_HOST:-}}"
[ -n "$TARGET" ] || { echo "usage: ./topla.sh root@<host> | local"; exit 1; }
mkdir -p site
if [ "$TARGET" = local ]; then
    python3 cs/collect.py > site/data.json.new
else
    ssh -o BatchMode=yes "$TARGET" 'python3 -' < cs/collect.py > site/data.json.new
fi
python3 -c 'import json,sys; json.load(open("site/data.json.new"))' 2>/dev/null \
    || node -e 'JSON.parse(require("fs").readFileSync("site/data.json.new","utf8"))'
mv site/data.json.new site/data.json
echo "site/data.json: $(wc -c < site/data.json) bytes"
