#!/usr/bin/env bash
# Walks through the setup and checks that each security claim actually holds.
cd "$(dirname "$0")"
fail=0

in_client() { docker compose exec -T client "$@"; }
sql() { # user-certificate node statement
  in_client mariadb --defaults-extra-file=/certs/"$1"/my.cnf -h "$2" -e "$3"
}

check() { # title expected-pattern command...
  local title=$1 pattern=$2 out
  shift 2
  echo; echo "== $title"
  out=$("$@" 2>&1)
  echo "$out" | sed 's/^/   /'
  if grep -qE "$pattern" <<<"$out"; then
    echo "   PASS"
  else
    echo "   FAIL (expected to match: $pattern)"; fail=1
  fi
}

check "Cluster has 3 nodes" 'wsrep_cluster_size[[:space:]]+3' \
  sql alice galera1 "SHOW STATUS LIKE 'wsrep_cluster_size'"

check "alice logs in with a certificate only, over TLS" 'alice@%.*TLS_' \
  sql alice galera1 "SELECT CURRENT_USER() AS me, variable_value AS cipher FROM information_schema.session_status WHERE variable_name='Ssl_cipher'"

check "alice writes on galera1" 'hello from galera1' \
  sql alice galera1 "INSERT INTO demo.messages (body) VALUES ('hello from galera1'); SELECT * FROM demo.messages ORDER BY id DESC LIMIT 1"

check "bob reads the same row on galera3 (replicated)" 'hello from galera1' \
  sql bob galera3 "SELECT * FROM demo.messages ORDER BY id DESC LIMIT 1"

check "bob is read-only" 'ERROR 1142' \
  sql bob galera2 "INSERT INTO demo.messages (body) VALUES ('nope')"

check "No client certificate -> rejected" 'ERROR 1045' \
  in_client mariadb --no-defaults -h galera1 -u alice --ssl-ca=/certs/alice/ca.pem -e "SELECT 1"

check "bob's certificate cannot be used as alice" 'ERROR 1045' \
  in_client mariadb --defaults-extra-file=/certs/bob/my.cnf -h galera1 -u alice -e "SELECT 1"

check "Forged certificate (CN=alice, wrong CA) -> rejected" 'ERROR (1045|2013|2026)' \
  sql mallory galera1 "SELECT 1"

check "Unencrypted connection -> rejected" 'ERROR' \
  in_client mariadb --no-defaults -h galera1 -u alice --skip-ssl -e "SELECT 1"

check "root is not reachable over the network" 'ERROR 1698' \
  in_client mariadb --defaults-extra-file=/certs/alice/my.cnf -h galera1 -u root -e "SELECT 1"

# unix_socket: the server asks the kernel who is on the other end (SO_PEERCRED).
check "Inside the container, OS user root is database root" 'root@localhost' \
  docker compose exec -T -u root galera1 mariadb -uroot -e "SELECT CURRENT_USER()"

check "OS user mysql cannot claim to be database root" 'ERROR 1698' \
  docker compose exec -T -u mysql galera1 mariadb -uroot -e "SELECT 1"

check "OS user mysql gets only the backup account" 'mysql@localhost' \
  docker compose exec -T -u mysql galera1 mariadb -umysql -e "SELECT CURRENT_USER()"

check "OS user nobody cannot use the backup account" 'ERROR 1698' \
  docker compose exec -T -u nobody galera1 mariadb -umysql -e "SELECT 1"

check "A client certificate cannot join the cluster (port 4567)" 'alert unknown ca' \
  in_client sh -c 'sleep 2 | openssl s_client -connect galera1:4567 -cert /certs/alice/client.pem -key /certs/alice/client.key -quiet 2>&1 | grep -i alert'

check "No account has a usable password" 'password_accounts: 0$' \
  docker compose exec -T galera1 mariadb -uroot -E -e "SELECT COUNT(*) AS password_accounts FROM mysql.global_priv WHERE user NOT IN ('mariadb.sys') AND JSON_VALUE(priv,'\$.authentication_string') <> '' AND JSON_VALUE(priv,'\$.authentication_string') <> 'invalid'"

echo
[[ $fail == 0 ]] && echo "All checks passed." || echo "Some checks FAILED."
exit $fail
