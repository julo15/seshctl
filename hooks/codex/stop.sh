#!/bin/bash
# Codex Stop hook → seshctl-cli update (idle)
# Fires when the agent finishes responding.
set -euo pipefail

PAYLOAD=$(cat)
REPLY=$(echo "$PAYLOAD" | jq -r '.last_assistant_message // empty')
SESSION_ID=$(echo "$PAYLOAD" | jq -r '.session_id // empty')
TRANSCRIPT_PATH=$(echo "$PAYLOAD" | jq -r '.transcript_path // empty')

# No transcript path means Codex isn't saving this conversation. The ChatGPT
# app runs hidden ones (e.g. to suggest your next message) in the same process
# as real sessions; they aren't sessions the user can see or reopen.
[ -n "$TRANSCRIPT_PATH" ] || exit 0

ARGS=(--pid "$PPID" --tool codex --status idle --turn-ended)
# One Codex process can run several conversations, so say which one finished.
if [ -n "$SESSION_ID" ]; then
  ARGS+=(--conversation-id "$SESSION_ID")
fi
if [ -n "$REPLY" ]; then
  ARGS+=(--reply "$REPLY")
fi

seshctl-cli update "${ARGS[@]}" > /dev/null 2>&1
