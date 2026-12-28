#!/usr/bin/env bash
# Replaces certificates and both CAs while a client keeps writing.
# FLUSH SSL reloads SQL *and* Galera TLS. For Galera it picks up new certificates
# and ADDS new CAs, but a removed CA stays trusted until the node restarts.
source "$(dirname "$0")/lib.sh"
NODES="galera1 galera2 galera3"

reload() { for n in $NODES; do socket_root $n "FLUSH SSL"; sleep 2; done; }
old_node_cert() { # is a certificate of the OLD cluster CA still accepted on port 4567?
  local r; r=$(lab exec -T client sh -c 'sleep 2 | openssl s_client -connect galera1:4567 -cert /certs/old-node.pem -key /certs/old-node.key -quiet 2>&1 | grep -aoiE "alert [a-z ]+" | head -1')
  echo "${r:-accepted}"
}
users() { socket_root galera1 "ALTER USER alice@'%' REQUIRE $1; ALTER USER bob@'%' REQUIRE ${1//alice/bob}"; }
state() { echo "   cluster size=$(size galera1) | writes so far: $(lab exec -T client sh -c 'echo "ok=$(wc -l </tmp/ok) failed=$(cat /tmp/fail 2>/dev/null | wc -l)"')"; }

lab_reset; lab_up
# copies of the original certificates, to prove later that they stop working
pki "cp -r /out/client/alice /out/client/alice-old; cp /out/galera1/cluster.pem /out/client/old-node.pem; cp /out/galera1/cluster.key /out/client/old-node.key"

lab exec -T -d client sh -c 'rm -f /tmp/stop /tmp/ok /tmp/fail; while [ ! -f /tmp/stop ]; do
  done=0
  for h in galera1 galera2 galera3; do
    mariadb --defaults-extra-file=/certs/alice/my.cnf --connect-timeout=3 -h $h \
      -e "INSERT INTO demo.messages (body) VALUES (\"rotation\")" 2>>/tmp/errors && { done=1; break; }
  done
  if [ $done = 1 ]; then echo >>/tmp/ok; else echo >>/tmp/fail; fi
  sleep 0.2
done'
sleep 3

echo "== R1 new node certificates (same CA), FLUSH SSL"
echo "   before: $(presented galera2 4567)"
pki "cluster_certs cluster-ca '+60 days'"; reload
echo "   after:  $(presented galera2 4567)"; state

echo "== R2 new SQL server certificates (same CA), FLUSH SSL"
echo "   before: $(presented galera2 3306)"
pki "server_certs db-ca '+60 days'"; reload
echo "   after:  $(presented galera2 3306)"; state

echo "== R3 replace the cluster CA: trust both, reissue, trust new only"
pki "new_ca cluster-ca-g2 'Demo Cluster CA G2'; trust cluster-ca.pem cluster-ca cluster-ca-g2"; reload; state
pki "cluster_certs cluster-ca-g2 '+825 days'"; reload; state
pki "trust cluster-ca.pem cluster-ca-g2"; reload
echo "   now:    $(presented galera2 4567)"; state

echo "== R4 replace the DB CA: clients first, then servers, then client certificates"
pki "new_ca db-ca-g2 'Demo DB CA G2'; client_trust db-ca db-ca-g2"
users "SUBJECT '/CN=alice'"                  # ISSUER can name only one CA
pki "trust db-ca.pem db-ca db-ca-g2"; reload; state
pki "server_certs db-ca-g2 '+825 days'"; reload; state
pki "client_certs db-ca-g2 '+825 days'"; state
users "SUBJECT '/CN=alice' AND ISSUER '/CN=Demo DB CA G2'"
pki "trust db-ca.pem db-ca-g2; client_trust db-ca-g2"; reload
echo "   now:    $(presented galera2 3306)"; state

echo "== Old certificates"
echo "   old client certificate on 3306: $(try lab exec -T client mariadb --no-defaults -h galera1 -u alice --ssl-ca=/certs/alice/ca.pem --ssl-cert=/certs/alice-old/client.pem --ssl-key=/certs/alice-old/client.key -e "SELECT 1")"
echo "   old node certificate on 4567, after FLUSH SSL only: $(old_node_cert)"
echo "== R5 rolling restart to drop the old cluster CA"
for n in galera3 galera2 galera1; do lab restart $n >/dev/null 2>&1; wait_synced $n 120 && echo "   $n rejoined" || echo "   $n FAILED"; done
echo "   old node certificate on 4567, after restart: $(old_node_cert)"

lab exec -T client sh -c 'touch /tmp/stop; sleep 3; echo "writer: ok=$(wc -l </tmp/ok) failed=$(cat /tmp/fail 2>/dev/null | wc -l)"; sort /tmp/errors 2>/dev/null | cut -c1-150 | uniq -c | head -5'

echo "== Full state transfer with the new certificates"
lab rm -sf galera3 >/dev/null 2>&1; docker volume rm galera-lab_data-galera3 >/dev/null
lab create galera3 >/dev/null 2>&1; lab start galera3 >/dev/null 2>&1
wait_synced galera3 120 && echo "   SST to galera3 succeeded" || echo "   SST to galera3 FAILED"
echo "   cluster size=$(size galera1)"
lab_reset
