#!/usr/bin/env bash
# Captures node-to-node traffic with TLS off and on and searches it for a marker.
source "$(dirname "$0")/lib.sh"
MARKER=TOPSECRET-4111-1111
make_plain_cnf

capture() { # label
  local label=$1
  lab_reset; lab_up
  root galera1 "CREATE TABLE demo.secrets (v TEXT) ENGINE=InnoDB"
  # rows written before the capture, so they can only travel inside the snapshot
  root galera1 "INSERT INTO demo.secrets VALUES ('$MARKER-snapshot')"
  lab rm -sf galera3 >/dev/null 2>&1
  docker volume rm galera-lab_data-galera3 >/dev/null

  # capture on the donor side: every node may be chosen as donor, so watch galera3
  lab create galera3 >/dev/null 2>&1
  lab start galera3 >/dev/null 2>&1
  docker rm -f galera-lab-sniffer >/dev/null 2>&1
  docker run -d --name galera-lab-sniffer --network container:galera-lab-galera3-1 \
    --cap-add NET_ADMIN --cap-add NET_RAW \
    -v "$PWD/experiments:/x" python:3.13-alpine \
    python -u /x/sniff.py "/x/results/$label.pcap" 90 >/dev/null
  wait_synced galera3 120 || { echo "galera3 did not sync"; exit 1; }
  root galera1 "INSERT INTO demo.secrets VALUES ('$MARKER-replicated')"
  sleep 3
  docker stop -t 1 galera-lab-sniffer >/dev/null; docker rm galera-lab-sniffer >/dev/null
  echo "== $label"
  python3 -I experiments/analyze.py "$RESULTS/$label.pcap" "$MARKER"
}

{
  LAB_CNF=./experiments/results/galera-plain.cnf capture tls-off
  capture tls-on
} | tee "$RESULTS/encryption.txt"
lab_reset
