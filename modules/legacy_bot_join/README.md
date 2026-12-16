# Legacy bot join compatibility

This module runs stock `tbot` binaries from the server branch and its parent
against a Teleport test build. Auth's existing `DisableJoinV1` integration-test
option is enabled through the included build script. The Proxy and legacy
handlers run normally. The bots assert that the attempt to use the new join
service returns Unimplemented before they try legacy joining.

Build the branch from a disposable source tree using the
[native build instructions](../../docs/remote-kubernetes.md#build-teleport-on-buildbox).
Run `python3 modules/legacy_bot_join/prepare-test-build.py /path/to/scratch/core`
before building `teleport`. Build an additional `tbot` from the pre-fix commit
using the same toolchain. For
`d6fad5b83cb`, the pre-fix commit is `d9c221f4b87`. Transfer both builds to the
harness host and point the module at the pre-fix executable.

```bash
HARNESS_LEGACY_BOT_JOIN_OLD_TBOT=/path/to/pre-fix/tbot \
  bin/cluster --target beams-k3s run-plan legacy_bot_join \
    --binary /path/to/test-build/bin
```

The runtime directory passed to `--binary` contains the test-build `teleport`,
plus the branch's `tctl`, `tbot`, and `tsh`. The module enables the test option
on its isolated Auth server. Each stage logs the client binary's SHA-256 and
the serial number and generation of the certificate it checks. The bound-keypair
audit observations record the server-assigned instance IDs across onboarding,
renewal, and the client upgrade.

## Forged bot parameters

The `legacy-forge` actor tests the security fix itself. It onboards a victim bot,
then completes a valid `token` join for a different bot through the
unauthenticated `/webapi/host/credentials` endpoint. The request body names the
victim's instance ID with generation 99. Afterwards it renews the victim.
`checks.py` lists Auth's locks once the actor has finished.

Before the fix, the Proxy forwarded those fields and Auth trusted them. A
renewable join with an unverifiable generation is treated as a stolen
certificate, so Auth refuses the join and locks the named instance, even though
the instance belongs to another bot. With the fix, the fields no longer exist
and JSON decoding ignores them, so the join succeeds as a fresh instance.

The pre-fix server for this negative control is `d9c221f4b87` with the same
`prepare-test-build.py` step, paired with the branch's `tctl`, `tbot`, and
`tsh`. Against it, only this claim's five checks fail. The 16 compatibility
checks pass on both servers.

## Timing notes

- Auth validates a join token through its cache. A bound-keypair renewal sent
  immediately after onboarding can still see the token without a bound key and
  fails with `cannot perform first bound keypair join with existing credentials`.
  The script waits until the binding is visible before it renews.
- Through the Proxy, the new join service's refusal sometimes arrives as
  `code = Unknown desc = EOF` instead of `unknown service`. The Proxy's join
  forwarder (`lib/join/joinv1/forwarding_server.go`) can return the request
  goroutine's `Send` error before the response goroutine's `Recv` status.
  The script accepts either and records which one it saw.
