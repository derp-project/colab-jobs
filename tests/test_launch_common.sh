#!/bin/sh
# Local checks, no VM: the example launcher produces a script bash can parse, and the
# fetch/run/wait_for helpers behave (run against a temporary directory standing in for /content).
set -eu
CJ=$(cd "$(dirname "$0")/.." && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
python3 "$CJ/bin/dryrun.py" "$CJ/examples/launch_example.py" demo > "$T/job.sh"
grep -q '^PROJECT=demo$' "$T/job.sh" && grep -q 'fetch()' "$T/job.sh" && echo "ok: dryrun"
# exercise the helpers: extract the preamble functions and run them in $T
python3 - "$CJ" > "$T/fns.sh" <<'PY'
import sys; sys.path.insert(0, sys.argv[1] + "/lib"); import launch_common as L
print("\n".join(l for l in L.PREAMBLE.splitlines()[3:]))
PY
cat > "$T/t.sh" <<SH
LOG=$T/run.log; : > \$LOG; STALL=900; TICK=1; FETCH_EVERY=1
# GNU stat on the VM; map the two forms used to BSD stat when testing on macOS
stat() { if command stat -c %s /dev/null >/dev/null 2>&1; then command stat "\$@"; else
  case "\$2" in %Y) command stat -f %m "\$3" ;; %s) command stat -f %z "\$3" ;; esac; fi; }
. $T/fns.sh
run 10 sh -c 'echo hello' && grep -q '=== exit 0' \$LOG && echo "ok: run"
run 10 sh -c 'exit 3'; [ \$? = 3 ] && echo "ok: run exit code"
echo data > $T/src.txt
fetch "file://$T/src.txt" $T/dst.txt && [ -e $T/dst.txt.ok ] && echo "ok: fetch"
fetch "file://$T/missing" $T/x.txt || echo "ok: fetch failure"
wait_for $T/dst.txt.ok 1 && echo "ok: wait_for"
SH
bash "$T/t.sh"
