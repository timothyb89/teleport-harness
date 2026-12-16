"""Enable the harness's test switch in a disposable Core source tree."""

import sys
from pathlib import Path

if len(sys.argv) != 2:
    raise SystemExit("Usage: python3 prepare-test-build.py <scratch-core-tree>")

service = Path(sys.argv[1]) / "lib/service/service.go"
source = service.read_text()
anchor = "\tapiConf := &auth.APIConfig{\n"
if source.count(anchor) != 1 or "DisableJoinV1:" in source:
    raise SystemExit(f"Could not locate the unmodified Auth API config in {service}")

setting = '\t\tDisableJoinV1:    os.Getenv("HARNESS_TEST_DISABLE_JOIN_V1") == "yes",\n'
service.write_text(source.replace(anchor, anchor + setting))
