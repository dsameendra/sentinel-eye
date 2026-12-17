#!/bin/zsh
cd $(dirname $0); export OUT=/tmp/spike1
IMG=../../../docs/mac/spikes/img
S=rtsp://127.0.0.1:8664/t1_sub; M=rtsp://127.0.0.1:8664/t1_main
SHOT=$IMG/spike1-h264-16-vthw.png ./run.sh h264x16-vthw $S 16 vt-hw
./run.sh h264x16-layer $S 16 layer
./run.sh h264x16-vtsw $S 16 vt-sw
SHOT=$IMG/spike1-h265-16-vthw.png ./run.sh h265x16-vthw $M 16 vt-hw
SHOT=$IMG/spike1-h265-16-vtsw.png ./run.sh h265x16-vtsw $M 16 vt-sw
./run.sh h265x16-layer $M 16 layer
SHOT=$IMG/spike1-h265-1-vthw.png ./run.sh h265x1-vthw $M 1 vt-hw
./run.sh h265x1-vtsw $M 1 vt-sw
./run.sh h265x1-layer $M 1 layer
echo MATRIX_DONE
