#!/usr/bin/env bash
# Decides whether this node has to bootstrap a new cluster or join a running one.
set -euo pipefail

args=("$@")
grastate=/var/lib/mysql/grastate.dat

peer_up() { timeout 1 bash -c "</dev/tcp/$1/4567" 2>/dev/null; }

if [[ ${BOOTSTRAP:-0} == 1 ]] && ! peer_up galera2 && ! peer_up galera3; then
  # First ever start, or this node was the last one to shut down cleanly.
  if [[ ! -f $grastate ]] || grep -q '^safe_to_bootstrap: 1' "$grastate"; then
    args+=(--wsrep-new-cluster)
  fi
fi

exec docker-entrypoint.sh mariadbd "${args[@]}"
