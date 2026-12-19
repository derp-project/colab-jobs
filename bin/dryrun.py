"""dryrun.py LAUNCHER [PROJECT]: print the bash script a launcher would run on the VM, without
a VM. Checks it with `bash -n`. Run it before paying for a session."""
import runpy, subprocess, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "lib"))
import launch_common  # noqa: E402

proj = sys.argv[2] if len(sys.argv) > 2 else "work"
out = {}
launch_common.launch = lambda tag, s: out.update(tag=tag, s=launch_common.job_script(tag, s, proj))
sys.modules["launch_common"] = launch_common
runpy.run_path(sys.argv[1], run_name="__main__")
print(out["s"])
r = subprocess.run(["bash", "-n"], input=out["s"], text=True, capture_output=True)
print(f"# bash -n: {'OK' if r.returncode == 0 else r.stderr}", file=sys.stderr)
sys.exit(r.returncode)
