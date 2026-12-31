"""Stands in for the Trove service: has the guest agent create a MySQL instance and follows it.

Runs in the instance: the agent's virtualenv holds the whole trove package, hence the calls and
templates of the task manager of the same series. The message queue is a real RabbitMQ, on the
runner. This is the task manager (prepare, restart) and the conductor (status sent by the agent).
"""
import json
import os
import sys
import time

from trove.cmd import guest  # noqa: F401  first: eventlet, then the options of the guest

import oslo_messaging as messaging

from trove import rpc
from trove.common import cfg
from trove.common import context as trove_context
from trove.common import notification
from trove.common import template
from trove.common.db.mysql import models as mysql
from trove.common.rpc import conductor_host_serializer
from trove.guestagent import api as guest_api
from trove.instance import models as instance_models

CONF = cfg.CONF


class Conductor:
    target = messaging.Target(version="1.0")
    status, error = None, None

    def heartbeat(self, context, instance_id, payload, sent=None):
        if payload["service_status"] != self.status:
            print("status:", payload["service_status"], flush=True)
        self.status = payload["service_status"]

    def notify_end(self, context, serialized_notification, notification_args):
        pass

    def notify_exc_info(self, context, serialized_notification, message, exception):
        self.error = f"{message}\n{exception}"

    def report_root(self, context, instance_id, user=None):
        pass


class Version:
    """The fields of a datastore version that the configuration template reads."""

    def __init__(self, name):
        self.name = self.version = name
        self.datastore_name = self.manager = "mysql"


def wait(seconds, what, check):
    deadline = time.monotonic() + seconds
    while not check():
        if conductor.error:
            raise SystemExit(f"the agent reports an error: {conductor.error}")
        if time.monotonic() > deadline:
            raise SystemExit(f"{what} (last status: {conductor.status})")
        time.sleep(1)


order = json.load(sys.stdin)
cfg.parse_args([sys.argv[0], "--config-dir=/etc/trove/conf.d"])
rpc.init(CONF)

# Trove reads the key of an instance in its database: here it comes from the injected file.
for module in instance_models, conductor_host_serializer:
    module.get_instance_encryption_key = lambda instance_id: CONF.instance_rpc_encr_key
# The agent is already listening: no need to create its queue, which reads the database too.
guest_api.API._create_guest_queue = lambda self: None

conductor = Conductor()
server = rpc.get_server(
    messaging.Target(topic=CONF.conductor_queue, server="oic-boot-test"), [conductor], key=None,
    secure_serializer=conductor_host_serializer.ConductorHostSerializer)
server.start()

context = trove_context.TroveContext(project_id="oic-boot-test")
context.notification = notification.DBaaSInstanceCreate(
    context, request_id=context.request_id, server_type="taskmanager", tenant_id=context.project_id,
    client_ip="127.0.0.1", server_ip="127.0.0.1")
agent = guest_api.API(context, CONF.guest_id)
options = CONF.get("mysql")
agent.prepare(
    memory_mb=order["memory_mb"], packages=None,
    databases=[mysql.MySQLSchema(order["database"]).serialize()],
    users=[mysql.MySQLUser(order["user"], order["password"], "%", [order["database"]]).serialize()],
    device_path=options.device_path, mount_point=options.mount_point,
    config_contents=template.SingleInstanceConfigTemplate(
        Version(order["version"]), {"ram": order["memory_mb"]}, CONF.guest_id).render(),
    ds_version=order["version"])
print("instance requested", flush=True)
wait(600, "the database is not healthy", lambda: conductor.status == "healthy")
# The agent creates the user last.
wait(60, "the database user is not created",
     lambda: order["user"] in [user["_name"] for user in agent.list_users()[0]])
print("instance created, database healthy", flush=True)

agent.restart()
conductor.status = None
wait(120, "the database is not healthy after a restart", lambda: conductor.status == "healthy")
print("database restarted", flush=True)
sys.stdout.flush()
os._exit(0)     # eventlet and the RPC server have nothing to finish
