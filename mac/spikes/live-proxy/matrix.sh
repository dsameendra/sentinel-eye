#!/bin/zsh
# Whole matrix against a running rig (source the rig env first: RIG_DIR, RIG_APP_PORT, RIG_GO2RTC_API_PORT).
cd $(dirname $0); export OUT=${OUT:-/tmp/spike7}
IMG=../../../docs/mac/spikes/img
P=ws://127.0.0.1:$RIG_APP_PORT/ws; G=ws://127.0.0.1:$RIG_GO2RTC_API_PORT/api/ws
PY=../../../.venv/bin/python3
SHOT=$IMG/spike7-h264-16-vthw.png
./run.sh h264x16-vthw  $P t1_sub  16 vt-hw 60 --snapshot $SHOT
./run.sh h264x16-layer $P t1_sub  16 layer 60
./run.sh h264x16-vtsw  $P t1_sub  16 vt-sw 60
./run.sh h265x16-vthw  $P t1_main 16 vt-hw 60 --snapshot $IMG/spike7-h265-16-vthw.png
./run.sh h265x16-vtsw  $P t1_main 16 vt-sw 60 --snapshot $IMG/spike7-h265-16-vtsw.png
./run.sh h265x16-layer $P t1_main 16 layer 60
./run.sh h265x1-vthw   $P t1_main 1  vt-hw 60
./run.sh h265x1-vtsw   $P t1_main 1  vt-sw 60
./run.sh h265x1-layer  $P t1_main 1  layer 60
# the same 16-tile runs straight at go2rtc, no backend in the path: what the proxy costs
./run.sh h264x16-vthw-direct $G t1_sub  16 vt-hw 60
./run.sh h265x16-vthw-direct $G t1_main 16 vt-hw 60
# proxy-vs-direct fragment arrival: idle, then while 16 H.265 tiles run through the proxy
$PY -I latency_ab.py $P $G t1_sub  20 | tee $OUT/ab-idle-sub.txt
$PY -I latency_ab.py $P $G t1_main 20 | tee $OUT/ab-idle-main.txt
(sleep 25; $PY -I latency_ab.py $P $G t1_main 20 | tee $OUT/ab-load-main.txt) &
./run.sh h265x16-vthw-ab $P t1_main 16 vt-hw 60
wait
echo MATRIX_DONE
