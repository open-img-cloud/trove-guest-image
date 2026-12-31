#!/usr/bin/env bash
# Files Trove injects into a database instance (trove/instance/models.py, get_injected_files).
# The message queue address is the runner, where nothing listens: the agent must start, prepare
# its volume and then keep trying to connect.
set -euo pipefail

conf="$FILES_DIR/etc/trove/conf.d"
mkdir -p "$conf"
cat > "$conf/guest_info.conf" <<CONF
[DEFAULT]
guest_id=00000000-0000-0000-0000-000000000001
datastore_manager=mysql
datastore_version=8.4
tenant_id=00000000000000000000000000000002
replication_strategy=trove.guestagent.strategies.replication.mysql_gtid.MysqlGTIDReplication
network_isolation=False
instance_rpc_encr_key=$(openssl rand -hex 16)
CONF
cat > "$conf/trove-guestagent.conf" <<CONF
[DEFAULT]
transport_url = rabbit://trove:oic-boot-test@169.254.169.1:5672/
log_dir = /var/log/trove
log_file = trove-guestagent.log
CONF
