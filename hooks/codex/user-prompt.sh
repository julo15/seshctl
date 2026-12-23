#!/bin/bash
# Codex UserPromptSubmit hook → seshctl-cli update (working)
# Reads JSON payload from stdin, extracts the user's prompt and session metadata.
set -euo pipefail

PAYLOAD=$(cat)
PROMPT=$(echo "$PAYLOAD" | jq -r '.prompt // empty')
SESSION_ID=$(echo "$PAYLOAD" | jq -r '.session_id // empty')
TRANSCRIPT_PATH=$(echo "$PAYLOAD" | jq -r '.transcript_path // empty')
CWD=$(echo "$PAYLOAD" | jq -r '.cwd // empty')

# No transcript path means Codex isn't saving this conversation. The ChatGPT
# app runs hidden ones (e.g. to suggest your next message) in the same process
# as real sessions; they aren't sessions the user can see or reopen.
[ -n "$TRANSCRIPT_PATH" ] || exit 0

ARGS=(--pid "$PPID" --tool codex --status working --transcript-path "$TRANSCRIPT_PATH")
if [ -n "$PROMPT" ]; then
  ARGS+=(--ask "$PROMPT")
fi
if [ -n "$SESSION_ID" ]; then
  ARGS+=(--conversation-id "$SESSION_ID")
fi
if [ -n "$CWD" ]; then
  ARGS+=(--dir "$CWD")
fi

seshctl-cli update "${ARGS[@]}" > /dev/null 2>&1
