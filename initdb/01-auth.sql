-- Runs once, on galera1. The other nodes receive these accounts through SST.

-- root: only from inside the container, authenticated by the OS user.
ALTER USER root@localhost IDENTIFIED VIA unix_socket;

-- Remove the password-based accounts the image creates for its healthcheck.
DROP USER IF EXISTS healthcheck@localhost, healthcheck@'127.0.0.1', healthcheck@'::1';

-- Account used by mariabackup during state transfer.
CREATE USER mysql@localhost IDENTIFIED VIA unix_socket;
GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR, REPLICA MONITOR ON *.* TO mysql@localhost;

CREATE DATABASE demo;
CREATE TABLE demo.messages (
  id         INT AUTO_INCREMENT PRIMARY KEY,
  body       VARCHAR(200) NOT NULL,
  written_by VARCHAR(100) NOT NULL DEFAULT (CURRENT_USER()),
  written_on VARCHAR(100) NOT NULL DEFAULT (@@hostname)
);

-- Application users: no password, the X.509 certificate is the credential.
CREATE USER alice@'%' REQUIRE SUBJECT '/CN=alice' AND ISSUER '/CN=Demo DB CA';
CREATE USER bob@'%'   REQUIRE SUBJECT '/CN=bob'   AND ISSUER '/CN=Demo DB CA';
GRANT SELECT, INSERT, UPDATE, DELETE ON demo.* TO alice@'%';
GRANT SELECT ON demo.* TO bob@'%';
