import json
import sys


def active_pods(pods):
    return [
        p for p in pods
        if not p["metadata"].get("deletionTimestamp")
        and p.get("status", {}).get("phase") != "Succeeded"
    ]


def healthy(p):
    return (
        p.get("status", {}).get("phase") == "Running"
        and any(c["type"] == "Ready" and c["status"] == "True"
                for c in p["status"].get("conditions", []))
    )


def ready(pods):
    active = active_pods(pods)
    return bool(active) and all(healthy(p) for p in active)


def summary(pods):
    active = active_pods(pods)
    count = sum(healthy(p) for p in active)
    pending = []
    for pod in active:
        if healthy(pod):
            continue
        status = pod.get("status", {})
        reason = next(
            (c["state"]["waiting"].get("reason", "waiting")
             for c in status.get("initContainerStatuses", []) + status.get("containerStatuses", [])
             if "waiting" in c.get("state", {})),
            status.get("phase", "Pending") if status.get("phase") != "Running" else "not ready",
        )
        pending.append(f'{pod["metadata"].get("name", "pod")} ({reason})')
    text = f"{count}/{len(active)} workloads ready"
    if pending:
        text += "; waiting for " + ", ".join(pending[:2])
    return text[:240]


if __name__ == "__main__":
    pods = json.load(sys.stdin)["items"]
    print("ATE_STATUS\t" + summary(pods), flush=True)
    sys.exit(0 if ready(pods) else 1)
