#!/bin/sh
# run_job.sh NAME GPU LAUNCHER OUT "PURPOSE": one Colab job end to end over the Colab CLI's ssh
# bridge. Run it from the project's root, which holds colab-jobs.conf (see the README).
#
#   NAME      session name; must start with SESSION_PREFIX and must not already exist
#   GPU       cpu | T4 | L4 | G4 | A100 | H100
#   LAUNCHER  job file that runs on the VM: a path, or a bare name looked up in JOBS_DIR
#   OUT       local directory for results, e.g. results/colab/<date>-<tag>
#   PURPOSE   one line for the ledger
#
# Steps: check sessions and balance; build the bundle (bin/bundle.sh) unless NOBUNDLE=1;
# `colab new`; verify the runtime (nvidia-smi for a GPU); scp the bundle, launch_common.py, the
# launcher, the project name and any EXTRA="file ..." to /content; start the detached job; poll the
# newest /content/$PROJECT/results/run_*.log every POLL_S seconds (default 120), copying results/
# back into OUT on every poll; stop when the log shows EXIT= or after CAP_MIN minutes (default 120).
# The session is stopped on every exit path, then the ledger gets one row (balance before/after).
#
# REATTACH=1 run_job.sh NAME GPU LAUNCHER OUT "PURPOSE" picks up a job whose driver died (laptop
# crash, closed terminal) while its session still exists: no create, copy or launch; it polls,
# collects, stops and writes the ledger row. The starting balance comes from the state file the
# first driver wrote (WORK_DIR/colab-NAME.state), or is left as "?".
#
# Never ssh to NAME after it has been stopped: `colab ssh` re-creates a missing session.
#
# Every colab, ssh and scp call runs under a kill timer (`tmo`): from a laptop, about one CLI call
# in three has been seen to hang or drop, and a hung call would otherwise stall the driver past
# its cap with the session billing. A failed `colab sessions` is "unknown", never "absent": only a
# listing that succeeded and lacks NAME counts as the session being gone, so a transient CLI
# failure cannot make the driver skip the stop. COPY_EACH_POLL=0 (env or colab-jobs.conf) copies
# results/ back only at the end, for jobs that write large files there.
set -u
CJ=$(cd "$(dirname "$0")/.." && pwd)                     # this tool's repository
[ -f colab-jobs.conf ] || { echo "run from the project root (no colab-jobs.conf here)" >&2; exit 2; }
. ./colab-jobs.conf
: "${PROJECT:?set PROJECT in colab-jobs.conf}" "${BUNDLE_PATHS:?set BUNDLE_PATHS in colab-jobs.conf}"
LEDGER=${LEDGER:-docs/colab-ledger.md}; JOBS_DIR=${JOBS_DIR:-jobs}; WORK_DIR=${WORK_DIR:-work}
SESSION_PREFIX=${SESSION_PREFIX:-}
# The prefix is what keeps projects that share an account out of each other's sessions: with an
# empty one every session counts as this project's, so refuse to run without it.
[ -n "$SESSION_PREFIX" ] || { echo "set SESSION_PREFIX in colab-jobs.conf (e.g. myp-)" >&2; exit 2; }
[ $# -eq 5 ] || { echo "usage: $0 NAME GPU LAUNCHER OUT PURPOSE" >&2; exit 2; }
NAME=$1; GPU=$2; LAUNCHER=$3; OUT=$4; PURPOSE=$5
CAP_MIN=${CAP_MIN:-120}; POLL_S=${POLL_S:-120}; EXTRA=${EXTRA:-}; REATTACH=${REATTACH:-0}
COPY_EACH_POLL=${COPY_EACH_POLL:-1}; COPY_TIMEOUT=${COPY_TIMEOUT:-1800}
C=${COLAB_CLI:-$HOME/.venv/bin/colab}; K=${COLAB_SSH_KEY:-$HOME/.ssh/colab_ed25519}
BUNDLE=$WORK_DIR/$PROJECT.zip; STATE=$WORK_DIR/colab-$NAME.state
# tmo SECONDS CMD...: run CMD (an executable, not a shell function) in its own process group and
# kill the whole group after SECONDS (exit 124), and any stragglers when CMD ends. The group matters:
# ssh's ProxyCommand (`colab ssh --proxy-mode`) inherits the `$(...)` pipe, so killing ssh alone
# would leave a hung proxy holding it open and the substitution waiting.
tmo() {
  perl -e '$t = shift; $p = fork; die "fork: $!" unless defined $p;
    if (!$p) { setpgrp(0, 0); exec @ARGV or exit 127 }
    setpgrp($p, $p); $SIG{ALRM} = sub { kill "KILL", -$p; exit 124 }; alarm $t;
    waitpid($p, 0); $rc = $?; alarm 0; kill "TERM", -$p;
    exit($rc & 127 ? 128 + ($rc & 127) : $rc >> 8)' "$@"
}
CLI_TIMEOUT=${CLI_TIMEOUT:-60}; SSH_TIMEOUT=${SSH_TIMEOUT:-120}
SSH() { tmo "$SSH_TIMEOUT" sh "$CJ/bin/cssh.sh" "$NAME" "$@"; }
SSHOPTS="-o ConnectTimeout=60 -o ServerAliveInterval=30 -o ServerAliveCountMax=4"
SCP() { t=$1; shift; tmo "$t" scp -q -i "$K" -o "ProxyCommand=$C ssh --proxy-mode -s $NAME -i $K" $SSHOPTS -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$@"; }
log() { echo "$(date '+%H:%M:%S') $*"; }
balance() { tmo "$CLI_TIMEOUT" $C usage 2>/dev/null | sed -n 's/^Current balance: \([0-9.]*\).*/\1/p'; }
# The session list, or failure. Three tries, so one dropped call is not taken for an answer.
SESSIONS_OUT=""
list_sessions() {
  for _i in 1 2 3; do
    SESSIONS_OUT=$(tmo "$CLI_TIMEOUT" $C sessions 2>&1) && return 0
    sleep "${SESSIONS_RETRY_S:-10}"
  done
  return 1
}
# session_state NAME: prints present, absent or unknown (the listing itself failed).
session_state() {
  list_sessions || { echo unknown; return; }
  if printf '%s\n' "$SESSIONS_OUT" | names_in | grep -qxF -- "$1"; then echo present; else echo absent; fi
}
names_in() { sed -n 's/^\[\([^]]*\)\].*/\1/p'; }   # exact names, matched whole (never grep -w)
# Sessions the CLI cannot match to its local store list as "[?] <endpoint> | ...", not by name.
unnamed_in() { sed -n 's/^\[?\] *\([^ |]*\).*/\1/p'; }
session_names() { list_sessions && printf '%s\n' "$SESSIONS_OUT" | names_in; }
CREATED=0; GONE=0; STATUS="not started"; T_START=$(date +%s)

case $NAME in "$SESSION_PREFIX"*) ;; *) echo "session name must start with '$SESSION_PREFIX'" >&2; exit 2 ;; esac
case $LAUNCHER in */*) LP=$LAUNCHER ;; *) LP=$JOBS_DIR/$LAUNCHER ;; esac
[ -f "$LP" ] || { echo "no launcher $LP" >&2; exit 2; }
LB=$(basename "$LP")
mkdir -p "$WORK_DIR" "$(dirname "$LEDGER")"

# The account may be shared with other projects: list their sessions, never touch them.
others=$(session_names | grep -v -- "^$SESSION_PREFIX" | tr '\n' ' ')
[ -n "$others" ] && log "note: other sessions on this account (left alone): $others"
others_seen() {   # other projects' sessions now, merged into OTHERS_SEEN (they share the balance)
  for o in $(session_names | grep -v -- "^$SESSION_PREFIX"); do
    case " $OTHERS_SEEN " in *" $o "*) ;; *) OTHERS_SEEN="$OTHERS_SEEN $o" ;; esac
  done
}
OTHERS_SEEN=""; others_seen
# Unnamed sessions already there at the start belong to someone else (e.g. another machine).
UNNAMED_START=""; list_sessions && UNNAMED_START=$(printf '%s\n' "$SESSIONS_OUT" | unnamed_in | tr '\n' ' ')

if [ "$REATTACH" = 1 ]; then
  st=$(session_state "$NAME")
  [ "$st" = present ] || { echo "session $NAME is $st (colab sessions); nothing to reattach to" >&2; exit 2; }
  B0=$(sed -n 's/^balance_before=//p' "$STATE" 2>/dev/null); B0=${B0:-?}; T_START=$(sed -n 's/^t_start=//p' "$STATE" 2>/dev/null || date +%s)
  T_START=${T_START:-$(date +%s)}
  CREATED=1; STATUS="running (reattached)"; log "reattach $NAME: balance before ${B0}"
else
  st=$(session_state "$NAME")
  case $st in
    present) echo "session $NAME already exists; refusing (REATTACH=1 to resume it)" >&2; exit 2 ;;
    unknown) echo "colab sessions failed three times; not starting (logged in? network?)" >&2; exit 2 ;;
  esac
  B0=$(balance); log "start $NAME ($GPU): balance $B0"
  [ -n "$B0" ] || { echo "could not read balance (logged in? run: $C sessions)" >&2; exit 2; }
  printf 'balance_before=%s\nt_start=%s\ngpu=%s\n' "$B0" "$T_START" "$GPU" > "$STATE"
  if [ "${NOBUNDLE:-0}" != 1 ]; then sh "$CJ/bin/bundle.sh" || exit 1; fi
  [ -f "$BUNDLE" ] || { echo "no $BUNDLE" >&2; exit 2; }
fi

# Keep a Mac awake while this driver lives: a sleeping client stops polling, and Colab reclaims
# the session ~35-40 min later with the job unfinished.
command -v caffeinate >/dev/null 2>&1 && { caffeinate -ims -w $$ & }

finish() {
  trap - EXIT INT TERM HUP
  # Stop even a session the listing calls gone: `colab stop` never creates one (unlike ssh), and
  # the listing can be wrong (with an empty local store and failed auth the CLI prints "No active
  # sessions found on server." and exits 0; a session missing from the local store lists as [?]).
  if [ $CREATED = 1 ]; then
    for _i in 1 2 3; do
      log "stop: $(tmo 180 $C stop -s "$NAME" 2>&1 | grep -v -i update | tail -1)"
      st=$(session_state "$NAME"); [ "$st" = absent ] && break
      log "  session $NAME is $st after stop; trying again"; sleep 20
    done
    [ "$st" = absent ] || { log "STOP NOT CONFIRMED for $NAME: stop it by hand ($C stop -s $NAME)"; STATUS="$STATUS; STOP NOT CONFIRMED"; }
    # "absent" by name is not proof: if the CLI lost NAME from its local store, the session lists
    # as [?], `colab stop -s NAME` fails ("not found"), and it keeps billing. An unnamed session
    # that appeared during this run may be ours: do not call the stop confirmed.
    if [ "$st" = absent ] && list_sessions; then
      new_unnamed=""
      for e in $(printf '%s\n' "$SESSIONS_OUT" | unnamed_in); do
        case " $UNNAMED_START " in *" $e "*) ;; *) new_unnamed="$new_unnamed $e" ;; esac
      done
      if [ -n "$new_unnamed" ]; then
        log "STOP NOT CONFIRMED for $NAME: not listed by name, but unnamed session(s) appeared during this run:$new_unnamed"
        log "  if one is $NAME, stop it from the web UI (colab.research.google.com, Runtime > Manage sessions)"
        STATUS="$STATUS; STOP NOT CONFIRMED (unnamed:$new_unnamed)"
      fi
    fi
  fi
  log "sessions now: $(session_names | tr '\n' ' ')"
  others_seen
  # Colab reports one balance per account: while another project's session ran, "Spent" includes
  # its units too. Say so in the row rather than leave a wrong figure unmarked.
  [ -n "$OTHERS_SEEN" ] && STATUS="$STATUS; spent shared with:$OTHERS_SEEN"
  B1=$(balance); mins=$(( ($(date +%s) - T_START + 59) / 60 ))
  delta=$(awk -v a="$B0" -v b="$B1" 'BEGIN{ if (b=="" || a=="?") print "?"; else printf "%.2f", a-b }')
  log "balance $B0 -> ${B1:-?} (spent $delta; the figure can lag, the next run's 'before' settles it)"
  [ -f "$LEDGER" ] || printf '| When (local) | Session | Runtime | Wall | Before | After | Spent | Status | Purpose |\n|---|---|---|---|---:|---:|---:|---|---|\n' > "$LEDGER"
  printf '| %s | %s | %s | %s min | %s | %s | %s | %s | %s |\n' "$(date '+%Y-%m-%d %H:%M')" "$NAME" "$GPU" \
    "$mins" "$B0" "${B1:-?}" "$delta" "$STATUS" "$PURPOSE" >> "$LEDGER"
  rm -f "$STATE"
  log "end ($STATUS)"
}
trap finish EXIT
trap 'STATUS="interrupted"; exit 1' INT TERM HUP

if [ "$REATTACH" != 1 ]; then
  case $GPU in cpu|CPU) GPUFLAG="" ;; *) GPUFLAG="--gpu $GPU" ;; esac
  # From here on a session may exist whatever `new` printed: finish() stops it unless a good
  # listing shows it absent.
  CREATED=1
  log "new: $(tmo 300 $C new -s "$NAME" $GPUFLAG 2>&1 | grep -v -i update | tail -1)"
  st=$(session_state "$NAME")
  [ "$st" = present ] || { STATUS="session not created ($st)"; exit 1; }   # finish() still stops it
  probe=$(SSH 'nvidia-smi -L 2>/dev/null || echo NO_GPU; python3 -V; nproc' 2>&1)
  log "runtime: $(echo "$probe" | tr '\n' ' ')"
  case $GPU in cpu|CPU) ;; *) echo "$probe" | grep -q '^GPU ' || { STATUS="no GPU on runtime"; exit 1; } ;; esac
  log "copy"
  printf '%s\n' "$PROJECT" > "$WORK_DIR/PROJECT"
  SCP "$COPY_TIMEOUT" "$BUNDLE" "$CJ/lib/launch_common.py" "$WORK_DIR/PROJECT" "$LP" $EXTRA root@colab:/content/ || { STATUS="copy failed"; exit 1; }
  log "launch: $(SSH "cd /content && python3 /content/$LB" 2>&1 | tail -2 | tr '\n' ' ')"
  STATUS="running"
fi

mkdir -p "$OUT"; t0=$(date +%s)
while :; do
  sleep "$POLL_S"
  # never ssh to a session the server no longer has: `colab ssh` would re-create it (billing)
  case $(session_state "$NAME") in
    absent) log "session $NAME is gone from the server (reclaimed? did this machine sleep?)"; STATUS="session vanished"; GONE=1; break ;;
    unknown) log "colab sessions failed; skipping this poll (no ssh to a session that may be gone)"
             [ $(( $(date +%s) - t0 )) -gt $((CAP_MIN * 60)) ] && { log "cap of $CAP_MIN min reached"; STATUS="cap reached"; break; }
             continue ;;
  esac
  others_seen
  tail=$(SSH "f=\$(ls -t /content/$PROJECT/results/run_*.log 2>/dev/null | head -1); [ -n \"\$f\" ] && { echo \"[\$f]\"; tail -5 \"\$f\"; } || { echo 'no run log yet'; tail -3 /content/job.*.stderr 2>/dev/null; }" 2>&1)
  log "poll:"; echo "$tail" | sed 's/^/    /'
  if [ "$COPY_EACH_POLL" = 1 ]; then
    SCP 600 -r "root@colab:/content/$PROJECT/results/." "$OUT/" 2>/dev/null || log "  (copy-back failed this poll)"
  fi
  if echo "$tail" | grep -q "^EXIT="; then STATUS=$(echo "$tail" | grep "^EXIT=" | tail -1); break; fi
  [ $(( $(date +%s) - t0 )) -gt $((CAP_MIN * 60)) ] && { log "cap of $CAP_MIN min reached"; STATUS="cap reached"; break; }
done
[ "$GONE" = 1 ] && exit 1
log "collect"
SCP "$COPY_TIMEOUT" -r "root@colab:/content/$PROJECT/results/." "$OUT/" && log "  copied into $OUT" || log "  final copy back failed"
