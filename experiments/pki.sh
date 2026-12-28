# Certificate helpers. Runs INSIDE the certs container, which holds the CA keys.
set -euo pipefail
umask 077
CA=/out/ca

new_ca() { # file-name CN
  openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=$2" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$CA/$1.key" -out "$CA/$1.pem" 2>/dev/null
}

# issue CA OUT_PREFIX CN EKU SAN_OR_DASH VALIDITY   (validity as for `date -d`)
# Writes new files next to the old ones and renames, so readers never see half a file.
issue() {
  local ca=$1 out=$2 cn=$3 eku=$4 san=$5 valid=$6 tmp
  tmp=$(mktemp -d)
  : > "$tmp/index"
  cat > "$tmp/ca.cnf" <<CNF
[ca]
default_ca = lab
[lab]
database = $tmp/index
new_certs_dir = $tmp
default_md = sha256
policy = any
rand_serial = yes
unique_subject = no
[any]
commonName = supplied
[ext]
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = $eku
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
CNF
  [[ $san != - ]] && echo "subjectAltName = $san" >> "$tmp/ca.cnf"
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$cn" -keyout "$tmp/key" -out "$tmp/csr" 2>/dev/null
  openssl ca -batch -notext -config "$tmp/ca.cnf" -extensions ext \
    -cert "$CA/$ca.pem" -keyfile "$CA/$ca.key" \
    -startdate "$(date -u -d '-1 minute' +%Y%m%d%H%M%SZ)" \
    -enddate "$(date -u -d "$valid" +%Y%m%d%H%M%SZ)" \
    -in "$tmp/csr" -out "$tmp/pem" 2>/dev/null
  install -m 600 "$tmp/key" "$out.key.new"; install -m 600 "$tmp/pem" "$out.pem.new"
  mv "$out.key.new" "$out.key"; mv "$out.pem.new" "$out.pem"
  rm -rf "$tmp"
}

cluster_certs() { # CA VALIDITY
  local n
  for n in galera1 galera2 galera3; do
    issue "$1" "/out/$n/cluster" "$n" serverAuth,clientAuth "DNS:$n" "$2"
    chown mysql:mysql /out/$n/cluster.*
  done
}

server_certs() { # CA VALIDITY
  local n
  for n in galera1 galera2 galera3; do
    issue "$1" "/out/$n/server" "$n" serverAuth "DNS:$n,DNS:localhost,IP:127.0.0.1" "$2"
    chown mysql:mysql /out/$n/server.*
  done
}

client_certs() { # CA VALIDITY
  local u
  for u in alice bob; do
    issue "$1" "/out/client/$u/client" "$u" clientAuth - "$2"
  done
}

# trust FILE CA... : replace the trust bundle FILE on every node.
trust() {
  local file=$1 n; shift
  for n in galera1 galera2 galera3; do
    (cd $CA && cat "${@/%/.pem}") > "/out/$n/$file.new"
    chown mysql:mysql "/out/$n/$file.new"; mv "/out/$n/$file.new" "/out/$n/$file"
  done
}

client_trust() { # CA...
  local u
  for u in alice bob; do (cd $CA && cat "${@/%/.pem}") > "/out/client/$u/ca.pem"; done
}
