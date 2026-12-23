#!/usr/bin/env bash
# Runs the linked `put` on a file system that fails when it is told to, and checks each request that this gets.
#
# The proof is about what `put` does for each answer from the kernel. This checks that a real kernel gives those
# answers, and that the real program then does the same. The server sees only requests, so it can't tell what a disk
# would keep after a crash. `crashes.py` works that out from LOGS. Nothing here makes `getrandom` fail.
#
# It is the server of `probe.sh`, with more ways to fail. It needs python3, but neither libfuse nor pip. Run it as root
# in a container that was started with `--device /dev/fuse --cap-add SYS_ADMIN`, after `scripts/check.sh`:
#
#     bash tests/faults.sh [PUT [LOGS]]
set -euo pipefail
cd "$(dirname "$0")/.."

need() {
    echo "faults: $1" >&2
    exit 1
}

[[ "$(id -u)" == 0 ]] || need "run this as root"
[[ -c /dev/fuse ]] || need "there is no /dev/fuse; start the container with --device /dev/fuse"
grep -qw fuse /proc/filesystems || need "this kernel has no fuse"
command -v python3 > /dev/null || need "there is no python3"

put="${1:-bazel-bin/put/put}"
[[ -f "$put" && -x "$put" ]] || need "there is no program at $put; run scripts/check.sh first"

exec python3 -IB - "$(realpath "$put")" "${2:-}" << 'EOF'
import ctypes
import errno
import json
import os
import re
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
    22: "GETXATTR", 25: "FLUSH", 26: "INIT", 27: "OPENDIR", 29: "RELEASEDIR", 30: "FSYNCDIR", 34: "ACCESS",
    35: "CREATE", 45: "RENAME2",
}
# FORGET, INTERRUPT and BATCH_FORGET take no reply.
UNANSWERED = {2, 36, 42}
# The kernel sends these when it likes, some time after the last close.
RELEASES = {"RELEASE", "RELEASEDIR"}
# These change nothing here.
UNLOGGED = {"LOOKUP", "GETATTR", "GETXATTR", "INIT", "ACCESS"} | RELEASES
ROOT = 1


def text_of(name):
    """Any bytes can be a name, so one that is no UTF-8 has to come back as it was."""
    return name.decode("utf-8", "surrogateescape")


def first_names(body, count):
    return [text_of(name) for name in body.split(b"\0")[:count]]


class Server:
    """One directory of files, in memory. It logs every request that could matter, in the order that they came."""

    def __init__(self, device):
        self.device = device
        self.files = {}
        self.begin({}, {}, None)

    def begin(self, present, fails, most, overlap=0):
        """Starts a case: the files that exist, each operation's error, and how many bytes one write may take. No draft's
        fsync gets its reply before `overlap` drafts exist."""
        self.names = {name: self.add(content) for name, content in present.items()}
        self.fails = fails
        self.most = most
        self.overlap = overlap
        self.log = []
        self.requests = 0
        self.held = []

    def add(self, content):
        # A number is never used again, since the kernel may still know the old file.
        node = ROOT + 1 + len(self.files)
        self.files[node] = bytearray(content)
        return node

    def contents(self):
        return {name: bytes(self.files[node]) for name, node in self.names.items()}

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
        """What to log, and the reply. An injected error comes after the first and in place of the second."""
        if operation == "INIT":
            _, minor, readahead = struct.unpack_from("<3I", body)
            return "INIT", lambda: INIT_OUT.pack(7, min(minor, 31), readahead, 0, 0, 0, 65536, 1, 0, 0, *[0] * 8)
        if operation == "LOOKUP":
            [name] = first_names(body, 1)
            return f"LOOKUP {name}", lambda: self.entry(self.named(name))
        if operation == "GETATTR":
            return "GETATTR", lambda: OPENED.pack(0, 0, 0) + self.attributes(node)
        if operation == "CREATE":
            [name] = first_names(body[16:], 1)
            return f"CREATE {name}", lambda: self.create(name)
        if operation == "WRITE":
            _, offset, size = struct.unpack_from("<QQI", body)
            took = size if self.most is None else min(size, self.most)
            what = f"WRITE {size} at {offset}" + (f", took {took}" if took < size else "")
            return what, lambda: self.write(node, offset, body[40:40 + took])
        if operation in ("RENAME", "RENAME2"):
            old, new = first_names(body[8 if operation == "RENAME" else 16:], 2)
            return f"RENAME {old} {new}", lambda: self.rename(old, new)
        if operation == "UNLINK":
            [name] = first_names(body, 1)
            return f"UNLINK {name}", lambda: self.unlink(name)
        if operation == "OPENDIR":
            return "OPENDIR", lambda: OPENED.pack(0, 0, 0)
        if operation in ("FSYNC", "FSYNCDIR", "FLUSH", "RELEASE", "RELEASEDIR"):
            return operation, lambda: b""
        return operation, self.refuse

    def named(self, name):
        if name not in self.names:
            raise OSError(errno.ENOENT, "no such file")
        return self.names[name]

    def create(self, name):
        self.names[name] = self.add(b"")
        return self.entry(self.names[name]) + OPENED.pack(0, 0, 0)

    def write(self, node, offset, content):
        self.files[node][offset:offset + len(content)] = content
        return struct.pack("<II", len(content), 0)

    def rename(self, old, new):
        self.names[new] = self.names.pop(old)
        return b""

    def unlink(self, name):
        del self.names[name]
        return b""

    def refuse(self):
        raise OSError(errno.ENOSYS, "not needed here")

    def send(self, message):
        try:
            os.write(self.device, message)
        except OSError as error:
            if error.errno != errno.ENOENT:  # Its caller gave up.
                raise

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
            operation = OPERATIONS.get(number, f"operation {number}")
            if operation not in RELEASES:
                self.requests += 1
            what, reply_to = self.answer(operation, node, request[IN_HEADER.size:size])
            try:
                if operation in self.fails:
                    raise OSError(self.fails[operation], "injected")
                reply, code = reply_to(), 0
            except OSError as error:
                reply, code = b"", -error.errno
                what += f": {errno.errorcode[error.errno]}"
            if operation not in UNLOGGED:
                self.log.append(what)
            message = OUT_HEADER.pack(OUT_HEADER.size + len(reply), code, unique) + reply
            if operation == "FSYNC" and len(drafts_in(self.log)) < self.overlap:
                self.held.append(message)
                continue
            self.send(message)
            if len(drafts_in(self.log)) >= self.overlap:
                while self.held:
                    self.send(self.held.pop(0))


def drafts_in(log):
    """What each CREATE named, in order, whether or not it succeeded."""
    return [line.split(" ", 1)[1].split(": ")[0] for line in log if line.startswith("CREATE ")]


def is_draft_of(target, name):
    return re.fullmatch(re.escape(target) + r"\.[0-9a-f]{16}", name) is not None


OLD = b"old and longer than the new text\n"
NEW = b"hello"
STALE = {"out.new": b"stale\n", "out.0123456789abcdef": b"stale\n"}

# "DRAFT" stands for the name that the first CREATE had, if that is NAME, a dot and 16 lowercase hexadecimal digits. Any
# other name is compared as it is. So a second name for the draft, or one of another form, can't pass.
START = ["CREATE DRAFT", "OPENDIR"]
STORE = ["WRITE 5 at 0", "FSYNC", "FLUSH"]
RENAME = "RENAME DRAFT out"
REMOVE = "UNLINK DRAFT"

# Each has a name, the errors to give, the most bytes that one write may take, the files before, `put`'s status, the
# files after, and the whole log.
CASES = [
    (
        "nothing fails", {}, None,
        {"out": OLD}, 0, {"out": NEW},
        [*START, *STORE, RENAME, "FSYNCDIR"],
    ),
    (
        "there is no target yet", {}, None,
        {}, 0, {"out": NEW},
        [*START, *STORE, RENAME, "FSYNCDIR"],
    ),
    (
        "the draft's fsync fails", {"FSYNC": errno.EIO}, None,
        {"out": OLD}, 1, {"out": OLD},
        [*START, "WRITE 5 at 0", "FSYNC: EIO", "FLUSH", REMOVE],
    ),
    (
        "the directory's fsync fails", {"FSYNCDIR": errno.EIO}, None,
        {"out": OLD}, 3, {"out": NEW},
        [*START, *STORE, RENAME, "FSYNCDIR: EIO"],
    ),
    (
        "a write finds no space", {"WRITE": errno.ENOSPC}, None,
        {"out": OLD}, 1, {"out": OLD},
        [*START, "WRITE 5 at 0: ENOSPC", "FLUSH", REMOVE],
    ),
    (
        "each write takes at most 2 bytes", {}, 2,
        {"out": OLD}, 0, {"out": NEW},
        [*START, "WRITE 5 at 0, took 2", "WRITE 3 at 2, took 2", "WRITE 1 at 4", "FSYNC", "FLUSH", RENAME, "FSYNCDIR"],
    ),
    (
        "the draft's close fails", {"FLUSH": errno.EIO}, None,
        {"out": OLD}, 1, {"out": OLD},
        [*START, "WRITE 5 at 0", "FSYNC", "FLUSH: EIO", REMOVE],
    ),
    (
        "the directory can't be opened", {"OPENDIR": errno.EIO}, None,
        {"out": OLD}, 1, {"out": OLD},
        ["CREATE DRAFT", "OPENDIR: EIO", "FLUSH", REMOVE],
    ),
    (
        "the rename fails", {"RENAME": errno.EIO}, None,
        {"out": OLD}, 1, {"out": OLD},
        [*START, *STORE, f"{RENAME}: EIO", REMOVE],
    ),
    (
        "the draft's fsync fails, and then the removal does", {"FSYNC": errno.EIO, "UNLINK": errno.EIO}, None,
        {"out": OLD}, 1, {"out": OLD, "DRAFT": NEW},
        [*START, "WRITE 5 at 0", "FSYNC: EIO", "FLUSH", f"{REMOVE}: EIO"],
    ),
    (
        "older drafts are there", {}, None,
        {"out": OLD, **STALE}, 0, {"out": NEW, **STALE},
        [*START, *STORE, RENAME, "FSYNCDIR"],
    ),
    # It tries one name only, and doesn't remove what it didn't make.
    (
        "someone else has just taken the draft's name", {"CREATE": errno.EEXIST}, None,
        {"out": OLD}, 1, {"out": OLD},
        ["CREATE DRAFT: EEXIST"],
    ),
]


def run(put, *arguments):
    # `put` enters the mount only by its own calls. If its child had to do that before `exec`, then it could wait for
    # the server's thread while this one waits for the child and lets no other thread run.
    return subprocess.run([put, *arguments], input=NEW, capture_output=True, timeout=60).returncode


def report(name, wanted, got):
    """Prints how a case went. Both are pairs of what it is and its value."""
    print(f"{'ok' if wanted == got else 'FAILED'}: {name}")
    for (what, one), (_, other) in zip(wanted, got):
        if one != other:
            print(f"    {what}: wanted {one!r}\n    {what}: found  {other!r}")
    return wanted == got


def passes(server, put, where, seen, logs, case):
    name, fails, most, before, status, after, log = case
    server.begin(before, fails, most)
    found = run(put, where, "out")
    files, lines = server.contents(), list(server.log)
    for draft in drafts_in(lines)[:1]:
        if is_draft_of("out", draft):
            seen.append(draft)
            files = {"DRAFT" if name == draft else name: content for name, content in files.items()}
            lines = [line.replace(draft, "DRAFT") for line in lines]
    logs.append({
        "name": name, "status": found, "log": lines, "new": NEW.decode("latin-1"),
        "before": {name: content.decode("latin-1") for name, content in before.items()},
    })
    return report(
        name,
        [("status", status), ("files", after), ("log", log)],
        [("status", found), ("files", files), ("log", lines)],
    )


def keeps_odd_names(server, put, where):
    """A name is bytes for it, so one that is no UTF-8 reaches the file system unchanged."""
    odd = b"\xff a"
    server.begin({}, {}, None)
    found = run(put, where, odd)
    good = [is_draft_of(text_of(odd), draft) for draft in drafts_in(server.log)]
    return report(
        "a name that is no UTF-8",
        [("status", 0), ("files", {text_of(odd): NEW}), ("drafts of the right form", [True])],
        [("status", found), ("files", server.contents()), ("drafts of the right form", good)],
    )


def touches_nothing(server, put, where):
    """With wrong arguments, not even a lookup may come."""
    server.begin({"out": OLD}, {}, None)
    wrong = [[where], [where, "out", "out"], [where, ""], [where, "."], [where, ".."], [where, "a/out"], ["", "out"]]
    found = [run(put, *arguments) for arguments in wrong]
    return report(
        "wrong arguments",
        [("status", [2] * len(wrong)), ("files", {"out": OLD}), ("requests", 0)],
        [("status", found), ("files", server.contents()), ("requests", server.requests)],
    )


def finish(child):
    """Its status, or that it hangs. It does if the other run makes no draft, since then its fsync gets no reply."""
    try:
        return child.wait(timeout=20)
    except subprocess.TimeoutExpired:
        child.kill()
        return "it hangs"


def runs_overlap(server, put, where, seen):
    """Two runs, and neither has its draft's fsync answered before both drafts exist."""
    inputs = [b"first", b"the second"]
    server.begin({"out": OLD}, {}, None, overlap=2)
    children = [
        subprocess.Popen([put, where, "out"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in inputs
    ]
    for child, content in zip(children, inputs):
        child.stdin.write(content)
        child.stdin.close()
    found = [finish(child) for child in children]
    files, log = server.contents(), list(server.log)
    drafts = drafts_in(log)
    seen.extend(drafts)
    renames = [line for line in log if line.startswith("RENAME ")]
    return report(
        "two runs at once",
        [
            ("status", [0, 0]), ("one input is there whole, and no draft", True),
            ("two drafts of the right form", True), ("each was renamed once", True), ("removals", []),
        ],
        [
            ("status", found), ("one input is there whole, and no draft", files in [{"out": it} for it in inputs]),
            ("two drafts of the right form", len(set(drafts)) == 2 and all(is_draft_of("out", it) for it in drafts)),
            ("each was renamed once", sorted(renames) == sorted(f"RENAME {it} out" for it in drafts)),
            ("removals", [line for line in log if line.startswith("UNLINK ")]),
        ],
    )


def main():
    put = sys.argv[1]
    where = tempfile.mkdtemp()
    device = os.open("/dev/fuse", os.O_RDWR)
    libc = ctypes.CDLL(None, use_errno=True)
    libc.mount.argtypes = [
        ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_ulong, ctypes.c_char_p,
    ]
    libc.umount2.argtypes = [ctypes.c_char_p, ctypes.c_int]
    options = f"fd={device},rootmode=40000,user_id=0,group_id=0".encode()
    no_suid_or_devices = 2 | 4
    if libc.mount(b"faults", where.encode(), b"fuse", no_suid_or_devices, options) != 0:
        reason = os.strerror(ctypes.get_errno())
        os.rmdir(where)
        sys.exit(
            f"faults: mount failed: {reason}. It needs --cap-add SYS_ADMIN, and on a host with AppArmor also "
            "--security-opt apparmor=unconfined"
        )
    server = Server(device)
    threading.Thread(target=server.serve, daemon=True).start()
    seen, logs = [], []
    try:
        results = [passes(server, put, where, seen, logs, case) for case in CASES]
        results.append(keeps_odd_names(server, put, where))
        results.append(touches_nothing(server, put, where))
        results.append(runs_overlap(server, put, where, seen))
        # 16 digits are 64 bits, so two alike mean that they aren't random.
        results.append(report("no two runs used the same name", [("names", len(seen))], [("names", len(set(seen)))]))
    finally:
        detach = 2
        libc.umount2(where.encode(), detach)
        os.rmdir(where)
    if sys.argv[2]:
        with open(sys.argv[2], "w", encoding="utf-8") as file:
            json.dump(logs, file, indent=1)
    print(f"{sum(results)} of {len(results)} fault cases passed")
    sys.exit(0 if all(results) else 1)


main()
EOF
