#!/bin/sh
# ledger_row.sh SESSION GPU "STATUS" "PURPOSE" [BEFORE]: add a ledger row by hand, for a session
# whose driver never wrote one (driver killed, manual session). BEFORE defaults to the last row's
# "after"; AFTER is the current balance. Run from the project root after the session has stopped.
set -eu
[ -f colab-jobs.conf ] && . ./colab-jobs.conf
LEDGER=${LEDGER:-docs/colab-ledger.md}; C=${COLAB_CLI:-$HOME/.venv/bin/colab}
[ $# -ge 4 ] || { echo "usage: $0 SESSION GPU STATUS PURPOSE [BEFORE]" >&2; exit 2; }
before=${5:-$(grep '^| 20' "$LEDGER" | tail -1 | awk -F'|' '{gsub(/ /,"",$7); print $7}')}
after=$($C usage 2>/dev/null | sed -n 's/^Current balance: \([0-9.]*\).*/\1/p')
delta=$(awk -v a="$before" -v b="$after" 'BEGIN{ printf "%.2f", a-b }')
printf '| %s | %s | %s | ? | %s | %s | %s | %s | %s (row added by hand) |\n' "$(date '+%Y-%m-%d %H:%M')" "$1" "$2" \
  "$before" "$after" "$delta" "$3" "$4" >> "$LEDGER"
tail -1 "$LEDGER"
