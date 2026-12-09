#!/bin/sh
set -eu

fixture_dir=$(cd "$(dirname "$0")" && pwd)
mode=fresh
resume_id=
previous=
for arg in "$@"; do
  if [ "$previous" = "--resume" ]; then mode=resume; resume_id=$arg; fi
  previous=$arg
done
printf '%s\n' "$@" > "$fixture_dir/$mode.args"
pwd > "$fixture_dir/$mode.cwd"
printf '%s\n' "${GEN_AGENT_FIXTURE-unset}" > "$fixture_dir/$mode.env"

if [ -n "${GEN_AGENT_RECORDING-}" ]; then
  cat "$GEN_AGENT_RECORDING_DIR/$GEN_AGENT_RECORDING.jsonl"
  exit "$GEN_AGENT_RECORDING_EXIT_STATUS"
fi

# Capture stdin byte for byte. Read it only here: replaying a recording above
# must not wait for stdin, which System.cmd/3 never closes.
cat > "$fixture_dir/$mode.stdin"

# The scenario comes from the prompt: after "--" with prompt_input: :argv,
# otherwise on stdin.
prompt=$(cat "$fixture_dir/$mode.stdin")
separator=
for arg in "$@"; do
  if [ -n "$separator" ]; then prompt=$arg; fi
  if [ "$arg" = "--" ]; then separator=yes; fi
done

if [ "$resume_id" = "0b5e6b3c-1111-4222-8333-444455556666" ]; then
  cat "$fixture_dir/missing-resume.jsonl"
  exit 1
fi

case "$prompt" in
  *long-line*)
    printf '%s' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"call-1","content":"'
    head -c 2097152 /dev/zero | tr '\0' a
    printf '%s\n' '"}]}}'
    printf '%s\n' '{"type":"result","result":"long-reply","session_id":"fixture-session"}'
    ;;
  *process-tree*)
    sleep 60 &
    child_pid=$!
    printf '%s\n' "$$" "$child_pid" > "$fixture_dir/process.pids"
    printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"waiting"}}}'
    wait "$child_pid"
    ;;
  *fail*)
    printf '%s\n' '{"type":"result","subtype":"error_max_turns","is_error":true,"result":"fixture failure","session_id":"fixture-session","usage":{"input_tokens":2,"output_tokens":1}}'
    ;;
  *truncated*)
    printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"partial"}]}}'
    exit 1
    ;;
  *hold*)
    printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"waiting"}}}'
    printf '%s\n' '{"type":"system","subtype":"heartbeat"}'
    sleep 2
    printf '%s\n' '{"type":"result","result":"done","session_id":"fixture-session"}' 2>/dev/null || true
    ;;
  *)
    printf '%s\n' '{"type":"system","subtype":"init"}'
    printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"fixture-"}}}'
    printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"fixture-reply"},{"type":"tool_use","id":"call-1","name":"mcp__fixture__read","input":{"path":"README.md"}}]}}'
    printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"call-1","content":"contents","is_error":false}]}}'
    printf '{"type":"result","result":"fixture-reply","session_id":"%s","total_cost_usd":0.001,"usage":{"input_tokens":3,"output_tokens":2}}\n' "${GEN_AGENT_FRESH_SESSION_ID-fixture-session}"
    ;;
esac
