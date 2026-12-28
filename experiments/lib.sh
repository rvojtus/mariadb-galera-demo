# Shared helpers. Experiments run in their own compose project ("galera-lab"),
# so they never touch the data or certificates of the main demo.
cd "$(dirname "${BASH_SOURCE[0]}")/.."
RESULTS=experiments/results
mkdir -p "$RESULTS"

lab() { docker compose -p galera-lab -f docker-compose.yml -f experiments/compose.lab.yml "$@"; }
root() { local node=$1; shift; lab exec -T "$node" mariadb -uroot -N -e "$*"; }
alice() { local node=$1; shift; lab exec -T client mariadb --defaults-extra-file=/certs/alice/my.cnf --connect-timeout=5 -h "$node" -N -e "$*"; }
size() { root "$1" "SHOW STATUS LIKE 'wsrep_cluster_size'" 2>/dev/null | awk '{print $2}'; }

# Wait until a node reports Synced; returns 1 after $2 seconds.
wait_synced() {
  local node=$1 limit=${2:-120} start=$SECONDS
  until root "$node" "SHOW STATUS LIKE 'wsrep_local_state_comment'" 2>/dev/null | grep -q Synced; do
    (( SECONDS - start >= limit )) && return 1
    sleep 1
  done
}

lab_reset() { lab down -v --remove-orphans >/dev/null 2>&1; }
lab_up() { lab up -d --wait >/dev/null 2>&1 || { echo "lab cluster failed to start"; lab logs --tail 30; exit 1; }; }

# The same configuration with every TLS layer switched off, for comparisons.
make_plain_cnf() {
  sed -e '/^ssl_/d' -e '/^tls_version/d' \
      -e 's/^require_secure_transport.*/require_secure_transport  = OFF/' \
      -e 's/^wsrep_provider_options.*/wsrep_provider_options    = "socket.ssl=no"/' \
      -e '/^\[sst\]/,$d' config/galera.cnf > experiments/results/galera-plain.cnf
  printf '[sst]\nencrypt = 0\nssl-mode = DISABLED\n' >> experiments/results/galera-plain.cnf
}

# Run a certificate operation from experiments/pki.sh.
pki() { lab run --rm --no-deps -T --entrypoint bash certs -c "source /experiments/pki.sh; $*" >/dev/null; }

# Serial and expiry date of the certificate a node presents on a port.
presented() { # node port
  local extra=""; [[ $2 == 3306 ]] && extra="-starttls mysql"
  lab exec -T client sh -c "openssl s_client $extra -connect $1:$2 </dev/null 2>/dev/null | openssl x509 -noout -serial -enddate -issuer" | tr '\n' ' '
}

status() { lab ps -a --format '{{.Service}}={{.State}}/{{.Health}}' | grep galera | tr '\n' ' '; echo; }
try() { local out; if out=$("$@" 2>&1); then echo "OK ${out//$'\n'/ }"; else echo "FAILED: $(grep -m1 -oE 'ERROR.*' <<<"$out")"; fi; }

# Local admin without TLS (the unix socket never leaves the container). Still
# works when the server certificate has expired.
socket_root() { local node=$1; shift; lab exec -T "$node" mariadb --skip-ssl -uroot -N -e "$*"; }
