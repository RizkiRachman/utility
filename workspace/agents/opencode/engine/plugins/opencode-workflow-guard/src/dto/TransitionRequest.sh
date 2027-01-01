#!/usr/bin/env bash
# TransitionRequest.sh - wf transition arguments.

TransitionRequest_new() { # <to> <agent> [override] [reason]
  jq -cn --arg to "$1" --arg agent "$2" --arg override "${3:-}" --arg reason "${4:-}" \
    '{to:$to,agent:$agent,override:$override,reason:$reason}'
}

TransitionRequest_getTo()       { JsonUtil_get "$1" to; }
TransitionRequest_getAgent()    { JsonUtil_get "$1" agent; }
TransitionRequest_getOverride() { JsonUtil_get "$1" override; }
TransitionRequest_getReason()   { JsonUtil_get "$1" reason; }
