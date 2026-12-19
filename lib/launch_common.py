"""Shared by the job files (launchers). Copied to /content by bin/run_job.sh.

A launcher runs on the Colab VM as `python3 /content/<launcher>.py` and calls
`launch(tag, script)`. That unpacks the code bundle (/content/<PROJECT>.zip) into
/content/<PROJECT> and starts `script` (bash) detached with start_new_session=True, so a dropped
ssh connection cannot take it down. PROJECT is read from /content/PROJECT (written by the driver).

Inside the script:
  $LOG            /content/<PROJECT>/results/run_<tag>.log. The driver polls the newest
                  results/run_*.log and stops when it shows EXIT=. An EXIT trap writes that line
                  with the script's final status: do not echo it yourself; end the script with the
                  step whose status should count (or `exit N`). Use `|| exit 1` on steps that must
                  succeed for later ones to make sense.
  run CAP CMD...  runs CMD, appending to $LOG; kills it if $LOG has not grown for $STALL seconds
                  (default 900) or CMD passes CAP seconds; records exit code and duration.
                  A step that prints nothing for 15 minutes is killed: anything slow and silent
                  (downloads, unpacking) belongs in `fetch`, or in the background with a wait loop.
  fetch URL DEST [MD5]
                  downloads URL to DEST with curl, writing a progress line to $LOG every 60 s (so
                  the stall timer never fires), then checks the md5 if given. Returns non-zero on
                  failure. Run it in the background (`fetch ... &`) to overlap with other steps,
                  then `wait_for DEST.ok MINUTES` before using the file.
  wait_for FILE MINUTES
                  waits until FILE exists, printing a line every minute; fails after MINUTES.
  environment TAG writes results/environment_<TAG>.txt (python, torch if present, GPU, ffmpeg if
                  present, pip freeze, BUILD stamp).

Files sent with the driver's EXTRA="..." land in /content as they are; a data archive is unpacked
by the job itself, e.g. `unzip -qo /content/data.zip -d .` as its first step.

The launch is idempotent per tag: /content/job.<tag>.started marks it, so re-running the launcher
after a dropped connection prints "already launched" instead of starting a second copy. Results
(metrics, logs) go under results/; anything large (checkpoints, datasets) goes outside it, e.g.
/content/ckpt and /content/data, so the per-poll copy-back stays small.
"""

import subprocess
from pathlib import Path


def project() -> str:
    p = Path("/content/PROJECT")
    return p.read_text().strip() if p.exists() else "work"


PREAMBLE = r'''
cd /content && mkdir -p "$PROJECT" data ckpt && unzip -qo "$PROJECT.zip" -d "$PROJECT"
cd "/content/$PROJECT" && mkdir -p results
STALL=${STALL:-900}; TICK=${TICK:-15}; FETCH_EVERY=${FETCH_EVERY:-60}
run() {
  cap=$1; shift; "$@" >> $LOG 2>&1 & p=$!; t0=$SECONDS
  while kill -0 $p 2>/dev/null; do
    sleep $TICK
    if [ $(( $(date +%s) - $(stat -c %Y $LOG) )) -gt $STALL ]; then echo "STALLED ${STALL}s: killing" >> $LOG; kill -ABRT $p; sleep 5; kill -9 $p 2>/dev/null; fi
    if [ $((SECONDS - t0)) -gt $cap ]; then echo "cap ${cap}s reached: killing" >> $LOG; kill -9 $p 2>/dev/null; fi
  done
  wait $p; rc=$?; echo "=== exit $rc after $((SECONDS - t0))s: $(echo "$*" | head -1 | cut -c1-120)" >> $LOG; return $rc
}
fetch() {
  url=$1; dest=$2; md5=${3:-}; rm -f "$dest.ok"; t0=$SECONDS
  curl -sSL --fail -o "$dest" "$url" & c=$!
  while kill -0 $c 2>/dev/null; do
    sleep $FETCH_EVERY; echo "fetch $(basename "$dest"): $(stat -c %s "$dest" 2>/dev/null || echo 0) bytes after $((SECONDS - t0))s" >> $LOG
  done
  wait $c || { echo "fetch $dest: curl failed" >> $LOG; return 1; }
  if [ -n "$md5" ]; then echo "$md5  $dest" | md5sum -c - >> $LOG 2>&1 || { echo "fetch $dest: md5 mismatch" >> $LOG; return 1; }; fi
  touch "$dest.ok"; echo "fetch $(basename "$dest"): done in $((SECONDS - t0))s" >> $LOG
}
wait_for() {
  f=$1; n=$2; i=0
  while [ ! -e "$f" ]; do
    [ $i -ge $n ] && { echo "wait_for $f: not there after $n min" >> $LOG; return 1; }
    sleep $FETCH_EVERY; i=$((i + 1)); echo "waiting for $(basename "$f") ($i min)" >> $LOG
  done
}
environment() {
  (echo "--- $1 ---"; date -u +%Y-%m-%dT%H:%M:%SZ; python -V
   python -c "import torch; print('torch', torch.__version__, '| cuda', torch.version.cuda, torch.cuda.is_available(), '|', torch.cuda.get_device_name(0) if torch.cuda.is_available() else 'cpu', '| threads', torch.get_num_threads())" 2>/dev/null || echo "no torch"
   nvidia-smi -L 2>/dev/null || echo "no nvidia-smi"; echo "cpus $(nproc)"; free -g | head -2
   command -v ffmpeg >/dev/null && ffmpeg -version | head -1   # codec results depend on the build
   cat BUILD 2>/dev/null || echo "no BUILD stamp: bundle made without bin/bundle.sh"
   echo "--- pip freeze ---"; pip freeze) > results/environment_$1.txt 2>&1
}
'''


def job_script(tag: str, script: str, proj: str = None) -> str:
    """The complete bash script launch() runs: header (LOG, EXIT trap), preamble, the job."""
    proj = proj or project()
    # LOG and the EXIT trap come before the preamble, so a failed unzip or a crashed step still
    # ends with an EXIT= line and the driver stops waiting.
    head = (f"PROJECT={proj}\n"
            f"LOG=/content/{proj}/results/run_{tag}.log\n"
            "mkdir -p \"$(dirname $LOG)\" && : > $LOG\n"
            "trap 'echo \"EXIT=$?\" >> $LOG' EXIT\n"
            f"echo \"=== job {tag} start $(date -u +%H:%M:%SZ)\" >> $LOG\n")
    return head + PREAMBLE + script


def launch(tag: str, script: str) -> None:
    started = Path(f"/content/job.{tag}.started")
    if started.exists():
        print("already launched")
    else:
        started.touch()
        subprocess.Popen(["bash", "-c", job_script(tag, script)], start_new_session=True, cwd="/content",
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=open(f"/content/job.{tag}.stderr", "w"))
        print("launched", tag)
    print("__OK__")
