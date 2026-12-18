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

# Every port must be a plain decimal in 1024-65535 (^[1-9][0-9]{0,4}$ first, so "08007", "+8007", " 8007", "0x1F40" and
# "1984.0" cannot slip past the real-install check) and never one of the real install's ports (8007 app, 1984/8554/8555 go2rtc).
for _rig_var in RIG_APP_PORT RIG_CAM_API_PORT RIG_CAM_RTSP_PORT RIG_CAM_WEBRTC_PORT \
                RIG_GO2RTC_API_PORT RIG_GO2RTC_RTSP_PORT RIG_GO2RTC_WEBRTC_PORT; do
  eval "_rig_val=\${$_rig_var:-}"
  _rig_bad=""
  case "$_rig_val" in
    ""|0*|*[!0-9]*) _rig_bad="is not a plain decimal port number";;
    *) if [ "${#_rig_val}" -gt 5 ] || [ "$_rig_val" -lt 1024 ] || [ "$_rig_val" -gt 65535 ]; then _rig_bad="is outside 1024-65535"
       else case "$_rig_val" in 8007|1984|8554|8555) _rig_bad="is a real-install port (8007, 1984, 8554, 8555)";; esac; fi;;
  esac
  if [ -n "$_rig_bad" ]; then
    echo "rig_env: $_rig_var='$_rig_val' $_rig_bad" >&2
    unset _rig_var _rig_val _rig_bad
    return 1 2>/dev/null || exit 1
  fi
done
unset _rig_var _rig_val _rig_bad
