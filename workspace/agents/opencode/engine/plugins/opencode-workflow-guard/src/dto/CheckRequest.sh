#!/usr/bin/env bash
# CheckRequest.sh - what the guard is asked to decide.

CheckRequest_new() { # <tool> <target>
  jq -cn --arg tool "$1" --arg target "$2" '{tool:$tool,target:$target}'
}

CheckRequest_getTool() { JsonUtil_get "$1" tool; }
CheckRequest_getTarget() { JsonUtil_get "$1" target; }
