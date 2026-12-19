#!/bin/sh
# bundle.sh: build WORK_DIR/PROJECT.zip, the code a job unpacks into /content/PROJECT, from the
# BUNDLE_PATHS listed in the project's colab-jobs.conf (missing paths are skipped), and stamp it
# with the commit it came from (BUILD; launch_common's `environment` copies it into every result
# set). Run from the project root.
set -e
[ -f colab-jobs.conf ] || { echo "run from the project root (no colab-jobs.conf here)" >&2; exit 2; }
. ./colab-jobs.conf
: "${PROJECT:?}" "${BUNDLE_PATHS:?}"; WORK_DIR=${WORK_DIR:-work}
PATHS=""
for p in $BUNDLE_PATHS; do [ -e "$p" ] && PATHS="$PATHS $p"; done
[ -n "$PATHS" ] || { echo "none of BUNDLE_PATHS exist: $BUNDLE_PATHS" >&2; exit 2; }
mkdir -p "$WORK_DIR"
rev=$(git rev-parse --short HEAD 2>/dev/null || echo "no-commit")
dirty=$(git status --porcelain -- $PATHS 2>/dev/null | grep -q . && echo " (uncommitted changes in the bundle)" || true)
printf 'commit %s%s\nbuilt %s\n' "$rev" "$dirty" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$WORK_DIR/BUILD"
Z=$WORK_DIR/$PROJECT.zip
rm -f "$Z"
zip -qr -X "$Z" $PATHS -x '*/__pycache__/*' '*.pyc'
(cd "$WORK_DIR" && zip -q -X "$PROJECT.zip" BUILD)
echo "bundle: $(tr '\n' ' ' < "$WORK_DIR/BUILD")| $(wc -c < "$Z" | tr -d ' ') bytes |$PATHS"
