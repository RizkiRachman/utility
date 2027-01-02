#!/usr/bin/env bash
# ScoreRequest.sh - wf score arguments.

ScoreRequest_new() { # <state> <dataJson>
  jq -cn --arg state "$1" --argjson data "${2:-null}" '{state:$state,data:$data}'
}

ScoreRequest_getState() { JsonUtil_get "$1" state; }
ScoreRequest_getData()  { JsonUtil_getJson "$1" data; }
