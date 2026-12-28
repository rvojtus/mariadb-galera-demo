#!/usr/bin/env bash
# Two separate trust domains:
#   db-ca      -> SQL connections (server certs + client certs)
#   cluster-ca -> node-to-node traffic (Galera replication, IST, SST)
# A client certificate therefore cannot be used to join the cluster.
set -euo pipefail
umask 077

OUT=/out
CA=$OUT/ca
DAYS=825

if [[ -f $CA/.done ]]; then
  echo "certificates already exist, nothing to do"
  exit 0
fi

make_ca() { # file-name CN
  openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=$2" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$CA/$1.key" -out "$CA/$1.pem" 2>/dev/null
}

issue() { # ca-name out-prefix CN extendedKeyUsage [subjectAltName]
  local ext="basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=$4"
  [[ -n ${5:-} ]] && ext+=$'\n'"subjectAltName=$5"
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$3" \
    -keyout "$2.key" -out "$2.csr" 2>/dev/null
  openssl x509 -req -in "$2.csr" -CA "$CA/$1.pem" -CAkey "$CA/$1.key" \
    -CAcreateserial -days "$DAYS" -extfile <(echo "$ext") -out "$2.pem" 2>/dev/null
  rm "$2.csr"
}

make_ca db-ca      "Demo DB CA"
make_ca cluster-ca "Demo Cluster CA"
make_ca rogue-ca   "Demo DB CA"   # same name, different key: used for the attack demo

for node in galera1 galera2 galera3; do
  dir=$OUT/$node
  cp "$CA/db-ca.pem" "$CA/cluster-ca.pem" "$dir/"
  issue db-ca      "$dir/server"  "$node" serverAuth "DNS:$node,DNS:localhost,IP:127.0.0.1"
  issue cluster-ca "$dir/cluster" "$node" serverAuth,clientAuth "DNS:$node"
  chown -R mysql:mysql "$dir"
done

client() { # signing-ca directory CN
  local dir=$OUT/client/$2
  mkdir -p "$dir"
  cp "$CA/db-ca.pem" "$dir/ca.pem"
  issue "$1" "$dir/client" "$3" clientAuth
  cat > "$dir/my.cnf" <<CNF
[client]
user=$3
protocol=tcp
ssl-ca=/certs/$2/ca.pem
ssl-cert=/certs/$2/client.pem
ssl-key=/certs/$2/client.key
ssl-verify-server-cert
CNF
}

client db-ca    alice   alice
client db-ca    bob     bob
client rogue-ca mallory alice   # claims to be alice, signed by the wrong CA

touch "$CA/.done"
echo "certificates generated"
