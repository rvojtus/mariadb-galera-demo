#!/usr/bin/env bash
# TLS off vs on: connection setup, write throughput, full state transfer.
# All three nodes share one machine, so only the RELATIVE difference is meaningful.
source "$(dirname "$0")/lib.sh"
ROUNDS=${ROUNDS:-3}
CSV=$RESULTS/benchmark.csv
make_plain_cnf
echo "round,tls,metric,value" > "$CSV"

slap() { # tls-mode, mariadb-slap arguments...
  local mode=$1; shift
  local tls=(--skip-ssl)
  [[ $mode == on ]] && tls=(--ssl-ca=/certs/alice/ca.pem --ssl-cert=/certs/alice/client.pem --ssl-key=/certs/alice/client.key --ssl-verify-server-cert)
  lab exec -T client mariadb-slap --no-defaults --protocol=tcp -h galera1 -u bench "${tls[@]}" \
    --create-schema=bench --no-drop "$@" | awk '/Average number of seconds/ {print $(NF-1)}'
}

sst_seconds() { # time between "SST started" and "SST completed" in the joiner log
  lab logs galera3 2>&1 | python3 -I -c '
import re, sys, datetime as d
t = {k: d.datetime.strptime(v, "%Y%m%d %H:%M:%S.%f") for k, v in
     re.findall(r"SST (started|completed) on joiner \((\d{8} [\d:.]+)\)", sys.stdin.read())}
print(round((t["completed"] - t["started"]).total_seconds(), 2))'
}

run() { # round tls-mode
  local round=$1 mode=$2 secs
  lab_reset; lab_up
  root galera1 "CREATE USER bench@'%'; CREATE DATABASE bench; GRANT ALL ON bench.* TO bench@'%';
    CREATE TABLE bench.w (id BIGINT AUTO_INCREMENT PRIMARY KEY, v CHAR(200)) ENGINE=InnoDB;
    CREATE TABLE bench.bulk (id INT PRIMARY KEY, v VARCHAR(1024)) ENGINE=InnoDB"

  # 2000 queries, each on a new connection
  secs=$(slap $mode --concurrency=1 --number-of-queries=2000 --detach=1 --query="SELECT 1")
  echo "$round,$mode,connect_ms,$(awk "BEGIN {printf \"%.3f\", $secs / 2000 * 1000}")" >> "$CSV"

  # 20000 single-row transactions from 16 clients
  secs=$(slap $mode --concurrency=16 --number-of-queries=20000 --query="INSERT INTO w (v) VALUES (REPEAT('x',200))")
  echo "$round,$mode,writes_per_s,$(awk "BEGIN {printf \"%.0f\", 20000 / $secs}")" >> "$CSV"

  # ~1 GB of data, then wipe galera3 so that it needs a full state transfer
  for i in $(seq 0 19); do
    root galera1 "USE bench; INSERT INTO bulk SELECT seq, REPEAT(MD5(seq), 32) FROM seq_$((i*50000+1))_to_$(((i+1)*50000))"
  done
  local rows; rows=$(root galera1 "SELECT COUNT(*) FROM bench.bulk")
  [[ $rows == 1000000 ]] || { echo "bulk load incomplete: $rows rows"; exit 1; }
  lab rm -sf galera3 >/dev/null 2>&1; docker volume rm galera-lab_data-galera3 >/dev/null
  lab create galera3 >/dev/null 2>&1; lab start galera3 >/dev/null 2>&1
  wait_synced galera3 600 || { echo "SST failed"; exit 1; }
  echo "$round,$mode,sst_s,$(sst_seconds)" >> "$CSV"
  grep "^$round,$mode," "$CSV"
}

[[ -n $(docker compose ps -q) ]] && echo "note: stop the main cluster first for cleaner numbers"
for round in $(seq 1 "$ROUNDS"); do
  # alternate the order so that drift does not favour one variant
  if (( round % 2 )); then order="off on"; else order="on off"; fi
  for mode in $order; do
    if [[ $mode == off ]]; then export LAB_CNF=./experiments/results/galera-plain.cnf; else unset LAB_CNF; fi
    run "$round" "$mode"
  done
done
lab_reset

python3 -I - "$CSV" <<'PY' | tee "$RESULTS/benchmark.txt"
import csv, sys, statistics as s
rows = list(csv.DictReader(open(sys.argv[1])))
print(f"{'metric':<14}{'TLS off median (min-max)':<28}{'TLS on median (min-max)':<28}change")
for m in ("connect_ms", "writes_per_s", "sst_s"):
    v = {t: [float(r["value"]) for r in rows if r["metric"] == m and r["tls"] == t] for t in ("off", "on")}
    f = lambda x: f"{s.median(x):g} ({min(x):g}-{max(x):g})"
    print(f"{m:<14}{f(v['off']):<28}{f(v['on']):<28}{(s.median(v['on']) / s.median(v['off']) - 1) * 100:+.0f}%")
PY
