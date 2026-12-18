#!/bin/zsh
# usage: run.sh <label> <ws url> <src> <tiles> <mode layer|vt-hw|vt-sw> [seconds] [extra LiveProxy args...]
# One measured pass against a running rig. Needs RIG_DIR (the rig's dir: app.pid = uvicorn, fake.pid = fake camera).
# Samples CPU/RSS by PID every 2 s: the app, uvicorn (the backend), its go2rtc child, the fake camera's go2rtc, and
# VTDecoderXPCService (software decode runs there, not in the app).
L=$1; URL=$2; SRC=$3; N=$4; MODE=$5; SECS=${6:-60}; shift 6 2>/dev/null
D=${OUT:-/tmp/spike7}; mkdir -p $D
BIN=$(dirname $0)/.build/release/LiveProxy
UV=$(awk '{print $1}' $RIG_DIR/app.pid); FK=$(awk '{print $1}' $RIG_DIR/fake.pid)
G2=$(ps -A -o pid=,ppid=,command= | awk -v u=$UV '$2==u && /go2rtc/ {print $1; exit}')
$BIN --url $URL --src $SRC --tiles $N --mode $MODE --seconds $SECS --out $D/$L.json "$@" > $D/$L.log 2>&1 &
APP=$!
sleep 6   # warm-up is 5 s; sample only the measurement window
: > $D/$L.ps
for _ in $(seq 1 $((SECS/3))); do
  { ps -o %cpu=,rss= -p $APP | awk '{print "app",$1,$2}'
    ps -o %cpu=,rss= -p $UV | awk '{print "uvicorn",$1,$2}'
    ps -o %cpu=,rss= -p $G2 | awk '{print "go2rtc_app",$1,$2}'
    ps -o %cpu=,rss= -p $FK | awk '{print "go2rtc_fake",$1,$2}'
    ps -A -o %cpu=,rss=,command= | grep "[V]TDecoderXPCService" | awk '{c+=$1;r+=$2} END{print "vtxpc",c+0,r+0}'
    top -l 2 -n 0 -s 1 | grep 'CPU usage' | tail -1 | awk '{print "sysidle",$7+0,0}'; } >> $D/$L.ps
  sleep 1
done
wait $APP
awk '{n[$1]++; c[$1]+=$2; if($3>m[$1])m[$1]=$3} END{for(k in n) printf "%s avg_cpu%%=%.1f max_rss_MB=%.0f\n",k,c[k]/n[k],m[k]/1024}' $D/$L.ps | sort | tee $D/$L.cpu
tail -2 $D/$L.log
