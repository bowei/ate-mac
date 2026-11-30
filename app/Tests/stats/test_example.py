import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[3]

# Emulate Lima's argv-preserving shell transport, not an installed host CLI.
FAKE = r'''
import hashlib, json, os, pathlib, subprocess, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
data = sys.stdin.buffer.read() if name in ("limactl", "sha256sum", "kubectl-ate") else b""
with open(os.environ["TRACE"], "a") as log:
    log.write(json.dumps({"tool": name, "args": args,
        "stdin": data.decode(errors="replace") if name != "limactl" or "-c" not in args else "<tar>",
        "lima_home": os.environ.get("LIMA_HOME"),
        "kubeconfig": os.environ.get("KUBECONFIG")}) + "\n")
if name == "limactl":
    if args[0] == "list":
        print(os.environ.get("VM_STATUS", "Running"))
        sys.exit(0)
    assert args[:6] == ["shell", "--tty=false", "--start=false", "--preserve-env=false", "--workdir", "/"]
    assert args[6] == "substrate"
    assert args[7:10] == ["sudo", "-n", "env"]
    assert args[10:18] == ["-u", "DOCKER_CONTEXT", "-u", "DOCKER_TLS_VERIFY",
        "-u", "DOCKER_CERT_PATH", "-u", "BUILDX_BUILDER"]
    assert args[20] == "DOCKER_HOST=unix:///var/run/docker.sock"
    command = args[21:]
    if command[:3] == ["bash", "-euo", "pipefail"]:
        sys.exit(int(os.environ.get("NOT_READY", "0")))
    if command[:2] == ["bash", "-c"]:
        command[2] = command[2].replace(
            "cache=/var/cache/ate-mac/example", "cache=" + "'" + os.environ["GUEST_CACHE"] + "'")
        command[5] = hashlib.sha256(b"verified test plugin").hexdigest()
        sys.exit(subprocess.run(command, input=data).returncode)
    if command[0] == "kubectl":
        assert command[1] == "--kubeconfig=/opt/ate-mac/kubeconfig"
        sys.exit(0)
    assert command[0] == "docker"
    args = command[1:]
    name = "docker"
if name == "docker":
    if args[:2] == ["port", "kind-registry"]:
        print("127.0.0.1:5101")
    elif args[0] == "inspect":
        repo = args[-1].rsplit(":", 1)[0]
        print(repo + "@sha256:" + "a" * 64)
    elif args[:2] == ["buildx", "build"]:
        assert args[2:5] == ["--builder", "default", "--load"]
        assert pathlib.Path(args[-1], "main.go").is_file()
        assert pathlib.Path(os.environ["DOCKER_CONFIG"], "cli-plugins/docker-buildx").is_file()
        sys.exit(int(os.environ.get("BUILD_FAIL", "0")))
elif name == "curl":
    pathlib.Path(args[args.index("-o") + 1]).write_bytes(
        b"corrupt" if os.environ.get("BAD_PLUGIN") else b"verified test plugin")
elif name == "sha256sum":
    sha, file = data.decode().strip().split("  ", 1)
    path = pathlib.Path(file)
    sys.exit(0 if path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == sha else 1)
elif name == "kubectl-ate":
    if args[0] == "get":
        if "-o" in args:
            print('{"goldenTag":"ready"}')
        else:
            sys.exit(1)
else:
    raise AssertionError(name)
'''


class ExampleTest(unittest.TestCase):
    def setUp(self):
        (ROOT / "build").mkdir(exist_ok=True)
        self.directory = tempfile.TemporaryDirectory(prefix="example test ", dir=ROOT / "build")
        self.addCleanup(self.directory.cleanup)
        self.base = pathlib.Path(self.directory.name)
        self.example = self.base / "example with spaces"
        shutil.copytree(ROOT / "example", self.example)
        self.state = self.base / "app state"
        self.tools = self.base / "app tools"
        self.bin = self.base / "guest bin"
        self.bin.mkdir()
        self.state.mkdir()
        (self.tools / "lima/bin").mkdir(parents=True)
        (self.tools / "bin").mkdir()
        (self.state / "tools-path").write_text(str(self.tools))
        (self.state / "kubeconfig").write_text("app config")
        (self.state / "substrate-version").write_text("v1.0.1")
        for path in [
            self.tools / "lima/bin/limactl", self.tools / "bin/kubectl-ate",
            *(self.bin / name for name in ("docker", "curl", "sha256sum")),
        ]:
            path.write_text("#!" + sys.executable + "\n" + FAKE)
            path.chmod(0o755)
        self.trace = self.base / "trace.jsonl"
        self.cache = self.base / "guest cache"
        self.env = {
            **os.environ, "ATE_MAC_STATE": str(self.state),
            "PATH": str(self.bin) + ":/usr/bin:/bin",
            "TRACE": str(self.trace), "GUEST_CACHE": str(self.cache),
            "DOCKER_HOST": "unix:///wrong-host-socket", "LIMA_HOME": "/wrong-lima",
            "KUBECONFIG": "/wrong-kubeconfig",
        }

    def run_script(self, name="run.sh", **env):
        return subprocess.run(
            ["/bin/bash", str(self.example / name)], env={**self.env, **env},
            capture_output=True, text=True, timeout=20,
        )

    def calls(self, tool=None):
        calls = [json.loads(line) for line in self.trace.read_text().splitlines()]
        return [call for call in calls if tool is None or call["tool"] == tool]

    def test_run_streams_context_and_manifests_and_reuses_verified_plugin(self):
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("kubectl-ate proxy actor", result.stdout)
        lima = self.calls("limactl")
        self.assertTrue(all(call["lima_home"] == str(self.state / "lima") for call in lima))
        apply = next(call for call in lima if "apply" in call["args"])
        self.assertIn("ghcr.io/agent-substrate/substrate/ateworker-gvisor@sha256:", apply["stdin"])
        create = next(call for call in self.calls("kubectl-ate") if "actor-template" in call["args"] and call["args"][0] == "create")
        self.assertIn("localhost:5101/hello@sha256:", create["stdin"])
        self.assertEqual(create["kubeconfig"], str(self.state / "kubeconfig"))
        self.assertEqual(list((self.cache / "contexts").iterdir()), [])
        self.assertEqual(len(self.calls("curl")), 1)
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.calls("curl")), 1)
        (self.cache / "docker/cli-plugins/docker-buildx").write_bytes(b"corrupt cache")
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.calls("curl")), 2)
        self.assertFalse(any("imagetools" in call["args"] for call in self.calls()))

    def test_build_failure_and_bad_checksum_remove_only_temporary_context(self):
        self.cache.mkdir()
        marker = self.cache / "keep"
        marker.write_text("unrelated cache")
        for env in ({"BUILD_FAIL": "7"}, {"BAD_PLUGIN": "1"}):
            with self.subTest(env=env):
                # Force first-use verification again.
                plugin = self.cache / "docker/cli-plugins/docker-buildx"
                if plugin.exists():
                    plugin.unlink()
                result = self.run_script(**env)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(list((self.cache / "contexts").iterdir()), [])
                self.assertEqual(marker.read_text(), "unrelated cache")
                self.assertFalse(any("create" in call["args"] for call in self.calls("kubectl-ate")))
                if "BAD_PLUGIN" in env:
                    self.assertFalse(plugin.exists())

    def test_preflight_never_starts_or_operates_on_unready_vm(self):
        for env in ({"VM_STATUS": "Stopped"}, {"NOT_READY": "1"}):
            with self.subTest(env=env):
                self.trace.unlink(missing_ok=True)
                result = self.run_script("cleanup.sh", **env)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.calls("kubectl-ate"))
                self.assertFalse(any("delete" in call["args"] for call in self.calls()))

    def test_cleanup_and_wrapper_preserve_stdin_and_argument_boundaries(self):
        result = self.run_script("cleanup.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        delete = next(call for call in self.calls("limactl") if "delete" in call["args"])
        self.assertEqual(delete["args"][-4:], ["delete", "namespace", "ate-hello", "--ignore-not-found"])
        argument = "label with spaces; $(touch NEVER) 'quote'"
        result = subprocess.run(
            ["/bin/bash", "-c", 'source "$1"; printf "manifest\\n" | kubectl apply -f - --selector "$2"',
             "test", str(self.example / "env.sh"), argument],
            env=self.env, capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        call = self.calls("limactl")[-1]
        self.assertEqual(call["args"][-1], argument)
        self.assertEqual(call["stdin"], "manifest\n")

    def test_missing_app_pointer_does_not_fall_back_to_host_tools(self):
        (self.state / "tools-path").unlink()
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no app tools-path", result.stderr)
        self.assertFalse(self.trace.exists())
