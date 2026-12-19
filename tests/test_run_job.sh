#!/bin/sh
# Driver checks with no VM: bin/run_job.sh against stub `colab`, `ssh` and `scp` on PATH, in a
# throwaway project. Covers the normal path and the two ways a flaky `colab sessions` used to leak
# a billing session: failing right after `colab new` (the driver gave up without stopping it) and
# failing during a poll (the driver called the live session "vanished" and skipped the stop); and
# hung calls, including an ssh whose child keeps the output pipe open.
set -u
CJ=$(cd "$(dirname "$0")/.." && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/proj/jobs" "$T/proj/pkg"
cat > "$T/bin/colab" <<SH
#!/bin/sh
S=$T/sessions; F=$T/fail_sessions; touch \$S
case \$1 in
  sessions) [ -f $T/hang_sessions ] && { rm -f $T/hang_sessions; sleep 300; }
            n=\$(cat \$F 2>/dev/null || echo 0)
            if [ "\$n" -gt 0 ]; then echo \$((n - 1)) > \$F; echo "HTTP 503" >&2; exit 1; fi
            cat \$S ;;
  usage) echo "Current balance: 100.00" ;;
  new) if [ -f $T/orphan_on_new ]; then echo "[?] orphan-\$3 | Hardware: T4" >> \$S   # CLI lost it from its local store
       else echo "[\$3] stub-id | Hardware: T4" >> \$S; fi
       [ -f $T/fail_after_new ] && echo 3 > \$F; echo created ;;
  stop) grep -q "^\[\$3\]" \$S || { echo "[colab] Session '\$3' not found."; exit 1; }
        grep -v "^\[\$3\]" \$S > \$S.n; mv \$S.n \$S; echo stopped ;;
  *) exit 0 ;;
esac
SH
cat > "$T/bin/ssh" <<SH
#!/bin/sh
for a; do last=\$a; done
case \$last in
  *nvidia-smi*) echo "GPU 0: Tesla T4"; echo "Python 3.13"; echo 2 ;;
  *python3\ /content/*) [ -f $T/fail_after_launch ] && echo 3 > $T/fail_sessions; echo "launched x"; echo __OK__ ;;
  *run_\*.log*) if [ -f $T/hang_poll ]; then rm -f $T/hang_poll; sleep 300 & sleep 300; fi   # ssh hung, plus a child holding the pipe
             echo "[/content/p/results/run_x.log]"; echo "EXIT=0" ;;
esac
SH
printf '#!/bin/sh\nexit 0\n' > "$T/bin/scp"
chmod +x "$T/bin/colab" "$T/bin/ssh" "$T/bin/scp"
echo 'x = 1' > "$T/proj/pkg/m.py"; echo 'print(1)' > "$T/proj/jobs/launch_x.py"
printf 'PROJECT=p\nBUNDLE_PATHS="pkg"\nSESSION_PREFIX=t-\n' > "$T/proj/colab-jobs.conf"
printf '[other-project] id | Hardware: CPU\n[?] foreign-endpoint | Hardware: CPU\n' > "$T/sessions"   # [?]: another machine's

drive() {  # drive NAME: one driver run; prints the ledger's last row
  (cd "$T/proj" && PATH="$T/bin:$PATH" COLAB_CLI="$T/bin/colab" POLL_S=1 SESSIONS_RETRY_S=0 CLI_TIMEOUT=3 SSH_TIMEOUT=3 \
     sh "$CJ/bin/run_job.sh" "$1" T4 launch_x.py out "stub $1" > "$T/$1.log" 2>&1)
  tail -1 "$T/proj/docs/colab-ledger.md"
}
fail=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi; }
alive() { grep -q "^\[$1\]" "$T/sessions"; }

row=$(drive t-a)
check "normal run ends EXIT=0" 'echo "$row" | grep -q "EXIT=0"'
check "normal run stops its session" '! alive t-a'
check "other project's session left alone" 'alive other-project'
check "shared balance marked" 'echo "$row" | grep -q "spent shared with: other-project"'
check "an unnamed session present from the start does not block the stop confirmation" '! echo "$row" | grep -q "NOT CONFIRMED"'

touch "$T/fail_after_new"; row=$(drive t-b); rm -f "$T/fail_after_new" "$T/fail_sessions"
check "sessions failing after new: still stopped" '! alive t-b'
check "sessions failing after new: row says unknown" 'echo "$row" | grep -q "session not created (unknown)"'

touch "$T/fail_after_launch"; row=$(drive t-c); rm -f "$T/fail_after_launch" "$T/fail_sessions"
check "sessions failing in a poll: not called vanished" '! grep -q vanished "$T/t-c.log" && grep -q "skipping this poll" "$T/t-c.log"'
check "sessions failing in a poll: job collected, session stopped" 'echo "$row" | grep -q "EXIT=0" && ! alive t-c'

t0=$(date +%s); touch "$T/hang_sessions" "$T/hang_poll"; row=$(drive t-d)
check "hung sessions call and hung poll (ssh plus a child on the pipe): killed, run completes" \
  'echo "$row" | grep -q "EXIT=0" && ! alive t-d && [ $(( $(date +%s) - t0 )) -lt 60 ]'

touch "$T/orphan_on_new"; row=$(drive t-e); rm -f "$T/orphan_on_new"
check "own session listed only as [?]: stop not reported as confirmed" \
  'echo "$row" | grep -q "STOP NOT CONFIRMED (unnamed: orphan-t-e)" && grep -q "^\[?\] orphan-t-e" "$T/sessions"'

(cd "$T/proj" && PATH="$T/bin:$PATH" COLAB_CLI="$T/bin/colab" sh "$CJ/bin/run_job.sh" other-project T4 launch_x.py out x > "$T/d.log" 2>&1)
check "refuses a name without the prefix" 'grep -q "must start with" "$T/d.log" && alive other-project'
[ $fail = 0 ] || { echo "--- logs in $T kept? no; rerun with sh -x to see"; for f in "$T"/t-*.log; do echo "== $f"; cat "$f"; done; exit 1; }
