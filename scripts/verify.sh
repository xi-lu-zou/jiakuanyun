#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
PORT="$(sed -n 's/^WEB_PORT=//p' .env 2>/dev/null || echo 80)"
echo "== containers =="
docker compose ps
echo "== health =="
curl -fsS "http://127.0.0.1:${PORT:-80}/health"; echo
echo "== countries =="
curl -fsS "http://127.0.0.1:${PORT:-80}/api/status" | python3 -c '
import json,sys
s=json.load(sys.stdin)
for cc,v in (s.get("countries") or {}).items():
    ver=v.get("verification") or {}
    print(cc, "OK" if ver.get("ok") else "FAIL", ver.get("exit_ip"), ver.get("exit_country"),
          "residential=", ver.get("is_residential"), "fraud=", ver.get("fraud_score"),
          "delay=", ver.get("delay_ms"), "gateways=", len(v.get("gateways") or []))
'
