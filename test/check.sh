#!/usr/bin/env bash
# What Trove needs from a fresh instance: key-only access, Docker, and a guest agent that creates
# a database when it is asked to. RabbitMQ runs on the runner, service.py stands in for Trove.
set -euo pipefail

fail() {
  echo "::error::$*"
  docker logs --tail 40 oic-rabbitmq || true
  guest 'systemctl --failed --no-pager; systemctl status guest-agent docker --no-pager; sudo journalctl -u guest-agent --no-pager -n 60; sudo tail -n 60 /var/log/trove/trove-guestagent.log' || true
  exit 1
}
wait_for() {  # wait_for <seconds> <message> <guest command>
  local deadline=$(( SECONDS + $1 ))
  until guest "$3" >/dev/null 2>&1; do
    (( SECONDS < deadline )) || fail "$2"
    sleep 3
  done
}

[[ "$(guest hostname)" == oic-boot-test ]] || fail "hostname not taken from the metadata"
guest 'sudo -n true' || fail "no passwordless sudo"
for user in ubuntu root; do
  [[ "$(guest "sudo passwd -S $user" | cut -d' ' -f2)" == L ]] || fail "the password of $user is not locked"
done
guest 'sudo sshd -T' | grep -qx 'passwordauthentication no' || fail "sshd accepts passwords"

wait_for 180 "Docker does not answer" 'sudo docker info'
echo "Docker $(guest 'sudo docker version -f "{{.Server.Version}}"')"
# A container out of the files of the guest: no registry needed.
guest 'sudo tar -chC / usr/bin/true usr/lib/x86_64-linux-gnu/libc.so.6 lib64/ld-linux-x86-64.so.2 |
  sudo docker import - oic-boot-test >/dev/null && sudo docker run --rm --network none oic-boot-test /usr/bin/true' ||
  fail "Docker cannot run a container"

wait_for 240 "the guest agent did not mount the data volume" 'findmnt -no SOURCE /var/lib/mysql | grep -qx /dev/vdb'

# The runner is 169.254.169.1 for the instance: the agent connects by itself once the queue is up.
trap 'docker rm -f oic-rabbitmq >/dev/null 2>&1 || true' EXIT
docker run -q -d --name oic-rabbitmq -p 127.0.0.1:5672:5672 -e RABBITMQ_DEFAULT_USER=trove \
  -e RABBITMQ_DEFAULT_PASS=oic-boot-test rabbitmq:4.1-alpine >/dev/null || fail "RabbitMQ does not start"
deadline=$(( SECONDS + 120 ))
# rabbitmqctl must not run before the server: it would create the Erlang cookie as root.
until docker logs oic-rabbitmq 2>&1 | grep "Server startup complete" >/dev/null &&
  docker exec oic-rabbitmq rabbitmqctl -q list_queues name | grep '^guestagent\.' >/dev/null; do
  (( SECONDS < deadline )) || fail "the guest agent does not connect to the message queue"
  sleep 3
done
echo "guest agent connected to the message queue"

password=$(openssl rand -hex 16)
guest 'cat > /tmp/service.py' < "$(dirname "$0")/service.py"
order=$(jq -n --arg password "$password" \
  '{version: "8.4", memory_mb: 1024, database: "oic", user: "oic", password: $password}')
guest '/opt/guest-agent-venv/bin/python3 -W ignore /tmp/service.py' <<< "$order" || fail "Trove cannot create a database"

sql() {  # sql <statement>: as a client of the database, from the runner
  docker run -q --rm --network host -e MYSQL_PWD="$password" mysql:8.4 \
    mysql -h 127.0.0.1 -P 3306 -u oic -N -e "$1" oic
}
sql "CREATE TABLE t (v INT); INSERT INTO t VALUES (42)" || fail "a client cannot write to the database"
[[ "$(sql 'SELECT v FROM t')" == 42 ]] || fail "a client cannot read the database"
echo "MySQL $(sql 'SELECT VERSION()') used by a client"
