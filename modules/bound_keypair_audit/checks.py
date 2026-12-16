"""Correlate the audit event with the token name returned by `tctl bots add`."""

CREATE_RECEIPT = "/var/lib/teleport/harness-bk-audit-created-token"


def act(cluster, _nodes):
    rc, output = cluster.exec_out("auth", ["cat", CREATE_RECEIPT])
    if rc != 0 or not output.strip():
        return []

    token_name = output.strip()
    event = next(
        (
            event
            for event in cluster.audit_events()
            if event.get("event") == "join_token.create" and event.get("name") == token_name
        ),
        {},
    )
    return [{
        "case": "create-event",
        "actor": "checks.py",
        "before": {"token_name": token_name},
        "after": event,
    }]
