#!/bin/sh
set -eu

emit_noise() {
  head -c 262144 /dev/zero | tr '\000' 'x' >&2
  printf '\n' >&2
}

fixture_dir=$(cd "$(dirname "$0")" && pwd)
corpus="$fixture_dir/codex/0.157.1"
mode=fresh
if [ "${2:-}" = "resume" ]; then
  mode=resume
fi

printf '%s\n' "$@" > "$fixture_dir/$mode.args"
printf '%s\n' "${GEN_AGENT_FIXTURE-unset}" > "$fixture_dir/$mode.env"
printf '%s\n' "${RELEASE_NODE-unset}" > "$fixture_dir/$mode.release_env"

# Wrapper turns send the prompt on stdin. Direct fixture replays can pass argv.
prompt=
for prompt do :; done
if [ "$prompt" = "-" ]; then
  cat > "$fixture_dir/$mode.prompt"
  prompt=$(cat "$fixture_dir/$mode.prompt")
fi
if [ "$mode" = resume ]; then
  for arg in "$@"; do
    case "$arg" in
      019[aA]0000-0000-7000-8000-000000000000)
      case "$prompt" in
        secret) printf '%s\n' 'secret-stderr-value' >&2 ;;
        noisy) emit_noise ;;
        started) printf '%s\n' '{"type":"turn.started"}' ;;
      esac
      cat "$fixture_dir/codex/0.174.0/missing-resume.jsonl"
      cat "$fixture_dir/codex/0.174.0/missing-resume.stderr" >&2
      case "$prompt" in
        noisy_tail) emit_noise ;;
        held_stderr)
          emit_noise
          # Keep only stderr open in a descendant after the CLI exits.
          sleep 2 </dev/null >/dev/null &
          ;;
      esac
      if [ "$prompt" = succeeds ]; then
        cat "$corpus/resume-followup.jsonl"
        exit 0
      fi
      exit 1 ;;
    esac
  done
fi

hold=false
case "$prompt" in
  replay:*) recording=${prompt#replay:} ;;
  hold) recording=success; hold=true ;;
  *) if [ "$mode" = resume ]; then recording=resume-followup; else recording=resume-initial; fi ;;
esac

# Read the recorded status without requiring another runtime or maintaining a second manifest.
exit_status=$(awk -v scenario="\"$recording\":" '
  index($0, scenario) { selected = 1 }
  selected && /"exit_status":/ { gsub(/[^0-9]/, ""); print; exit }
' "$corpus/manifest.json")
if [ -z "$exit_status" ] || [ ! -f "$corpus/$recording.jsonl" ]; then
  printf 'unknown recording: %s\n' "$recording" >&2
  exit 2
fi

# Cancellation tests pause before the terminal line, preserving the recorded prefix.
if [ "$hold" = true ]; then
  sed '$d' "$corpus/$recording.jsonl"
  sleep 2
  tail -n 1 "$corpus/$recording.jsonl" 2>/dev/null || true
else
  cat "$corpus/$recording.jsonl"
fi
exit "$exit_status"
