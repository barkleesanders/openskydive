#!/bin/zsh
# Foreign input INSIDE an open intent window (lineage-veto path). Guard-only daemon.
# Posts only cursor moves to the current position.
set -u
APP=${CUASTREAM_APP:?}; C=$APP/Contents/Helpers/cuastream
export CUASTREAM_HOME=${CUASTREAM_HOME:-$HOME/.local/share/cuastream-smoke}
rm -rf "$CUASTREAM_HOME"; mkdir -p "$CUASTREAM_HOME"; D=$CUASTREAM_HOME/run-smoke; mkdir -p $D/frames
printf '{"run_id":"smoke","state":"starting","ts":0}' > $D/control.json; printf '{"keys":[],"buttons":[]}' > $D/held.json
printf '{"run_id":"smoke","run_dir":"%s"}' $D > $CUASTREAM_HOME/active.json
timeout 60 $APP/Contents/MacOS/CUAStream run --run-dir $D --no-capture > $D/daemon.log 2>&1 &
for i in {1..50}; do grep -q '"live"' $D/control.json 2>/dev/null && break; sleep 0.1; done
CUR=$("${CUASTREAM_CUA:-$HOME/.local/bin/cua}" cursor --json | python3 -c 'import json,sys;o=json.load(sys.stdin);print("%d,%d"%(o["x"],o["y"]))')
( $C do move $CUR deliberate > $D/glide.out; echo "glide exit=$?" >> $D/glide.out ) &
sleep 0.5
echo "INJECT foreign cliclick (inside glide's intent window) at $(python3 -c 'import time;print(time.time())')"; cliclick m:+0,+0
sleep 3
echo "control: $(cat $D/control.json)"
python3 - $D <<'PY'
import json,sys
d=sys.argv[1]
o=open(d+"/glide.out").read().splitlines()
r=json.loads(o[0]); print("glide:",o[-1],"steps_executed=",sum(1 for s in r["steps"] if "exit" in s),"steps_skipped=",sum(1 for s in r["steps"] if s.get("skipped")))
for l in open(d+"/intents.jsonl"): print("intent:",l.strip())
for l in open(d+"/guard.jsonl"): print("guard:",l.strip())
PY
