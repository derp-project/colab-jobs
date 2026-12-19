#!/bin/sh
# cssh.sh SESSION [COMMAND...]: run a command on a Colab session over ssh, or open a shell, through
# the Colab CLI's ProxyCommand bridge (`colab ssh --proxy-mode`, CLI 0.7.4+; 0.8.1+ recommended).
# The session must exist: `colab ssh` re-creates a missing one, which bills. Uses the dedicated key
# ~/.ssh/colab_ed25519 unless COLAB_SSH_KEY says otherwise; the CLI sends its public half to the
# runtime. The remote user is root, the shell starts in /root, uploads go to /content. The
# keepalive options end a call whose connection died instead of leaving it hanging.
S=$1; shift
K=${COLAB_SSH_KEY:-$HOME/.ssh/colab_ed25519}
C=${COLAB_CLI:-$HOME/.venv/bin/colab}
exec ssh -i "$K" -o "ProxyCommand=$C ssh --proxy-mode -s $S -i $K" \
  -o ConnectTimeout=60 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR root@colab "$@"
