#!/bin/bash
set -e

yum update -y
yum install -y docker openssl
systemctl start docker
systemctl enable docker

# Init SQL — content injected by terraform templatefile() from datagen/data/driver_race_history_seed.sql
# Gzip+base64 encoded to fit within EC2 user_data's 16KB limit.
mkdir -p /opt/postgres-init

echo "${driver_race_history_seed_b64}" | base64 -d | gunzip > /opt/postgres-init/01_driver_race_history.sql

# TLS + connection policy.
#
# The managed CDC connector reaches this host over the public internet from
# Confluent's egress ranges (the security group is the network allowlist), so the
# session must be encrypted. A self-signed certificate is generated per instance:
# that gives confidentiality (connector sslmode=require) but not server identity;
# for verify-ca/verify-full, supply a real certificate and the connector's
# database.sslrootcert instead.
#
# pg_hba.conf accepts only TLS from the network (hostssl) and rejects plaintext
# `host` connections outright. `local` stays trusted so the image's init scripts
# (which run over the unix socket) can seed the database. The files are owned by
# uid 999, the postgres user inside the official image, and the key is 0600
# because Postgres refuses a group/world-readable key.
mkdir -p /opt/postgres-tls
openssl req -new -x509 -days 3650 -nodes -newkey rsa:2048 \
  -subj "/CN=${tls_common_name}" \
  -keyout /opt/postgres-tls/server.key -out /opt/postgres-tls/server.crt
cat > /opt/postgres-tls/pg_hba.conf <<'HBA'
local   all          all                      trust
hostssl all          all   0.0.0.0/0          scram-sha-256
hostssl replication  all   0.0.0.0/0          scram-sha-256
host    all          all   0.0.0.0/0          reject
HBA
chown -R 999:999 /opt/postgres-tls
chmod 600 /opt/postgres-tls/server.key
chmod 644 /opt/postgres-tls/server.crt /opt/postgres-tls/pg_hba.conf

# Start Postgres with CDC-ready config.
#
# `--restart unless-stopped` is load-bearing, not hygiene. cloud-init runs
# user_data once per instance *id*, so it is skipped entirely on a stop/start.
# The normal build path keeps this template stable: replication capacity is a
# fixed 105 slots, and password rotations explicitly replace the instance.
# Any operator changing a boot-time setting must also explicitly replace the
# instance (see POSTGRES-PASSWORD-MIGRATION.md). Without a restart policy Docker
# comes back on boot and this container does not, leaving every attendee's CDC
# connector failing with "Connection to <host>:5432 refused" and no way in (no
# SSH key, no SSM role) to `docker start` it by hand.
#
# The database lives in the container's writable layer (only /opt/postgres-init
# is bind-mounted), so this preserves the container across reboots but a
# container *replacement* still reseeds from scratch. That is fine here: the
# 198-row driver_race_history seed is the only data, and it is reproducible.
docker run -d \
  --name postgres \
  --restart unless-stopped \
  -p 5432:5432 \
  -e POSTGRES_DB=f1demo \
  -e POSTGRES_USER=f1user \
  -e POSTGRES_PASSWORD=${postgres_password} \
  -v /opt/postgres-init:/docker-entrypoint-initdb.d \
  -v /opt/postgres-tls:/etc/postgres-tls:ro \
  postgres:15 \
  -c ssl=on \
  -c ssl_cert_file=/etc/postgres-tls/server.crt \
  -c ssl_key_file=/etc/postgres-tls/server.key \
  -c ssl_min_protocol_version=TLSv1.2 \
  -c hba_file=/etc/postgres-tls/pg_hba.conf \
  -c password_encryption=scram-sha-256 \
  -c wal_level=logical \
  -c max_replication_slots=${max_replication_slots} \
  -c max_wal_senders=${max_replication_slots} \
  -c max_connections=500
