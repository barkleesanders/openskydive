#!/bin/zsh
# Guard/attribution smoke WITHOUT Screen Recording (daemon --no-capture diagnostic).
# Must run in a context that holds Accessibility/listen access (e.g. a logged-in GUI session).
# Posts only: cursor moves to the CURRENT position, Shift hold/release, and one
# foreign `cliclick m:+0,+0`. Nothing is typed or clicked into any app.
set -u
APP=${CUASTREAM_APP:?set CUASTREAM_APP}
C=$APP/Contents/Helpers/cuastream
FLAGS=${FLAGS_BIN:-$HOME/.local/share/cua-stream-build/flags}
export CUASTREAM_HOME=${CUASTREAM_HOME:-$HOME/.local/share/cuastream-smoke}
rm -rf "$CUASTREAM_HOME"; mkdir -p "$CUASTREAM_HOME"
D=$CUASTREAM_HOME/run-smoke; mkdir -p $D/frames
printf '{"run_id":"smoke","state":"starting","ts":0}' > $D/control.json
printf '{"keys":[],"buttons":[]}' > $D/held.json
printf '{"run_id":"smoke","run_dir":"%s"}' $D > $CUASTREAM_HOME/active.json
timeout 60 $APP/Contents/MacOS/CUAStream run --run-dir $D --no-capture > $D/daemon.log 2>&1 &
for i in {1..50}; do grep -q '"live"' $D/control.json 2>/dev/null && break; sleep 0.1; done
echo "control: $(cat $D/control.json)"
CUR=$("${CUASTREAM_CUA:-$HOME/.local/bin/cua}" cursor --json | python3 -c 'import json,sys;o=json.load(sys.stdin);print("%d,%d"%(o["x"],o["y"]))')
echo "cursor=$CUR"
step(){ echo "\$ cuastream do $*"; $C do "$@" | python3 -c 'import json,sys;o=json.load(sys.stdin);print("  exit",o.get("exit"),"ok",o.get("ok"),"held",o.get("held"),"err",o.get("error"))'; }
step move $CUR
step move $CUR balanced
step key_hold shift
echo "  hid flags after hold: 0x$($FLAGS)"
step key_release shift
step key_hold shift
step sleep 1500
echo "control after adapter-only input (expect live): $(cat $D/control.json)"
$C status | python3 -c 'import json,sys;o=json.load(sys.stdin);print("status:",{k:o.get(k) for k in ["state","held","guard_live","daemon_alive"]})'
T0=$(python3 -c 'import time;print(time.time())')
echo "INJECT foreign cliclick m:+0,+0 at $T0"; cliclick m:+0,+0
for i in {1..40}; do grep -q taken_over $D/control.json && break; sleep 0.025; done
python3 - "$D/control.json" "$T0" <<'PY'
import json,sys; c=json.load(open(sys.argv[1])); print("control:",c, " flip_latency_ms=%.0f"%((c["ts"]-float(sys.argv[2]))*1000))
PY
sleep 0.5
echo "held.json: $(cat $D/held.json)   hid flags: 0x$($FLAGS)"
echo "post-flip do:"; $C do move $CUR; echo "  exit=$?"
echo "--- guard.jsonl"; cat $D/guard.jsonl
echo "--- actions.jsonl"; cat $D/actions.jsonl
