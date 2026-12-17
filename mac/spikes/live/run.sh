#!/bin/zsh
# usage: run.sh <label> <rtsp url> <tiles> <mode layer|vt-hw|vt-sw> [seconds]
# Runs one measured pass against the rig and samples CPU/RSS of the app and the go2rtc processes every 2 s.
L=$1; URL=$2; N=$3; MODE=$4; SECS=${5:-60}
D=${OUT:-/tmp/spike1}; mkdir -p $D
BIN=$(dirname $0)/.build/release/LiveSpike
$BIN --url $URL --tiles $N --mode $MODE --seconds $SECS --out $D/$L.json ${SHOT:+--snapshot} ${SHOT:+$SHOT} > $D/$L.log 2>&1 &
APP=$!
sleep 6   # warm-up is 5 s; sample only the measurement window
: > $D/$L.ps
for _ in $(seq 1 $((SECS/3))); do
  { ps -o pid=,%cpu=,rss=,command= -p $APP | awk '{print "app",$2,$3}'
    for p in $(pgrep -f "[b]in/go2rtc -config"); do ps -o pid=,%cpu=,rss=,command= -p $p | awk -v c=$(ps -o command= -p $p | grep -o 'rig/[a-z/]*\.yaml' | head -1) '{print "go2rtc:"c,$2,$3}'; done
    ps -A -o %cpu=,rss=,command= | grep "[V]TDecoderXPCService" | awk '{c+=$1;r+=$2} END{print "vtxpc",c+0,r+0}'
    top -l 2 -n 0 -s 1 | grep 'CPU usage' | tail -1 | awk '{print "sysidle",$7+0,0}'; } >> $D/$L.ps
  sleep 2
done
wait $APP
awk '{n[$1]++; c[$1]+=$2; if($3>m[$1])m[$1]=$3} END{for(k in n) printf "%s avg_cpu%%=%.1f max_rss_MB=%.0f\n",k,c[k]/n[k],m[k]/1024}' $D/$L.ps | tee $D/$L.cpu
tail -3 $D/$L.log
