#!/bin/sh
# Fake Claude CLI for duplex mode. Reads stream-json user messages and control
# requests on stdin, one per line, and answers on stdout the way Claude Code
# does. Records its pid in $GEN_AGENT_DUPLEX_DIR/pids and its argv in
# $GEN_AGENT_DUPLEX_DIR/argv.<pid>.
#
# Prompts: "slow" starts a turn that ends only when interrupted (its result
# arrives 0.5 s after the interrupt); "die" exits mid-turn; anything else
# replies "pid=<pid> turn=<n>".
set -u

dir=${GEN_AGENT_DUPLEX_DIR:?}
printf '%s\n' "$$" >> "$dir/pids"
printf '%s\n' "$@" > "$dir/argv.$$"

session=duplex-fixture-session
previous=
for arg in "$@"; do
  if [ "$previous" = "--resume" ]; then session=$arg; fi
  previous=$arg
done

turn=0
pending=

result() {
  printf '{"type":"result","subtype":"%s","is_error":%s,"result":"%s","session_id":"%s","num_turns":1,"total_cost_usd":0.001,"usage":{"input_tokens":3,"output_tokens":2}}\n' \
    "$1" "$2" "$3" "$session"
}

while IFS= read -r line; do
  case "$line" in
    *'"type":"control_request"'*)
      id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$id"

      if [ -n "$pending" ]; then
        sleep 0.5
        result error_during_execution true interrupted
        pending=
      fi
      ;;
    *'"type":"user"'*)
      turn=$((turn + 1))
      printf '{"type":"system","subtype":"init","session_id":"%s","model":"fixture-model"}\n' "$session"

      case "$line" in
        *slow*)
          printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"waiting"}}}'
          pending=yes
          ;;
        *die*)
          exit 3
          ;;
        *)
          text="pid=$$ turn=$turn"
          printf '{"type":"assistant","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$text"
          result success false "$text"
          ;;
      esac
      ;;
  esac
done
