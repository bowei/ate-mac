import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

_path = pathlib.Path(__file__).parents[3] / "guest" / "pods-ready.py"
_spec = importlib.util.spec_from_file_location("setup_readiness", _path)
readiness = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(readiness)


def pod(phase="Running", ready=True, deleting=False):
    return {
        "metadata": {"deletionTimestamp": "2026-11-29" if deleting else None},
        "status": {
            "phase": phase,
            "conditions": [{"type": "Ready", "status": "True" if ready else "False"}],
        },
    }


class SetupReadinessTest(unittest.TestCase):
    def test_default_deploy_allows_actor_proxy_client(self):
        harness = """
cd() { :; }
source() { :; }
kubectl() { :; }
touch() { :; }
python3() {
  "$TEST_PYTHON" -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$@"
}
export -f cd source kubectl touch python3
exec bash "$1" substrate
"""
        result = subprocess.run(
            ["bash", "-c", harness, "--", str(_path.with_name("setup.sh"))],
            env={**os.environ, "TEST_PYTHON": sys.executable,
                 "SUBSTRATE_VERSION": "v1.0.1", "IMAGE_REPO": "example.invalid/substrate"},
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        args = json.loads(next(line for line in result.stdout.splitlines() if line.startswith("[")))
        self.assertEqual(args[1:4], ["./bin/ate-setup", "deploy", "ate-system"])
        self.assertIn(
            "--ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-system/sa/atenet-client",
            args,
        )

    def test_rollout_does_not_wait_for_deleted_or_completed_pods(self):
        self.assertTrue(readiness.ready([
            pod(), pod(ready=False, deleting=True), pod(phase="Succeeded", ready=False),
        ]))

    def test_active_pods_must_be_running_and_ready(self):
        self.assertFalse(readiness.ready([pod(), pod(ready=False)]))
        self.assertFalse(readiness.ready([pod(phase="Pending")]))
        self.assertTrue(readiness.ready([pod(), pod()]))

    def test_empty_or_completed_install_is_not_ready(self):
        self.assertFalse(readiness.ready([]))
        self.assertFalse(readiness.ready([pod(phase="Succeeded")]))

    def test_summary_counts_current_pods_and_explains_image_waits(self):
        pending = pod(phase="Pending", ready=False)
        pending["metadata"]["name"] = "atelet-123"
        pending["status"]["containerStatuses"] = [{
            "state": {"waiting": {"reason": "ImagePullBackOff"}},
        }]
        self.assertEqual(
            readiness.summary([pod(), pending, pod(deleting=True), pod(phase="Succeeded")]),
            "1/2 workloads ready; waiting for atelet-123 (ImagePullBackOff)",
        )
        self.assertEqual(readiness.summary([pod(), pod()]), "2/2 workloads ready")
        self.assertEqual(readiness.summary([]), "0/0 workloads ready")

    def test_download_progress_measures_bytes_and_preserves_exit_status(self):
        with tempfile.TemporaryDirectory() as directory:
            destination = pathlib.Path(directory) / "download"
            result = subprocess.run([
                sys.executable, str(_path.with_name("download-progress.py")), "Docker", str(destination),
                sys.executable, "-c",
                "import pathlib,sys; pathlib.Path(sys.argv[1]).write_bytes(b'x' * 1048576); print('raw output'); sys.exit(7)",
                str(destination),
            ], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 7)
            self.assertIn("ATE_STATUS\tdownloading Docker: received 1.0 MiB", result.stdout)
            self.assertIn("raw output", result.stdout)
