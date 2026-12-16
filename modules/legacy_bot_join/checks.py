"""Record bot instance continuity and any locks the forged join caused."""

import json

# exec_out merges stderr into stdout, so a tctl warning would corrupt the JSON.
LIST_LOCKS = ["sh", "-c", "tctl --config /etc/teleport/auth.yaml get locks --format json 2>/dev/null"]


def _bound_keypair_instances(events):
    observations = []
    for name in ("legacy-bk-current", "legacy-bk-previous"):
        joins = [
            {"id": event.get("uid"), "instance": event.get("bot_instance_id")}
            for event in events
            if event.get("event") == "bot.join"
            and event.get("bot_name") == name
            and event.get("method") == "bound_keypair"
            and event.get("success") is True
        ]
        instances = {join["instance"] for join in joins}
        observations.append({
            "case": name,
            "actor": "checks.py",
            "after": {
                "joins": joins,
                "count": len(joins),
                "same_instance": len(instances) == 1 and all(instances),
            },
        })
    return observations


def _victim_locks(cluster):
    """Locks targeting the instance the forger named, read with Auth's local admin."""
    records = cluster.read_json("legacy-forge", "/out/observations.json") or []
    initial = next((r for r in records if r.get("case") == "victim-initial"), None)
    instance = ((initial or {}).get("after") or {}).get("instance", "")
    # Count only after the forger's LAST step. Counting earlier could see "no locks" from
    # before the forged request was sent, and that passes for the wrong reason.
    finished = any(r.get("case") == "victim-renewal" for r in records)
    after = {"victim_instance": instance, "readable": "pending", "count": "", "locks": []}
    if instance and finished:
        after["readable"] = "no"
        rc, out = cluster.exec_out("auth", LIST_LOCKS)
        try:
            locks = json.loads(out) if rc == 0 else None
        except json.JSONDecodeError:
            locks = None
        if isinstance(locks, list):
            matching = [
                {"name": lock.get("metadata", {}).get("name"),
                 "message": lock.get("spec", {}).get("message")}
                for lock in locks
                if lock.get("spec", {}).get("target", {}).get("bot_instance_id") == instance
            ]
            after.update(readable="yes", count=len(matching), locks=matching)
    return {"case": "victim-locks", "actor": "checks.py", "after": after}


def act(cluster, _nodes):
    return _bound_keypair_instances(cluster.audit_events()) + [_victim_locks(cluster)]
