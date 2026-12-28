# MariaDB Galera cluster with passwordless X.509 authentication

Three MariaDB 12.3.4 nodes in a Galera cluster. No password is defined anywhere:
clients authenticate with certificates, nodes authenticate each other with
certificates, and local administration uses the unix socket.

## Requirements

- Linux or macOS
- Docker running, with Docker Compose v2.24 or newer
- `python3` on the host, only for the encryption and benchmark experiments

Full report: [Slovenčina](docs/report.sk.md) · [Čeština](docs/report.cs.md) · [English](docs/report.en.md)

## Run

```bash
docker compose up -d --wait
```

```bash
./demo.sh
```

```bash
docker compose down -v
```

The last command removes the data and all certificates.

## Who authenticates how

| Connection | Credential | Trust anchor |
|---|---|---|
| App user (`alice`, `bob`) to node, TCP 3306 | client certificate | `db-ca` |
| Node to node: replication and IST, TCP 4567/4568 | mutual TLS | `cluster-ca` |
| Node to node: full state transfer (SST), TCP 4444 | mutual TLS | `cluster-ca` |
| SST tool (`mariabackup`) to local server | unix socket, OS user `mysql` | the kernel |
| `root`, healthcheck | unix socket, OS user `root` | the kernel |

`alice` can read and write the `demo` database, `bob` can only read it.

## Connect by hand

As `alice` to any node:

```bash
docker compose exec client mariadb --defaults-extra-file=/certs/alice/my.cnf -h galera2
```

As local `root` (admin):

```bash
docker compose exec galera1 mariadb
```

From the host (ports 33061, 33062, 33063 on 127.0.0.1), copy the certificates out first:

```bash
docker compose cp client:/certs/alice ./client-certs
```

```bash
mariadb -h 127.0.0.1 -P 33061 -u alice --ssl-ca=client-certs/ca.pem --ssl-cert=client-certs/client.pem --ssl-key=client-certs/client.key --ssl-verify-server-cert
```

## Points worth showing

**The account definition is the access rule.**

```sql
CREATE USER alice@'%' REQUIRE SUBJECT '/CN=alice' AND ISSUER '/CN=Demo DB CA';
```

The account has an empty password, so the `REQUIRE` clause is the only thing
protecting it. `ALTER USER alice@'%' REQUIRE NONE` would open it to anyone who
can reach the port.

**Why two CAs.** Galera admits any peer whose certificate chains to its CA; it
has no user list. With a single CA, any client certificate with a suitable key
usage could be used to join the cluster and receive all the data.

**`[sst]` needs the old option names.** `ssl-ca`, `ssl-cert` and `ssl-key` under
`[mariadbd]` override the same names under `[sst]`, so the state transfer would
use the SQL server certificate. `tca`, `tcert` and `tkey` take priority.

**Set `wsrep_sst_auth` explicitly.** Left empty, MariaDB 12.3.4 creates a temporary
SST user with a generated password. `"mysql:"` uses the socket account instead.

## Experiments

Each runs in a separate compose project (`galera-lab`), so the main demo's data
and certificates are not touched. Output is saved in `experiments/results/`.
Stop the main cluster first (`docker compose stop`).

| Script | Shows | Takes about |
|---|---|---|
| `experiments/encryption.sh` | marker readable in captured traffic with TLS off, not with TLS on | 4 min |
| `experiments/expiry.sh` | what breaks when node or SQL certificates expire | 15 min |
| `experiments/rotation.sh` | leaf and CA rotation while a client keeps writing | 6 min |
| `experiments/benchmark.sh` | TLS off vs on: connections, writes, state transfer | 25 min |

The captures are pcap files that open in Wireshark.

## Operating it: two traps

**Expired SQL certificate.** Local `root` fails too, because the client uses TLS
on the socket as well. Use `mariadb --skip-ssl` to get in, then reload:

```bash
docker compose exec galera1 mariadb --skip-ssl -e "FLUSH SSL"
```

**Removing a CA.** `FLUSH SSL` reloads certificates for SQL and Galera and adds
new CAs, but Galera keeps trusting a removed CA until the node restarts.

## Files

| Path | Purpose |
|---|---|
| `docker-compose.yml` | certificate job, three nodes, client container |
| `config/galera.cnf` | TLS, Galera and SST settings shared by all nodes |
| `scripts/gen-certs.sh` | creates the CAs and certificates on first start |
| `scripts/start-node.sh` | decides whether `galera1` bootstraps or joins |
| `initdb/01-auth.sql` | accounts, grants and the demo table |
| `demo.sh` | positive checks and attacks that must fail |
| `experiments/` | encryption, expiry, rotation and performance experiments |

## Limits of this demo

- The CA private keys sit in a Docker volume on the same host. In real use keep
  them offline or in a secrets manager.
- There is no certificate revocation or automatic rotation. Certificates last
  825 days; `experiments/rotation.sh` shows the manual procedure.
- `socat`, which carries the SST, does not check revocation lists.
- After a crash of all nodes (not a clean stop), Galera may refuse to bootstrap
  on its own. Recover the most advanced node by hand, or `down -v` to start over.
