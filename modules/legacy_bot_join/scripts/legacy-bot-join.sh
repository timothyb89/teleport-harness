#!/usr/bin/env bash
set -euo pipefail
name="$1"
method="$2"
client="$3"

# All values are harness fixtures. The Auth bootstrap creates each named token.
{
  cat /etc/legacy-bot.yaml
  printf '\nonboarding:\n  join_method: %s\n  token: %s-token\n' "$method" "$name"
  if [[ "$method" == bound_keypair ]]; then
    printf '  bound_keypair:\n    registration_secret: %s-registration\n' "$name"
  fi
} > /tmp/tbot.yaml

first_client=tbot
if [[ "$client" == previous ]]; then
  first_client=/previous/tbot
  if cmp -s "$first_client" "$(command -v tbot)"; then
    echo "The pre-fix and current tbot executables are identical." >&2
    exit 1
  fi
fi

# Auth validates a join token through its CACHE (ValidateToken -> GetToken), so a renewal
# sent right after onboarding can still see the token without a bound key. That is
# rejected as "cannot perform first bound keypair join with existing credentials". Wait
# until the binding is visible through the same cache, as a real client renewing minutes
# later would find it.
wait_for_binding() {
  local key
  for _ in $(seq 30); do
    key="$(timeout 15s tctl --identity /out/id/identity --auth-server auth:3025 \
      get "token/$name-token" --format json 2>/dev/null |
      jq -r '.[0].status.bound_keypair.bound_public_key // empty')"
    if [[ -n "$key" ]]; then
      echo "bound key visible through the Auth cache"
      return 0
    fi
    sleep 1
  done
  echo "bound key never became visible through the Auth cache" >&2
  return 1
}

previous_serial=
run_stage() {
  local stage="$1" binary="$2" transport="$3" generation="$4"
  local log="/tmp/$stage.log" serial
  echo "=== $stage ($binary) ==="
  "$binary" version
  sha256sum "$(command -v "$binary")"
  if ! timeout 45s "$binary" start --oneshot -c /tmp/tbot.yaml > "$log" 2>&1; then
    cat "$log"
    return 1
  fi
  cat "$log"
  # A successful one-shot can fall back to the old identity on renewal failure.
  grep -F 'Fetched new bot identity' "$log" | grep -F "generation=$generation," >/dev/null
  if [[ "$stage" != initial ]]; then
    grep -qF 'Loaded existing bot identity from store' "$log"
  fi
  local reason=
  if [[ "$transport" == legacy ]]; then
    # Auth rejects the new service as unimplemented. Through the Proxy, its forwarder
    # (lib/join/joinv1/forwarding_server.go) can lose that status: when the request
    # goroutine's Send sees the closed stream first, it returns a bare io.EOF, which
    # reaches the client as `code = Unknown desc = EOF`. Both mean the new service
    # refused the stream. Any other error would make the fallback unexplained.
    reason="$(grep -F 'falling back to joining via the legacy join service' "$log" |
      grep -m1 -oiE 'unknown service teleport\.join\.v1\.JoinService|code = Unimplemented|code = Unknown desc = EOF')"
    [[ -n "$reason" ]]
    reason=", new service refused: $reason"
  else
    grep -qF 'Fetching bot identity using existing bot identity' "$log"
  fi
  serial="$(openssl x509 -in /var/lib/tbot/tlscert -noout -serial)"
  [[ -n "$serial" && "$serial" != "$previous_serial" ]]
  previous_serial="$serial"
  timeout 15s tctl --identity /out/id/identity --auth-server auth:3025 tokens ls >/dev/null
  printf 'PASS %s %s (new authorized identity, generation=%s, %s%s)\n' \
    "$stage" "$transport" "$generation" "$serial" "$reason"
}

run_stage initial "$first_client" legacy 1
if [[ "$method" == bound_keypair ]]; then
  wait_for_binding
  run_stage renewal "$first_client" legacy 2
  if [[ "$client" == previous ]]; then
    run_stage upgrade tbot legacy 3
  fi
else
  run_stage renewal "$first_client" token-renewal 2
fi

exec sleep infinity
