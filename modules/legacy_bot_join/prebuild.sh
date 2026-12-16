#!/usr/bin/env bash
set -euo pipefail

client="${HARNESS_LEGACY_BOT_JOIN_OLD_TBOT:-}"
if [[ ! -f "$client" || ! -x "$client" ]]; then
  echo "Set HARNESS_LEGACY_BOT_JOIN_OLD_TBOT to an executable linux/amd64 tbot built from the pre-fix commit." >&2
  exit 1
fi

mkdir -p "$OUT/legacy-bot-join-client"
install -m 0755 -- "$client" "$OUT/legacy-bot-join-client/tbot"
