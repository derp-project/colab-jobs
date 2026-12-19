# Running compute on Google Colab from a Claude Code session

A field guide to driving Google Colab from the terminal with Google's Colab CLI, written for a
Claude Code instance (or a person) that needs a GPU or a big CPU and has none locally. The tools
in this repository (`bin/`, `lib/`) implement it; this file records why they work the way they do.
It was worked out in the watershed repository (2026-10/11) and in SHITViT (2026-12), where about
30 sessions ran through these scripts.

Prices observed, in Colab compute units per hour: CPU 0.08, T4 1.07, G4 about 8.9 (L4, A100 and
H100 are also offered; prices not measured). The two
expensive mistakes made here were both idle time: a session left running, and a driver that waited
for a log line that never came. Everything below is arranged so a session cannot outlive its job.

## 0. Preconditions on this machine

- The CLI is `~/.venv/bin/colab` (PyPI package `google-colab-cli`; **0.8.1** installed
  2026-12-07; `colab update --install` upgrades in place). On 2026-12-07 CLI 0.7.5 got
  `Forbidden (HTTP 403) ... runtime-proxy token may lack permission` on every ssh bridge call,
  even after a fresh login, while `new`/`stop`/`usage` worked; 0.8.1 fixed it at once. If the
  bridge starts failing again, upgrade the CLI before anything else. Elsewhere: `pip install
  google-colab-cli`. **Never install the PyPI package `colab-cli`**: an unrelated 2020 project
  that cannot run code remotely and downgrades `click`.
- Login is a one-time browser flow only the account owner can do: `~/.venv/bin/colab sessions` in
  a real terminal. The token is cached in `~/.config/colab-cli/token.json`; while that file is
  missing every command fails. A Claude Code session cannot do the login; ask.
- The ssh key `~/.ssh/colab_ed25519` exists, has no passphrase, and is used only for Colab. The
  CLI sends its public half to the runtime when it creates the bridge. (The CLI looks only for
  `~/.ssh/id_ed25519` and `id_ecdsa` by default, so the key is always passed explicitly.)
- How many sessions run at once is not settled; see "Concurrent sessions" below. Run `colab
  sessions` before `colab new`.
- `colab skill` prints Google's own usage guide for agents; `colab readme` the package README.

## 1. The ssh bridge is the way in

`colab ssh --proxy-mode -s NAME` is an OpenSSH ProxyCommand. Wrapped in `cssh.sh` it gives a
2.6 s round trip from this laptop, and `scp` and `rsync` work with the same options, with no file
size cap (the CLI's own `colab upload` goes through the Jupyter contents API and fails with a bare
`400 Bad Request` above about 100 MB). Remote user is `root`; the shell starts in `/root`;
uploads belong in `/content`.

```sh
#!/bin/sh
# cssh.sh SESSION [COMMAND...]: a command on a Colab session over ssh, or a shell.
S=$1; shift
K=${COLAB_SSH_KEY:-$HOME/.ssh/colab_ed25519}
exec ssh -i "$K" -o "ProxyCommand=$HOME/.venv/bin/colab ssh --proxy-mode -s $S -i $K" \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR root@colab "$@"
```

```sh
C=~/.venv/bin/colab
$C sessions                                 # none running? (two allowed)
$C usage | grep balance                     # write this number down
$C new -s job1 --gpu T4                     # or no --gpu for a CPU runtime; L4 G4 A100 H100
sh cssh.sh job1 'nvidia-smi -L; python -V; nproc; free -g | head -2; df -h /content | tail -1'
scp -i ~/.ssh/colab_ed25519 -o "ProxyCommand=$C ssh --proxy-mode -s job1 -i ~/.ssh/colab_ed25519" \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    code.zip data.zip root@colab:/content/
sh cssh.sh job1 'cd /content && unzip -qo code.zip -d work && cd work && pip install -q -r requirements.txt'
```

Repeating the scp options is tedious; put them in a shell function once (see `bin/run_job.sh`).

## 2. Run the job detached, log to a file, poll the file

Never run the long thing in the foreground of an ssh or `colab exec` call. Connections drop, and a
dropped `colab exec` neither runs nor cancels anything remotely. Start the job with `nohup` or
`setsid` so it survives, log to a file, make it print a marker when it is done, and read the file
with short calls.

```sh
sh cssh.sh job1 'cd /content/work && : > run.log && nohup sh -c "
  python train.py --out results 2>&1; echo EXIT=\$?
" >> run.log 2>&1 &'
```

Details that each cost a session's worth of idle time when they were missing:

- **Start a fresh log on every launch** (`: > run.log`). A stale `EXIT=0` from an earlier attempt
  makes a poller stop the session mid-run.
- **Poll the file the job actually writes.** A driver here once polled `run_fp.log` while the job
  wrote `run_t4.log`, printed nothing for 90 minutes, and billed the whole wait. Tail the newest
  log by glob (`ls -t run_*.log | head -1`) rather than a guessed name.
- **Print progress.** A job that is silent until it finishes is indistinguishable from a hung one.
  One line per item or epoch.
- **Give each step a cap and a stall timer** on the VM side, so a hang costs minutes. The shell
  function `run` in `lib/launch_common.py` kills a step whose log has not grown for 900 s
  or that passes its cap, then records the exit code and duration.
- **Make the launch idempotent** (`--resume` flags, a `/content/job.started` marker) so a
  relaunch after a dropped connection continues instead of restarting.
- Keep model and pip caches on the VM (`/root/.cache`); they vanish with the session, so pin
  package versions and record `pip freeze` into the results for reproducibility.

Polling from here, every two minutes, with a hard cap:

```sh
t0=$(date +%s)
while :; do
  sleep 120
  tail=$(sh cssh.sh job1 'tail -4 /content/work/run.log' 2>&1); echo "$tail"
  echo "$tail" | grep -q 'EXIT=' && break
  [ $(( $(date +%s) - t0 )) -gt 7200 ] && { echo "cap reached"; break; }
done
```

## 3. Collect, then stop. Stop on every exit path.

```sh
scp -r <same options> root@colab:/content/work/results/. ./results/colab-job1/
$C stop -s job1
$C sessions           # must show none, or only the other job
$C usage | grep balance
```

In a driver script, put the stop in a `trap finish EXIT` so a failed copy, a Ctrl-C or a bug still
stops the session. Colab prunes idle sessions eventually; do not rely on it. Write the units spent
(balance before minus after) into the result set's notes.

A complete driver that does sections 1 to 3 is `bin/run_job.sh NAME GPU LAUNCHER
OUT "PURPOSE"`: bundle, create, verify the GPU, scp, detached launch, poll with a copy-back of
`results/` on every poll, stop in a trap (INT/TERM/HUP too), and a ledger row. Its launchers are
Python files calling `launch(tag, script)` from `launch_common.py`, which `subprocess.Popen`s a
bash script with `start_new_session=True` (the detached start in Python form) and writes the
`EXIT=` line from a shell trap so a crash cannot leave the poller waiting. Verified end to end on
a CPU session 2026-12-07 with `launch_smoke.py` (Colab then had Python 3.13.18, torch 2.14.1).

## 4. `colab run` for one-shot scripts

`colab run [--gpu T4] script.py args...` rents a fresh VM, runs the script in its kernel with the
arguments forwarded as `sys.argv[1:]`, streams the output, and tears the VM down by itself.
Measured 2026-11-04 on a CPU runtime: 6 s end to end. It has no file transfer of its own and its
`--timeout` defaults to 30 s, so it suits a self-contained script that fetches what it needs (pip,
`gdown`, a public URL) and prints its result. It can also be a shebang:
`#!/usr/bin/env -S colab run --gpu T4`. For anything with inputs or outputs on this machine, use
the ssh route.

## 5. Things that hang, fail or surprise

- `colab repl`, `console`, `auth` and `drivemount` wait for a TTY. Never run them from a Claude
  Code session without piped stdin.
- `colab exec -s NAME -f script.py --timeout N` works but about one call in three from this laptop
  hung or lost its connection, and `--timeout` did not end it. If you must use it, keep each call
  short and wrap it in a local watchdog (`timeout` or a background kill). The ssh route did not
  show this.
- `colab upload` caps near 100 MB (see above); prefer scp. For
  files in the gigabytes, Google Drive: the owner mounts Drive from the session's web UI
  (`colab url -s NAME` prints the link), or shares files by link and the job fetches them with
  `gdown`. Link sharing is outward-facing; the owner decides.
- `colab ssh -s NAME` **creates the session if it does not exist** (CPU unless `--gpu`), so a typo
  in a session name is a new billable VM. `colab sessions` after any surprise.
- `colab ssh --rm` stops the session when the ssh connection closes. Handy for an interactive
  look, wrong for a detached job.
- GPU choice: a T4 is fine for inference-sized models; one decoder here took 16 s per call on a T4
  and 0.9 s on a G4, which looked like a hang in a job that printed nothing. Measure one item
  before committing to a long run.
- The VM's Python and CUDA versions change without notice (Python 3.13 and torch 2.11 in October
  2026). Record `python -V`, `pip freeze` and `nvidia-smi` into the results of every run.
- `colab url -s NAME` opens the web UI on the same session, where the owner can watch or stop it.

## 6. Checklist for a Claude Code session

1. `colab sessions`; `colab usage`. Note the balance.
2. `colab new -s NAME --gpu X`. Smoke test with `cssh.sh NAME 'nvidia-smi -L; python -V'`.
3. scp the code bundle and data. Install pinned requirements. Run the smallest possible test.
4. Launch detached with a fresh log and an `EXIT=` marker. Poll the newest log, with a cap.
5. scp results back. `colab stop -s NAME`. `colab sessions` shows it gone. `colab usage` again.
6. Write the environment record, the units spent and the incidents into the result set's notes.

## Concurrent sessions: what has been seen

Dated observations on one account; no rule is established, and the limit may have changed or
may depend on the GPU type and on availability.

- 2026-10-13, watershed: a T4 (`ws-t4`) and a G4 (`ws-g4`) ran together from 22:47 to 23:28,
  then the G4 alone; created by `real_run.sh` in one go (watershed `results/colab-real/NOTES.md`).
- 2026-12-08, SHITViT: a second `colab new --gpu T4` while a T4 ran was refused ("Allocation
  refused (precondition failed)").
- 2026-12-19, gtrsnipe: a T4 refused twice while another project's T4 ran; a CPU session
  started alongside it.

So T4 + G4 and T4 + CPU have both run together; T4 + T4 has been refused. The account owner's
reading (2026-12-19): on this tier Google grants or refuses a further GPU session according to
current load, so with spare capacity a second GPU may be granted, and when it is strained any
additional session may be limited to CPU. That fits all three observations. Treat a refusal as
normal: the driver ends with "session not created" and bills nothing; retry later or run on CPU.

## Lessons, 2026-12-08

- **One GPU session at a time** on this account: a second `colab new --gpu T4` while one runs is
  refused ("Allocation refused (precondition failed)"). The driver handles it cleanly (no session,
  ledger row "session not created", nothing billed). Run seeds or jobs one after another: a
  background shell loop that waits for the previous driver's `end (` line, then starts the next,
  and stops the chain if a run did not end `EXIT=0`.
- **`NOBUNDLE=1` reuses `work/<PROJECT>.zip` as it is.** While a chain of jobs that share a bundle
  is queued, do not rebuild the bundle (another job's driver would ship newer code to the
  remaining seeds). Build the next job's bundle only after the chain ends.
- **Keep the Mac awake** for long chains: `caffeinate -ims -t SECONDS` in the background (the
  polling driver runs locally; if the Mac sleeps, polling stops but the session keeps billing
  until the cap, and the session is not stopped).
- **Dry-run a launcher** with a stub `launch_common.py` (`def launch(tag, s): print(s)`) to see the
  generated shell script before paying for a VM.
- **Colab reclaims a session ~35-40 min after its client goes quiet.** On 2026-12-08 the Mac
  slept (a short harness caffeinate had lapsed), polling stopped, and the T4 session vanished
  with ~1 h of runs unfinished; the driver then hung in scp. `run_job.sh` now checks
  `colab sessions` before every poll and ends with status "session vanished" instead of
  ssh-ing (which would re-create the session on CPU). Run a long `caffeinate -ims` and keep the
  lid open on AC power.

### Large downloads (2026-12-08)

- Zenodo -> Colab ran at about 3 MB/s (CIFAR-100-C, 2.8 GB, about 15 min). Budget for that, and
  raise the job's `STALL` (a silent `curl -sS` writes nothing to the log until it finishes;
  the default 900 s stall guard would kill it).
- Fallback when a source is slow from Colab (owner's experience: Google Drive from inside Colab
  was orders of magnitude slower): download to the Mac, then push it with the driver's
  `EXTRA="file ..."` (scp over the ssh bridge). The six model files (65 MB) went that way.
- Check a running download from here: `cssh.sh NAME 'stat -c %s /content/file'` twice, 20 s
  apart. (`colab exec` has no `-c` option.)

## Lessons, 2026-12-13 to 2026-12-19 (folded into the tools)

- **A lost driver leaves no ledger row.** When the laptop crashed mid-job, Colab reclaimed the
  session about 40 minutes later, and the units spent were only visible as a gap in the balance.
  The driver now writes `WORK_DIR/colab-NAME.state` (starting balance and time) at launch;
  `REATTACH=1 bin/run_job.sh ...` resumes polling a session that still exists and writes the row
  when it ends, and `bin/ledger_row.sh` adds a row by hand for one that is already gone.
- **Silent steps are killed by the stall watchdog.** A `curl -sS` download run as a `run` step
  printed nothing for 15 minutes and was killed (exit 134), wasting a session. That was already
  in the lessons above and was repeated anyway, so it is now in the tool: `fetch URL DEST [MD5]`
  logs progress every minute, and `wait_for DEST.ok MINUTES` joins a background fetch.
- **The account can be shared between projects.** A session from another project looks like a
  stray. The driver lists other sessions and never stops one without `SESSION_PREFIX`; it also
  refuses to create a session without the prefix.
- **Keep the Mac awake automatically.** The driver runs `caffeinate -ims -w <driver pid>` on macOS,
  so the Mac stays awake exactly as long as a driver is polling.
- **A run that exits 0 is not necessarily a run that trained.** In SHITViT a variant overflowed
  in fp16, the gradient scaler skipped every optimizer step, and four runs finished "successfully"
  at chance accuracy. Put a short smoke step at the top of a job that asserts the model actually
  learns (loss falls, accuracy above chance) and `|| exit 1` on it. That check belongs in the
  project's training code; the tooling can only make it cheap to run first.
- **Dry-run every launcher**: `python3 bin/dryrun.py jobs/launch_x.py PROJECT` prints the exact
  bash the VM will run and checks it with `bash -n`.

## Lessons from watershed, folded in 2026-12-19

- **A failed `colab sessions` is not an answer.** From watershed's laptop about one CLI call in
  three hung or dropped (2026-10/11). The driver used to read any failed listing as "no such
  session": right after `colab new` that made it exit without stopping the session it had just
  created, and during a poll it called a live session "vanished" and skipped the stop. Both leave
  a session billing. The driver now retries the listing, treats a failure as "unknown" (skip the
  poll), confirms the stop with a good listing, and runs `colab stop` on its own session at the
  end even when the listing calls it gone: `stop` never creates a session (only `ssh` does), and
  the listing can be wrong while exiting 0. In CLI 0.8.1 (`colab_cli/common.py`,
  `sync_sessions`), when the local session store is empty and authentication fails, `colab
  sessions` prints "No active sessions found on server." with exit status 0; and a server session
  missing from the local store lists as `[?]`, not by name.
  `tests/test_run_job.sh` covers both cases with a stub CLI.
- **Every remote call needs a kill timer.** `--timeout` on `colab exec` did not end hung calls in
  watershed, and the 2026-12-08 driver hung in scp. The driver wraps each `colab`, ssh and scp
  call in `tmo`, which runs the command in its own process group and kills the group: ssh's
  ProxyCommand (`colab ssh --proxy-mode`) inherits the `$(...)` pipe, so killing ssh alone leaves a
  hung proxy holding it and the substitution waiting. (A `( sleep N; kill $p ) &` watchdog has the
  same problem with its own sleeper unless its output is redirected.) ssh/scp also carry
  `ServerAliveInterval` and `ConnectTimeout`. The stub test includes a hung ssh with a child on
  the pipe.
- **Large results and per-poll copy-back.** watershed writes rendered audio under `results/` and
  copies back to a spinning disk. `COPY_EACH_POLL=0` copies only at the end.
- **ffmpeg is part of the environment** when codec or filter results are reported: Colab had
  6.1 while the laptop had MacPorts 9.0, and watershed never mixes numbers from the two.
  `environment` records `ffmpeg -version` when ffmpeg is present.

## Lessons from gtrsnipe, 2026-11-20 to 2026-12-19

gtrsnipe drove Colab by hand (a copy of `cssh.sh`, a `job.sh` per run, a polling loop, a
free-form `usage.txt`) for three dettato transcription runs, before this repository existed.

- **The one-GPU limit is per account, not per project.** On 2026-12-19 a T4 was refused twice
  because another project's T4 session (`shv-bnstat2`) was running. The job went to a CPU runtime
  instead. A driver that is refused a GPU should say whose session holds it (the "other sessions"
  line does).
- **The balance is shared too, so "Spent" can include another project's units.** The CPU job's
  before/after figures included that T4's units (1.07/h against the CPU's 0.08/h) for as long as
  the two overlapped, so the delta overstated gtrsnipe's spend by an unknown amount. `run_job.sh` now notes in the ledger row's status any
  other session seen at the start, at any poll or at the end ("spent shared with: ..."). Treat
  such a row's Spent as an upper bound; estimate from wall time x the rate instead.
- **Name every session with the project's prefix, ad hoc ones included.** A hand-made session
  named `baseline-cpu` looked like a stray to another project's Claude session, which had to ask
  whose it was. With the prefix rule, an unprefixed name is ambiguous to every project.
- **A CPU runtime is 2 vCPUs, and torch used 1 thread** (Python 3.13.18, torch 2.14.1+cpu, 12 GB
  RAM). The model ran at about 12 s per second of audio, 20 to 30 times slower than a T4, at
  one thirteenth of the hourly rate: about 0.3 CU for this 4-hour job. A CPU runtime is a sensible
  fallback when no GPU is free and time does not matter, but not a saving. `environment` now prints torch's thread count.
- **Poll for `EXIT=`, never for a progress line.** A hand-written poller matched a per-file line
  the job never printed, and would have run to its cap after the job finished. The driver's
  `EXIT=` trap removes the need to guess.
- **Upload the job file before launching it.** A hand launch of `bash job.sh` without the scp
  ended at once with exit 127. The driver copies the launcher in the same step as the bundle.
- **Out of memory on a T4 (15 GB) with 7-minute audio** in one stage of a multi-model pipeline
  (dettato's drum transcriber on a solo guitar recording). Long inputs need a memory check per
  stage, not per job; skipping the stage (an environment switch) was the fix.

## A session listed as `[?]` (2026-12-19)

`colab sessions` names a session only if the CLI's local store (`~/.config/colab-cli`, shared by
every project on the machine) still has it; otherwise it lists as `[?] <endpoint>`. The store
itself is file-locked, so concurrent drivers do not corrupt it, but a session can still lose its
local entry: a prune after a bad server response, or a session created on another machine. If
that happens to the driver's own session, the name looks "absent", `colab stop -s NAME` fails
with "not found", and the session keeps billing. The driver therefore records the `[?]` sessions
present at its start (someone else's) and, if a new one has appeared by the time it stops, ends
with `STOP NOT CONFIRMED (unnamed: <endpoint>)` instead of reporting the stop confirmed. Stop such
a session from the web UI (Runtime > Manage sessions). Only the stop checks this: during polls a
`[?]` session is ignored, so another machine's session cannot stall a job.
