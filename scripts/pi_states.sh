#!/usr/bin/env bash
# Read-only: fetch Home Assistant entity states from the Pi via SSH.
# Allowlisted in .claude/settings.json, so it must NEVER write anything.
#
# Usage:
#   scripts/pi_states.sh sensor.foo sensor.bar      one line per entity
#   scripts/pi_states.sh 'sensor.abgleich_*'        prefix match (trailing *)
#   scripts/pi_states.sh --json sensor.foo          full state object(s) as JSON
set -euo pipefail

json=0
if [ "${1:-}" = "--json" ]; then json=1; shift; fi
[ $# -gt 0 ] || { echo "usage: $0 [--json] <entity_id|prefix*>..." >&2; exit 2; }

# Strict validation: nothing user-supplied reaches the remote command,
# but keep ids sane anyway.
for a in "$@"; do
  [[ "$a" =~ ^[a-z_]+\.[a-z0-9_]*\*?$ ]] || { echo "invalid entity id: $a" >&2; exit 2; }
done

# Windows: "python" on PATH may be the Store stub that hangs; prefer the real one.
PY="${PY:-/c/Users/$USERNAME/AppData/Local/Python/bin/python.exe}"
[ -x "$PY" ] || PY=python3

# Only a GET against the Supervisor's core API proxy.
ssh -o BatchMode=yes -o ConnectTimeout=10 penguin-pi \
  "bash -lc 'curl -sf -H \"Authorization: Bearer \$SUPERVISOR_TOKEN\" http://supervisor/core/api/states'" \
| PYTHONIOENCODING=utf-8 "$PY" -I -c '
import json, sys
as_json, ids = sys.argv[1] == "1", sys.argv[2:]
states = json.load(sys.stdin)
def hit(e):
    return any(e.startswith(p[:-1]) if p.endswith("*") else e == p for p in ids)
sel = [s for s in states if hit(s["entity_id"])]
if as_json:
    print(json.dumps(sel, indent=1, ensure_ascii=False))
else:
    for s in sel:
        print("\t".join([s["entity_id"], str(s["state"]),
              s["attributes"].get("unit_of_measurement", ""), s["last_changed"][:19]]))
found = {s["entity_id"] for s in sel}
for p in ids:
    if not p.endswith("*") and p not in found:
        print("not found:", p, file=sys.stderr)
' "$json" "$@"
