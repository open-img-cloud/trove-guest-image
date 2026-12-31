#!/usr/bin/env bash
# What Trove needs from a fresh instance: key-only access, Docker, and a guest agent that reads
# its injected configuration, prepares the data volume and goes for the message queue.
set -euo pipefail

fail() {
  echo "::error::$*"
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
wait_for 240 "the guest agent does not try to reach the message queue" \
  'sudo grep -rqsE "impl_rabbit.*(ECONNREFUSED|refused)" /var/log/trove/'
# Without its configuration the agent restarts in a loop.
restarts='systemctl show guest-agent -p NRestarts --value'
before=$(guest "$restarts")
sleep 20
guest 'systemctl is-active --quiet guest-agent' || fail "the guest agent is not running"
[[ "$(guest "$restarts")" == "$before" ]] || fail "the guest agent restarts in a loop"
echo "guest agent running, $before restart(s) during the boot"
