#!/bin/sh
# Fake Claude CLI for duplex mode. Reads stream-json user messages and control
# requests on stdin, one per line, and answers on stdout the way Claude Code
# does. Records its pid in $GEN_AGENT_DUPLEX_DIR/pids, its argv in
# $GEN_AGENT_DUPLEX_DIR/argv.<pid>, and each prompt it reads in
# $GEN_AGENT_DUPLEX_DIR/received.<pid>.
#
# The session id is the --resume target, "forked-session" with
# --fork-session, else "duplex-fixture-session". Resuming "missing-session"
# answers every prompt as Claude Code does for a resume target it cannot find.
#
# Prompts: "slow" starts a turn that ends only when interrupted (its result
# arrives 0.5 s after the interrupt); "stuck" one whose interrupt is
# acknowledged but never ends it; "late-init" writes its init 0.3 s after
# reading the prompt, then behaves like "slow"; "die" exits mid-turn; anything
# else replies "pid=<pid> turn=<n>".
#
# "permit:<n>" asks to use a tool n times (request ids perm-1..perm-n) and
# ends the turn once all are answered; "permit-end" asks once and ends the turn
# without waiting; "permit-cancel" asks once and then withdraws the request.
# Answers are recorded in $GEN_AGENT_DUPLEX_DIR/answers.<pid>.
#
# Input with "shouldQuery":false (DuplexSession.inject/3) never starts a turn.
# It is recorded in $GEN_AGENT_DUPLEX_DIR/injected.<pid>. During a pending
# turn it joins that turn: the turn's result lists its uuid after the turn's
# own in "user_message_uuids", as Claude Code does. When idle it is
# acknowledged as Claude Code does, with an init and a zero-turn result
# naming its uuid; with $GEN_AGENT_DUPLEX_HOLD_ACK set, that acknowledgement
# is held until the next prompt is read and written before that prompt's
# output.
#
# With $GEN_AGENT_DUPLEX_VERSION set, init reports it as claude_code_version.
set -u

dir=${GEN_AGENT_DUPLEX_DIR:?}
printf '%s\n' "$$" >> "$dir/pids"
printf '%s\n' "$@" > "$dir/argv.$$"

session=duplex-fixture-session
resume=
fork=
previous=
for arg in "$@"; do
  if [ "$previous" = "--resume" ]; then resume=$arg; fi
  if [ "$arg" = "--fork-session" ]; then fork=yes; fi
  previous=$arg
done

if [ -n "$resume" ]; then session=$resume; fi
# With or without --resume (--continue forks the latest conversation).
if [ -n "$fork" ]; then session=forked-session; fi

turn=0
pending=
# The current prompt's uuid, the joined uuids (as `,"uuid"` items) and a held
# idle acknowledgement's uuid.
turn_uuid=
joined=
held=
hold_ack=${GEN_AGENT_DUPLEX_HOLD_ACK:-}

uuid_of() {
  printf '%s' "$1" | sed -n 's/.*"uuid":"\([^"]*\)".*/\1/p'
}

acknowledge() {
  init
  printf '{"type":"result","subtype":"success","is_error":false,"result":"","num_turns":0,"session_id":"%s","user_message_uuid":"%s"}\n' \
    "$session" "$1"
}

interrupted() {
  if [ -n "$joined" ]; then
    printf '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"interrupted","session_id":"%s","num_turns":1,"user_message_uuids":["%s"%s]}\n' \
      "$session" "$turn_uuid" "$joined"
  else
    result error_during_execution true interrupted
  fi
}

result() {
  printf '{"type":"result","subtype":"%s","is_error":%s,"result":"%s","session_id":"%s","num_turns":1,"total_cost_usd":0.001,"usage":{"input_tokens":3,"output_tokens":2}}\n' \
    "$1" "$2" "$3" "$session"
}

version=${GEN_AGENT_DUPLEX_VERSION:-}

init() {
  if [ -n "$version" ]; then
    printf '{"type":"system","subtype":"init","session_id":"%s","model":"fixture-model","claude_code_version":"%s"}\n' \
      "$session" "$version"
  else
    printf '{"type":"system","subtype":"init","session_id":"%s","model":"fixture-model"}\n' "$session"
  fi
}

waiting() {
  printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"waiting"}}}'
}

ask_tool() {
  printf '{"type":"control_request","request_id":"perm-%s","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"secret-input-%s"}}}\n' \
    "$1" "$1"
}

unanswered=0

while IFS= read -r line; do
  case "$line" in
    *'"type":"control_response"'*)
      printf '%s\n' "$line" >> "$dir/answers.$$"
      unanswered=$((unanswered - 1))

      if [ -n "$pending" ] && [ "$unanswered" -eq 0 ]; then
        result success false answered
        pending=
      fi
      ;;
    *'"type":"control_request"'*)
      id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$id"

      if [ -n "$pending" ]; then
        sleep 0.5
        interrupted
        pending=
        joined=
      fi
      ;;
    *'"shouldQuery":false'*)
      printf '%s\n' "$line" >> "$dir/injected.$$"
      uuid=$(uuid_of "$line")

      if [ -n "$pending" ]; then
        joined="$joined,\"$uuid\""
      elif [ -n "$hold_ack" ]; then
        held=$uuid
      else
        acknowledge "$uuid"
      fi
      ;;
    *'"type":"user"'*)
      turn=$((turn + 1))
      turn_uuid=$(uuid_of "$line")
      printf '%s\n' "$line" >> "$dir/received.$$"

      if [ -n "$held" ]; then
        acknowledge "$held"
        held=
      fi

      if [ "$resume" = "missing-session" ]; then
        printf '{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0,"session_id":"%s","errors":["No conversation found with session ID: %s"]}\n' \
          "$resume" "$resume"
        continue
      fi

      case "$line" in
        *permit-end*)
          init
          ask_tool 1
          result success false ended
          ;;
        *permit-cancel*)
          init
          ask_tool 1
          printf '%s\n' '{"type":"control_cancel_request","request_id":"perm-1"}'
          waiting
          pending=yes
          ;;
        *permit:*)
          init
          count=$(printf '%s' "$line" | sed -n 's/.*permit:\([0-9]*\).*/\1/p')
          unanswered=$count
          pending=yes
          i=0
          while [ "$i" -lt "$count" ]; do
            i=$((i + 1))
            ask_tool "$i"
          done
          ;;
        *late-init*)
          sleep 0.3
          init
          waiting
          pending=yes
          ;;
        *slow*)
          init
          waiting
          pending=yes
          ;;
        *stuck*)
          init
          waiting
          ;;
        *die*)
          init
          exit 3
          ;;
        *)
          init
          text="pid=$$ turn=$turn"
          printf '{"type":"assistant","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$text"
          result success false "$text"
          ;;
      esac
      ;;
  esac
done
