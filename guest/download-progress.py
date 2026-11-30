"""Run a download while reporting measured bytes, without inventing a total."""
import pathlib
import subprocess
import sys


def report(name, path):
    size = path.stat().st_size if path.exists() else 0
    print(f"ATE_STATUS\tdownloading {name}: received {size / (1024 * 1024):.1f} MiB",
          flush=True)


if __name__ == "__main__":
    name, filename = sys.argv[1:3]
    path = pathlib.Path(filename)
    with subprocess.Popen(sys.argv[3:]) as process:
        while True:
            report(name, path)
            try:
                code = process.wait(timeout=1)
                report(name, path)
                sys.exit(code)
            except subprocess.TimeoutExpired:
                pass
