#!/usr/bin/env bash
# Can this container run the fault tests of a later session? It checks three things:
#
# - A FUSE file system mounts.
# - An fsync of a directory reaches its server.
# - An EIO from the server reaches the program, for a file's fsync and for a directory's.
#
# It speaks the kernel's protocol itself, so it needs python3 but neither libfuse nor pip. Run it as root in a
# container that was started with `--device /dev/fuse --cap-add SYS_ADMIN`:
#
#     bash tests/probe.sh
set -euo pipefail

need() {
    echo "probe: $1" >&2
    exit 1
}

[[ "$(id -u)" == 0 ]] || need "run this as root"
[[ -c /dev/fuse ]] || need "there is no /dev/fuse; start the container with --device /dev/fuse"
grep -qw fuse /proc/filesystems || need "this kernel has no fuse"
command -v python3 > /dev/null || need "there is no python3"

exec python3 -IB - << 'EOF'
import ctypes
import errno
import os
import struct
import subprocess
import sys
import tempfile
import threading

# From the kernel's include/uapi/linux/fuse.h, which is the same on every 64-bit little-endian target.
IN_HEADER = struct.Struct("<IIQQIIIHH")
OUT_HEADER = struct.Struct("<IiQ")
ATTR = struct.Struct("<6Q10I")
ENTRY = struct.Struct("<4Q2I")
OPENED = struct.Struct("<QII")
INIT_OUT = struct.Struct("<4I2H2I2H8I")
assert [it.size for it in (IN_HEADER, OUT_HEADER, ATTR, ENTRY, OPENED, INIT_OUT)] == [40, 16, 88, 40, 16, 64]

OPERATIONS = {
    1: "LOOKUP", 3: "GETATTR", 10: "UNLINK", 12: "RENAME", 16: "WRITE", 18: "RELEASE", 20: "FSYNC",
    25: "FLUSH", 26: "INIT", 27: "OPENDIR", 29: "RELEASEDIR", 30: "FSYNCDIR", 35: "CREATE", 45: "RENAME2",
}
# FORGET, INTERRUPT and BATCH_FORGET take no reply.
UNANSWERED = {2, 36, 42}
ROOT = 1


def first_name(body):
    return body.split(b"\0")[0]


class Server:
    """One directory of files, in memory."""

    def __init__(self, device):
        self.device = device
        self.names = {}
        self.files = {}
        self.log = []
        self.fails = None

    def attributes(self, node):
        if node == ROOT:
            size, mode, links = 0, 0o040755, 2
        else:
            size, mode, links = len(self.files[node]), 0o100644, 1
        return ATTR.pack(node, size, (size + 511) // 512, 0, 0, 0, 0, 0, 0, mode, links, 0, 0, 0, 4096, 0)

    def entry(self, node):
        # Nothing may be cached.
        return ENTRY.pack(node, 0, 0, 0, 0, 0) + self.attributes(node)

    def answer(self, operation, node, body):
        if operation == "INIT":
            _, minor, readahead = struct.unpack_from("<3I", body)
            return INIT_OUT.pack(7, min(minor, 31), readahead, 0, 0, 0, 65536, 1, 0, 0, *[0] * 8)
        if operation == "LOOKUP":
            name = first_name(body)
            if name not in self.names:
                raise OSError(errno.ENOENT, "no such file")
            return self.entry(self.names[name])
        if operation == "GETATTR":
            return OPENED.pack(0, 0, 0) + self.attributes(node)
        if operation == "CREATE":
            new = ROOT + 1 + len(self.files)
            self.files[new] = bytearray()
            self.names[first_name(body[16:])] = new
            return self.entry(new) + OPENED.pack(0, 0, 0)
        if operation == "WRITE":
            _, offset, size = struct.unpack_from("<QQI", body)
            self.files[node][offset:offset + size] = body[40:40 + size]
            return struct.pack("<II", size, 0)
        if operation in ("RENAME", "RENAME2"):
            old, new = body[8 if operation == "RENAME" else 16:].split(b"\0")[:2]
            self.names[new] = self.names.pop(old)
            return b""
        if operation == "UNLINK":
            del self.names[first_name(body)]
            return b""
        if operation == "OPENDIR":
            return OPENED.pack(0, 0, 0)
        if operation in ("FSYNC", "FSYNCDIR", "FLUSH", "RELEASE", "RELEASEDIR"):
            return b""
        raise OSError(errno.ENOSYS, "not needed here")

    def serve(self):
        while True:
            try:
                request = os.read(self.device, 1 << 20)
            except OSError as error:
                if error.errno in (errno.EINTR, errno.EAGAIN, errno.ENOENT):
                    continue
                return  # It was unmounted.
            size, number, unique, node, *_ = IN_HEADER.unpack_from(request)
            if number in UNANSWERED:
                continue
            operation = OPERATIONS.get(number, str(number))
            self.log.append(operation)
            try:
                if operation == self.fails:
                    raise OSError(errno.EIO, "injected")
                reply, code = self.answer(operation, node, request[IN_HEADER.size:size]), 0
            except OSError as error:
                reply, code = b"", -error.errno
            try:
                os.write(self.device, OUT_HEADER.pack(OUT_HEADER.size + len(reply), code, unique) + reply)
            except OSError as error:
                if error.errno != errno.ENOENT:  # Its caller gave up.
                    raise


# The calls that `put` makes, in its order. But it goes on after an error, and it prints each error's number.
CLIENT = """
import os, sys

def attempt(name, work):
    try:
        work()
        print(name, 0)
    except OSError as error:
        print(name, error.errno)

os.chdir(sys.argv[1])
draft = os.open("out.new", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o666)
assert os.write(draft, b"hello") == 5
attempt("fsync", lambda: os.fsync(draft))
attempt("close", lambda: os.close(draft))
directory = os.open(".", os.O_RDONLY)
attempt("rename", lambda: os.rename("out.new", "out"))
attempt("fsyncdir", lambda: os.fsync(directory))
os.close(directory)
os.unlink("out")
"""


def trial(server, where, fails):
    server.log.clear()
    server.fails = fails
    done = subprocess.run(
        [sys.executable, "-IBc", CLIENT, where],
        stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60,
    )
    if done.returncode != 0:
        sys.exit(f"probe: the client failed with {fails} failing:\n{done.stderr}")
    codes = {name: int(code) for name, code in (line.split() for line in done.stdout.splitlines())}
    return codes, list(server.log)


def are_in_order(wanted, log):
    rest = iter(log)
    return all(one in rest for one in wanted)


def report(what, passed, details):
    print(f"{'ok' if passed else 'FAILED'}: {what}")
    if not passed:
        print(f"    {details}")
    return passed


def main():
    where = tempfile.mkdtemp()
    device = os.open("/dev/fuse", os.O_RDWR)
    libc = ctypes.CDLL(None, use_errno=True)
    libc.mount.argtypes = [
        ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_ulong, ctypes.c_char_p,
    ]
    libc.umount2.argtypes = [ctypes.c_char_p, ctypes.c_int]
    options = f"fd={device},rootmode=40000,user_id=0,group_id=0".encode()
    no_suid_or_devices = 2 | 4
    if libc.mount(b"probe", where.encode(), b"fuse", no_suid_or_devices, options) != 0:
        reason = os.strerror(ctypes.get_errno())
        os.rmdir(where)
        sys.exit(
            f"probe: mount failed: {reason}. It needs --cap-add SYS_ADMIN, and on a host with AppArmor also "
            "--security-opt apparmor=unconfined"
        )
    server = Server(device)
    threading.Thread(target=server.serve, daemon=True).start()
    try:
        order = ["CREATE", "WRITE", "FSYNC", "RENAME", "FSYNCDIR"]
        nothing_failed = {"fsync": 0, "close": 0, "rename": 0, "fsyncdir": 0}
        plain = trial(server, where, None)
        file_fails = trial(server, where, "FSYNC")
        directory_fails = trial(server, where, "FSYNCDIR")
        results = [
            report("a FUSE file system mounts, and its calls succeed", plain[0] == nothing_failed, plain),
            report("a directory's fsync reaches the server, after the rename",
                   are_in_order(order, plain[1]), plain),
            report("EIO on a file's fsync reaches the program",
                   file_fails[0] == {**nothing_failed, "fsync": errno.EIO}, file_fails),
            report("EIO on a directory's fsync reaches the program",
                   directory_fails[0] == {**nothing_failed, "fsyncdir": errno.EIO}, directory_fails),
        ]
    finally:
        detach = 2
        libc.umount2(where.encode(), detach)
        os.rmdir(where)
    sys.exit(0 if all(results) else 1)


main()
EOF
