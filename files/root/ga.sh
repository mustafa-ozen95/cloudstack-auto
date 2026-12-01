#!/bin/bash
# ga.sh <domain> <shell command>  -> runs via qemu guest agent, prints stdout+stderr
D=$1; shift; CMD="$*"
J=$(python3 -c 'import json,sys; print(json.dumps({"execute":"guest-exec","arguments":{"path":"/bin/bash","arg":["-c",sys.argv[1]],"capture-output":True}}))' "$CMD")
PID=$(virsh qemu-agent-command "$D" "$J" | python3 -c 'import json,sys; print(json.load(sys.stdin)["return"]["pid"])') || exit 1
for i in $(seq 1 120); do
  R=$(virsh qemu-agent-command "$D" "{\"execute\":\"guest-exec-status\",\"arguments\":{\"pid\":$PID}}")
  echo "$R" | python3 -c 'import json,sys,base64
r=json.load(sys.stdin)["return"]
if not r.get("exited"): sys.exit(3)
for k in ("out-data","err-data"):
  if k in r: sys.stdout.write(base64.b64decode(r[k]).decode(errors="replace"))
print("[exit %s]"%r.get("exitcode"))' && exit 0
  sleep 0.5
done; echo TIMEOUT
