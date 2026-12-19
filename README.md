# colab-jobs

Run batch jobs on Google Colab GPUs from a laptop, with a session that cannot outlive its job and
a ledger of what every session cost. Shell plus one Python file; built on Google's Colab CLI
(`pip install google-colab-cli`, 0.8.1+) and its ssh bridge.

Extracted from SHITViT's `tools/colab` (2026-12-19), which had grown out of watershed's
`colab/remote`. Field notes, failure modes and the reasons behind each design choice:
[`docs/COLAB.md`](docs/COLAB.md).

## What it does

`bin/run_job.sh NAME GPU LAUNCHER OUT "PURPOSE"`, from a project's root:

1. checks sessions and balance; refuses a name that exists or lacks the project's prefix;
2. bundles the project's code (`bin/bundle.sh`, stamped with the git commit);
3. creates the session, checks the GPU, copies the bundle, helper and job file;
4. starts the job detached, polls its log, copies `results/` back on every poll;
5. stops the session on every exit path (done, failure, cap, Ctrl-C) and appends a ledger row.

A job file (`jobs/launch_<x>.py`) calls `launch(tag, script)` from `lib/launch_common.py`; the
script is bash with helpers: `run CAP cmd` (cap and stall timer per step), `fetch URL DEST [MD5]`
(downloads with progress lines), `wait_for FILE MIN`, `environment TAG` (versions, GPU, pip freeze,
commit). See `examples/launch_example.py`.

## Setup

1. `pip install google-colab-cli` into a venv (default path `~/.venv/bin/colab`; override with
   `COLAB_CLI`), then `colab sessions` once in a real terminal to log in.
2. An ssh key for Colab only: `ssh-keygen -t ed25519 -N '' -f ~/.ssh/colab_ed25519` (override
   with `COLAB_SSH_KEY`).
3. In the project root: copy `examples/colab-jobs.conf` and edit it; add `work/` to `.gitignore`;
   put job files in `jobs/`.

## Use

```sh
P=~/src/colab-jobs                               # wherever this repository lives
python3 $P/bin/dryrun.py jobs/launch_x.py myproject     # see the script the VM will run
sh $P/bin/run_job.sh myp-x T4 launch_x.py results/colab/2026-12-19-x "what this run is for"
```

Run it in the background (it polls for as long as the job runs). Options, as environment
variables: `CAP_MIN` (default 120), `POLL_S` (120), `EXTRA="file ..."` (more files to copy to
/content), `NOBUNDLE=1` (reuse the existing bundle, e.g. for a chain of jobs on one commit),
`REATTACH=1` (resume a job whose driver died while the session lives on), `COPY_EACH_POLL=0` (copy
`results/` back only at the end, for jobs that write large files there; also settable in
`colab-jobs.conf`), `COPY_TIMEOUT` (seconds allowed for the first copy and the last, default 1800).
Every `colab`, ssh and scp call has a kill timer (`CLI_TIMEOUT`, default 60 s; `SSH_TIMEOUT`, 120 s)
that kills its whole process group. A `colab sessions` that fails counts as "unknown", never as
"the session is gone", and the driver runs `colab stop` on its own session at the end whatever the
listing said (`stop` never creates a session; `ssh` would). After a session whose
driver died and whose session is gone: `sh $P/bin/ledger_row.sh NAME GPU STATUS PURPOSE`.

## Tests

`sh tests/test_launch_common.sh` (no VM): the example launcher dry-runs to valid bash, and the
`run`, `fetch` and `wait_for` helpers behave. `sh tests/test_run_job.sh` (no VM, about 10 s): the
driver against stub `colab`/`ssh`/`scp`, including a session listed only as `[?]` at the stop, and a `colab sessions` that fails right after
`new` and during a poll (both leaked a billing session before 2026-12-19).

## Not yet

- Only one project's sessions are tracked per ledger; nothing aggregates across projects.
- `run_job.sh` and `REATTACH` have been exercised in their SHITViT form (about 30 sessions), not
  yet in this generalised form: the first real job through it is the real test.
