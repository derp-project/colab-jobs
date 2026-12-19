"""Example job: copy to your project's jobs/ directory and edit. Runs on the VM."""
import sys

sys.path.insert(0, "/content")
from launch_common import launch

URL = "https://example.org/dataset.tar"   # placeholder
launch("example", "\n".join([
    "environment example",
    f"fetch '{URL}' /content/data/dataset.tar &",           # downloads overlap the next steps
    "run 600 python -u -c 'print(\"smoke test\")' || exit 1",
    "wait_for /content/data/dataset.tar.ok 40 || exit 1",
    "run 3600 python -u -m mypkg.train --data /content/data --out results/train",
]) + "\n")
