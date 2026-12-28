[Slovenčina](report.sk.md) · [Čeština](report.cs.md) · **English**

# Passwordless mTLS replication in MariaDB Galera Cluster

Rastislav Vojtuš · 27 December 2026

## Introduction

Passwords in configuration files and unencrypted traffic between nodes can both be removed from MariaDB Galera Cluster without changing the application or the database. This work shows it on a three-node MariaDB 12.3.4 cluster in Docker Compose.

The solution combines two mechanisms:

- local authentication over a Unix socket, where the operating system kernel confirms the identity of the process (`SO_PEERCRED`),
- mutual authentication with X.509 certificates (mTLS) for both replication and the transfer of whole database snapshots (SST).

It also assesses the operational cost: certificate lifecycle management, performance overhead and the risk of an outage when certificates expire.

## Architecture

The cluster has three nodes and two separate certificate authorities: `db-ca` for SQL connections and `cluster-ca` for traffic between nodes.

| Connection | Port | Identity check | Trusted CA |
| --- | --- | --- | --- |
| Application → node | TCP 3306 | client certificate | `db-ca` |
| Replication (write-set) | TCP 4567 | mTLS | `cluster-ca` |
| Incremental state transfer (IST) | TCP 4568 | mTLS | `cluster-ca` |
| Full state transfer (SST) | TCP 4444 | mTLS | `cluster-ca` |
| SST tool → local server | Unix socket | OS user identity | OS kernel |
| Administration (`root`), healthcheck | Unix socket | OS user identity | OS kernel |

Two authorities are necessary because Galera has no list of permitted nodes. It accepts anyone whose certificate chains to a trusted CA. A test confirmed that a client certificate signed by `db-ca` is rejected on port 4567 with `unknown ca`.

## Local authentication over a Unix socket

For a Unix socket connection the server asks for no password. It asks the kernel which operating system user is at the other end (`SO_PEERCRED`). The client cannot forge this. In MariaDB the `unix_socket` plugin does it.

```sql
ALTER USER root@localhost IDENTIFIED VIA unix_socket;
CREATE USER mysql@localhost IDENTIFIED VIA unix_socket;
GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR, REPLICA MONITOR ON *.* TO mysql@localhost;
```

| OS user in the container | Logs in as | Result |
| --- | --- | --- |
| `root` | `root` | allowed |
| `mysql` | `root` | ERROR 1698, denied |
| `mysql` | `mysql` | allowed, backup privileges only |
| `nobody` | `mysql` | ERROR 1698, denied |

The `mariabackup` tool uses the `mysql@localhost` account during SST, so there is no password for it that could be stored or stolen. The consequence: whoever gains the OS `root` account in the container has full access to the database.

## mTLS for replication, IST and SST

Replication and IST are encrypted through Galera options. SST has its own configuration in the `[sst]` section.

```ini
[mariadbd]
wsrep_provider_options = "socket.ssl=yes;socket.ssl_ca=/certs/cluster-ca.pem;socket.ssl_cert=/certs/cluster.pem;socket.ssl_key=/certs/cluster.key"
wsrep_sst_method       = mariabackup
wsrep_sst_auth         = "mysql:"

[sst]
encrypt  = 3
ssl-mode = VERIFY_IDENTITY
tca      = /certs/cluster-ca.pem
tcert    = /certs/cluster.pem
tkey     = /certs/cluster.key
```

Testing revealed two traps (confirmed on 11.8.10 and 12.3.4):

- The `ssl-ca`, `ssl-cert` and `ssl-key` options from `[mariadbd]` override the options of the same name in `[sst]`. SST then uses the SQL server certificate and fails. The older names `tca`, `tcert` and `tkey` solve this.
- If `wsrep_sst_auth` is left empty, the server creates a temporary user with a password for SST. The value `"mysql:"` uses the account bound to the Unix socket instead.

## Proof of encryption on the wire

Without TLS, the inserted test string is readable in replication, IST and SST. With TLS, it does not appear in the captured traffic even once.

| Channel | Without TLS: matches | With TLS: matches |
| --- | --- | --- |
| Replication (4567) | 2 | 0 |
| SST (4444) | 1 | 0 |
| IST (4568) | 2 | 0 |

Method: the string `TOPSECRET-4111-1111` is inserted into a table, node `galera3` is wiped and joined again, and then a second row is inserted. The node's network traffic is captured into a pcap file (which opens in Wireshark) and searched one TCP stream at a time. Script: `experiments/encryption.sh`.

## Certificate lifecycle

Expiry does not stop the cluster immediately. It shows only at the next new connection, which is often during a restart or an outage, when the cluster is most vulnerable.

### Expiry of node certificates (`cluster-ca`)

| Situation after expiry | Observed behaviour |
| --- | --- |
| Running cluster | 3 nodes stayed connected, writes and reads worked, healthcheck reported `healthy` |
| Restart of one node | the node did not rejoin (`certificate has expired`), the cluster continued with 2 nodes |
| Stop and start of the cluster | only the first node started, the other two did not join |
| After new certificates were issued | the cluster returned to 3 nodes |

### Expiry of SQL certificates (`db-ca`)

- New connections failed with `certificate has expired`. A session that was already open kept working.
- Local `root` over the Unix socket failed too, because the client uses TLS there as well and verifies the certificate. The `--skip-ssl` switch gets around it.
- The healthcheck marked all nodes `unhealthy`, although the cluster still had 3 nodes.
- After the server certificate was renewed and `FLUSH SSL` was run, a new client certificate was still needed.

### Rotation without downtime

The `FLUSH SSL` command loads new certificates for both SQL and Galera without a restart. During the whole rotation, including replacement of both CAs, 340 writes were made and none failed (during a restart the client switched to another node).

1. Nodes (and clients) start trusting both the old and the new CA.
2. The new CA issues new certificates and they are loaded.
3. The old CA is removed from the trust list.
4. Nodes are restarted one at a time.

> ⚠️ `FLUSH SSL` adds a new CA to Galera but does not remove a deleted one. A node certificate from the old CA was accepted on port 4567 until the node was restarted. If a CA is compromised, `FLUSH SSL` alone is therefore not enough.

Replacing `db-ca` has another complication: `REQUIRE ISSUER` allows only one authority. During the transition the restriction has to be narrowed to `SUBJECT` temporarily, and the new issuer added afterwards.

Scripts: `experiments/expiry.sh`, `experiments/rotation.sh`.

## Performance overhead

Only opening a new SQL connection became noticeably more expensive: from 0.40 ms to 3.91 ms. Write throughput and SST changed by a few percent.

| Measurement (median of 3 runs, range in brackets) | Without TLS | With TLS | Difference |
| --- | --- | --- | --- |
| New connection, ms | 0.401 (0.396–0.404) | 3.908 (3.893–3.970) | +875% |
| Writes per second, 16 clients | 3466 (3422–3845) | 3369 (3344–3412) | −3% |
| SST of about 1 GB of data, s | 14.75 (14.68–14.92) | 15.36 (15.10–15.59) | +4% |

The difference in writes is smaller than the spread between runs without TLS, so it should not be overstated. Applications should keep connections open (connection pool) so that they do not pay for the TLS handshake on every query.

Measurement conditions: all three nodes ran on one computer in Docker Desktop (8 CPUs). The numbers therefore describe the relative difference, not production performance. Network latency between nodes was not measured. Script: `experiments/benchmark.sh`.

## Comparison with passwords

This approach is not better in every respect. It removes shared and guessable secrets, but adds certificate management.

| Aspect | Passwords | Certificates and Unix socket |
| --- | --- | --- |
| Secret on disk | a password in plaintext in the configuration or an environment variable | the private key is still a file, so file permissions matter just as much |
| Network transfer | depends on the authentication plugin, TLS provides the protection | the private key is never sent |
| Guessing and reuse | a weak or shared password can be guessed or abused elsewhere | guessing a key is practically impossible |
| Validity | unlimited unless a policy sets a limit | limited, but expiry can cause an outage |
| Revoking access | change the password or drop the account | a SQL account can be dropped, nodes need a CA change or certificate revocation lists |
| Operating effort | low | PKI, expiry monitoring and rotation |

Between nodes, passwords are not an equivalent alternative. Galera replication has no password login, so nodes are authenticated only by certificates. A password was traditionally used for SST, written in `wsrep_sst_auth`.

A stolen private key serves an attacker as well as a stolen password until the certificate expires or is blocked. The Unix socket gives the clearest gain, for the local administrator and backups, where there is no secret to steal.

Expiry and the Unix socket were verified by the tests in this work. The statements about password guessing, network transfer and certificate revocation lists come from general knowledge and were not tested.

## Operational trade-offs and conclusion

Passwordless mTLS removes both weaknesses described in the introduction at a small overhead. The price is that cluster availability now depends on certificate management.

| Benefit | Cost or risk | Mitigation |
| --- | --- | --- |
| No passwords in configuration | private keys are still files on disk | strict permissions, a separate volume for each node |
| Encrypted traffic between nodes | expiry prevents nodes from rejoining | monitor expiry dates and rotate in advance |
| Nodes authenticate with certificates | anyone with a certificate from `cluster-ca` can join | a separate CA for nodes only, protect its key |
| Local administration without a password | OS `root` means full access to the database | restrict access to the container and the host |
| Small impact on writes and SST | a new connection costs about 3.5 ms more | connection pooling |

The healthcheck did not detect the expiry of node certificates, so expiry has to be monitored separately. An example check that fails 30 days in advance:

```bash
openssl x509 -checkend 2592000 -noout -in /certs/cluster.pem
```

Limitations of this work:

- The CA private keys are in a Docker volume on the same computer. In production they belong in a separate PKI or a secrets vault.
- Certificate revocation (CRL, OCSP) was not tested. The `socat` tool, which carries SST, does not check CRLs.
- Rotation is run by a script, not automatically.
- The measurements come from a single computer.

## Sources

- MariaDB Documentation: [Securing Communications in Galera Cluster](https://mariadb.com/docs/galera-cluster/galera-security/securing-communications-in-galera-cluster)
- MariaDB Documentation: [Encryption vs Authentication in Galera Cluster](https://mariadb.com/docs/galera-cluster/galera-security/encryption-vs-authentication-in-galera-cluster)
- Medium (@x0goe): [How to set up MariaDB Galera Cluster for high availability](https://medium.com/@x0goe/how-to-set-up-mariadb-galera-cluster-for-high-availability-3e4ffcda7035)

The second source warns that the `wsrep_ssl_mode=SERVER` mode encrypts without verifying the peer. The MariaDB 12.3.4 used in this work has no such variable and rejected a connection to port 4567 without a certificate.
