#!/usr/bin/env python3
# Stand-in for the real `firecracker` binary - lets node-agent's full HTTP
# lifecycle (POST/DELETE/GET /vms) be driven for real, against a real
# node-agent binary, without needing /dev/kvm. Replies 204 (empty body) to
# every request on the Unix-domain --api-sock socket node-agent connects
# to, which is exactly what node-agent/src/firecracker.rs's own put()
# treats as success for every call it makes (set_boot_source, set_drive
# x2, set_machine_config, set_network_interface, start_instance - see that
# module's own test suite, which asserts the identical response).
#
# Same technique node-agent's own docs/design.md §5b verification used (a
# ~30-line stand-in replying 204 to everything) - this is that script,
# written down and kept rather than thrown away after one manual run, so
# `control-plane/docs/cold-deploy.md`'s own verification can reuse it.
#
# Stays running (looping accept()) until killed - node-agent's process
# monitor treats an unexpected exit as a crash, so this needs to behave
# like a real, still-booted microVM for as long as the test needs it to.
import argparse
import os
import socket
import sys
import threading

parser = argparse.ArgumentParser()
parser.add_argument("--api-sock", required=True)
parser.add_argument("--id", required=False)
args, _unknown = parser.parse_known_args()

try:
    if os.path.exists(args.api_sock):
        os.remove(args.api_sock)
except OSError:
    pass

server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(args.api_sock)
server.listen(8)
print(f"fake-firecracker: listening on {args.api_sock}", file=sys.stderr, flush=True)


def handle(conn):
    try:
        conn.settimeout(5)
        data = b""
        # Read until the header terminator - good enough for the small,
        # single-shot JSON PUT bodies node-agent sends.
        while b"\r\n\r\n" not in data:
            chunk = conn.recv(4096)
            if not chunk:
                return
            data += chunk
        conn.sendall(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")
    except OSError:
        pass
    finally:
        conn.close()


while True:
    try:
        conn, _ = server.accept()
    except OSError:
        break
    threading.Thread(target=handle, args=(conn,), daemon=True).start()
