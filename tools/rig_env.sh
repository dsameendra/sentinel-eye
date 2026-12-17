#!/bin/bash
# Source this to get the rig's resolved settings (docs/mac/PLAN.md U-02). The defaults are the ones tools/test_rig.sh
# has always used; override any of them to run a second rig next to the first (non-default ports for tests).
#   . tools/rig_env.sh
: "${RIG_DIR:=/tmp/sentinel-rig}"
: "${RIG_APP_PORT:=8081}"
: "${RIG_CAM_API_PORT:=1990}"
: "${RIG_CAM_RTSP_PORT:=8654}"
: "${RIG_CAM_WEBRTC_PORT:=8656}"
: "${RIG_GO2RTC_API_PORT:=1994}"
: "${RIG_GO2RTC_RTSP_PORT:=8664}"
: "${RIG_GO2RTC_WEBRTC_PORT:=8665}"
export RIG_DIR RIG_APP_PORT RIG_CAM_API_PORT RIG_CAM_RTSP_PORT RIG_CAM_WEBRTC_PORT \
       RIG_GO2RTC_API_PORT RIG_GO2RTC_RTSP_PORT RIG_GO2RTC_WEBRTC_PORT
