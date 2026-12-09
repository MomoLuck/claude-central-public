#!/usr/bin/env bash
# smoke test against a running centrald, needs a phone token in ~/.test_token
set -u
H=${CENTRAL_URL:-https://127.0.0.1:7878}
curl() { command curl -k "$@"; }
A="authorization: Bearer $(cat ~/.test_token)"
J="content-type: application/json"
jq() { python3 -c "import sys,json;d=json.load(sys.stdin);print($1)"; }
evs() { curl -s "$H/api/sessions/$SID/events" -H "$A" | python3 -c "
import sys,json
d=json.load(sys.stdin)
for e in d['events']:
    print(' ', e['n'], e['t'], str({k:v for k,v in e.items() if k not in ('n','ts','t')})[:150])
print('  status', d['session']['status'], 'mode', d['session']['mode'], 'pending', d['pending'], 'ctx', d['session']['ctx'])"; }
wait_for() { for i in $(seq 1 60); do s=$(curl -s "$H/api/sessions/$SID/events" -H "$A" | jq "d['session']['status']"); [ "$s" = "$1" ] && return 0; sleep 1; done; echo "TIMEOUT waiting for $1"; return 1; }

SID=$(curl -s -X POST $H/api/sessions -H "$A" -H "$J" -d '{"cwd":"scratch","model":"haiku","name":"smoke"}' | jq "d['id']")
echo "session $SID"
curl -s -X POST $H/api/sessions/$SID/message -H "$A" -H "$J" -d '{"text":"Run exactly: touch smoke_x.txt   then answer with the word done."}' ; echo
wait_for waiting; evs
RID=$(curl -s "$H/api/sessions/$SID/events" -H "$A" | jq "d['pending'][0]")
echo "answer: $(curl -s -X POST $H/api/sessions/$SID/answer -H "$A" -H "$J" -d "{\"rid\":\"$RID\",\"allow\":true}")"
wait_for idle; sleep 2; evs
ls -la ~/scratch/smoke_x.txt
echo "mode: $(curl -s -X PATCH $H/api/sessions/$SID -H "$A" -H "$J" -d '{"mode":"auto"}' | jq "d['mode']")"
echo "$SID" > ~/.test_sid
