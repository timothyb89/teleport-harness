#!/usr/bin/env bash
set -euo pipefail

receipt=/var/lib/teleport/harness-bk-audit-created-token
if [ -s "$receipt" ]; then
  exit 0
fi

# bots add needs a registered proxy to produce its JSON result.
proxy_ready() {
  tctl --config "$CONFIG" get proxies --format=json | jq -e 'length > 0' >/dev/null
}
for _ in $(seq 1 30); do
  if proxy_ready; then
    break
  fi
  sleep 1
done
if ! proxy_ready; then
  echo 'No proxy registered for tctl bots add' >&2
  exit 1
fi

# Keep only the public token name from the JSON response.
token_name=$(tctl --config "$CONFIG" bots add bk-audit-bot --roles=access --format=json \
  | jq -er '.token_id | strings | select(length > 0)')
printf '%s\n' "$token_name" > "$receipt"
