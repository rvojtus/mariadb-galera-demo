#!/usr/bin/env bash
# What actually happens when certificates expire in a running cluster?
source "$(dirname "$0")/lib.sh"
LIFE=150   # seconds until the short-lived certificates expire

errors() { lab logs --since "$1" "$2" 2>&1 | grep -iE 'expired|certificate|handshake|failed to open|\[ERROR\]' | cut -c1-200 | head -${3:-6}; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

scenario_node_certs() {
  echo "################ A: node (cluster-ca) certificates expire"
  lab_reset; lab_up
  pki "cluster_certs cluster-ca '+$LIFE seconds'"
  local expires=$((SECONDS + LIFE))
  for n in galera3 galera2 galera1; do lab restart $n >/dev/null 2>&1; wait_synced $n; done
  echo "before expiry: size=$(size galera1) | $(presented galera1 4567)"
  sleep $((expires - SECONDS + 20))

  echo "--- A1 running cluster, certificates now expired"
  echo "size=$(size galera1)"; status
  echo "write on galera1: $(try alice galera1 "INSERT INTO demo.messages (body) VALUES ('after expiry')")"
  echo "read on galera3:  $(try alice galera3 "SELECT COUNT(*) FROM demo.messages")"

  echo "--- A2 restart one node"
  local t; t=$(now)
  lab restart galera3 >/dev/null 2>&1
  if wait_synced galera3 90; then echo "galera3 rejoined"; else echo "galera3 did NOT rejoin in 90 s"; fi
  echo "size seen by galera1=$(size galera1)"; status
  errors "$t" galera3; errors "$t" galera1 3
  echo "write on galera1: $(try alice galera1 "INSERT INTO demo.messages (body) VALUES ('2 nodes left')")"

  echo "--- A3 stop and start the whole cluster"
  lab stop galera3 galera2 galera1 >/dev/null 2>&1
  t=$(now)
  lab start galera1 >/dev/null 2>&1; wait_synced galera1 60 && echo "galera1 bootstrapped"
  lab start galera2 >/dev/null 2>&1; wait_synced galera2 60 && echo "galera2 joined" || echo "galera2 did NOT join"
  status; errors "$t" galera2

  echo "--- A4 recovery: issue new certificates, start the failed nodes"
  pki "cluster_certs cluster-ca '+30 days'"
  lab restart galera1 >/dev/null 2>&1; wait_synced galera1 60
  for n in galera2 galera3; do lab start $n >/dev/null 2>&1; wait_synced $n 120; done
  echo "size=$(size galera1)"; status
}

scenario_sql_certs() {
  echo; echo "################ B: SQL (db-ca) server and client certificates expire"
  lab_reset; lab_up
  pki "server_certs db-ca '+$LIFE seconds'; client_certs db-ca '+$LIFE seconds'"
  local expires=$((SECONDS + LIFE))
  for n in galera1 galera2 galera3; do root $n "FLUSH SSL"; done
  echo "before expiry: $(try alice galera1 "SELECT 'connected'")"
  # one session opened now and used again after the certificates have expired
  alice galera1 "SELECT SLEEP($((LIFE + 30))); SELECT 'session still usable'" > "$RESULTS/session.tmp" 2>&1 &
  sleep $((expires - SECONDS + 20))

  echo "--- B1 after expiry"
  echo "new connection:   $(try alice galera1 "SELECT 1")"
  wait; echo "old session:      $(tr '\n' ' ' < "$RESULTS/session.tmp")"; rm "$RESULTS/session.tmp"
  echo "local root:       $(try root galera1 "SELECT 'ok'")"
  echo "root --skip-ssl:  $(try socket_root galera1 "SELECT 'ok'")"
  echo "cluster size=$(socket_root galera1 "SHOW STATUS LIKE 'wsrep_cluster_size'" | awk '{print $2}')"
  sleep 160   # longer than the healthcheck needs to give up
  echo "container health: $(status)"

  echo "--- B2 new server certificate only, reloaded with FLUSH SSL over the socket"
  pki "server_certs db-ca '+30 days'"
  for n in galera1 galera2 galera3; do socket_root $n "FLUSH SSL"; done
  echo "local root:          $(try root galera1 "SELECT 'ok'")"
  echo "expired client cert: $(try alice galera1 "SELECT 'connected'")"
  echo "--- B3 new client certificate too"
  pki "client_certs db-ca '+30 days'"
  echo "new connection:      $(try alice galera1 "SELECT 'connected'")"
}


[[ ${1:-AB} == *A* ]] && scenario_node_certs
[[ ${1:-AB} == *B* ]] && scenario_sql_certs
lab_reset
