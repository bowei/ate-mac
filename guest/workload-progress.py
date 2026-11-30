"""Report current pod readiness while the installer is running."""
import importlib.util
import json
import pathlib
import subprocess
import sys

spec = importlib.util.spec_from_file_location(
    "pods_ready", pathlib.Path(__file__).with_name("pods-ready.py"))
pods_ready = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pods_ready)


def report():
    try:
        result = subprocess.run(
            ["kubectl", "--request-timeout=3s", "-n", "ate-system", "get", "pods", "-o", "json"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5,
        )
        if result.returncode == 0:
            pods = json.loads(result.stdout)["items"]
            text = pods_ready.summary(pods) if pods else "waiting for Substrate workloads to be created"
            print("ATE_STATUS\t" + text, flush=True)
    except (subprocess.TimeoutExpired, json.JSONDecodeError):
        pass


if __name__ == "__main__":
    with subprocess.Popen(sys.argv[1:]) as process:
        while True:
            try:
                sys.exit(process.wait(timeout=3))
            except subprocess.TimeoutExpired:
                report()
