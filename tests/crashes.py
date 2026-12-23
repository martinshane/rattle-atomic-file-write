#!/usr/bin/env python3
"""crashes.py LOGS: what a crash could leave, for each run that tests/faults.sh logged.

    bash tests/faults.sh bazel-bin/put/put logs.json && python3 -IB tests/crashes.py logs.json

The proof fixes the order of the calls, and this says why that order is enough. It takes the requests that a real kernel
sent, cuts the log after each of them, and lists every state that a disk could then hold by this model:

- A write may be kept whole, as any first part of it, or not at all, whatever the other writes did. A gap reads as zeros.
  An fsync of the file that succeeded settles the writes before it. After one that failed, nothing settles those.
- A creation, a rename or a removal may be kept or lost, each by itself, but never half of one. An fsync of the directory
  that succeeded settles those before it. One that was answered with an error didn't happen. A remote file system may
  break that rule for a rename, as `put`'s own documentation says.

In each of these states the target must be wholly as before or wholly new. If the status is 0, then once `put` has ended
the target must be new in all of them, and if it is 1 it must be as before.

The model is an assumption about file systems and disks. Neither this nor the proof shows that yours keeps to it.
"""
import itertools
import json
import re
import sys

TARGET = "out"


def contents(writes, new):
    """Every content that a file can have after these writes, each (offset, size, whether it is settled)."""
    choices = [[size] if is_settled else range(size + 1) for _, size, is_settled in writes]
    found = set()
    for kept in itertools.product(*choices):
        content = bytearray()
        for (offset, _, _), size in zip(writes, kept):
            if size:
                content.extend(bytes(max(0, offset + size - len(content))))
                content[offset:offset + size] = new[offset:offset + size]
        found.add(bytes(content))
    return found


def targets(log, before, new):
    """What the target can be after a crash at the end of this log. None is a file that isn't there."""
    writes, failed_sync, edits = [], False, []
    for line in log:
        what, _, error = line.partition(": ")
        if error:
            # An answer of EIO doesn't say that nothing happened to the data.
            failed_sync = failed_sync or what == "FSYNC"
            continue
        operation, *names = what.split(" ")
        if operation == "WRITE":
            size, offset, took = re.fullmatch(r"WRITE (\d+) at (\d+)(?:, took (\d+))?", what).groups()
            writes.append([int(offset), int(took or size), False])
        elif operation == "FSYNC" and not failed_sync:
            for write in writes:
                write[2] = True
        elif operation == "FSYNCDIR":
            for edit in edits:
                edit[2] = True
        elif operation in ("CREATE", "RENAME", "UNLINK"):
            edits.append([operation, names, False])
        elif operation not in ("FSYNC", "FLUSH", "OPENDIR"):
            sys.exit(f"crashes: this model has no {operation}")

    found = set()
    for kept in itertools.product(*[[True] if is_settled else [False, True] for _, _, is_settled in edits]):
        # What each name is: a content from before, or the one file that was made.
        there = {name: ("before", content) for name, content in before.items()}
        for (operation, names, _), is_kept in zip(edits, kept):
            if not is_kept:
                continue
            if operation == "CREATE":
                there[names[0]] = ("made", None)
            elif operation == "UNLINK":
                there.pop(names[0], None)
            else:
                there.pop(names[0], None)
                there[names[1]] = ("made", None)
        kind, content = there.get(TARGET, ("before", None))
        found |= contents(writes, new) if kind == "made" else {content}
    return found


def problems(case):
    """The first cut of this run's log where a crash would break a promise, if there is one."""
    before = {name: content.encode("latin-1") for name, content in case["before"].items()}
    new, log, status = case["new"].encode("latin-1"), case["log"], case["status"]
    old = before.get(TARGET)
    states = 0
    for cut in range(len(log) + 1):
        found = targets(log[:cut], before, new)
        states += len(found)
        if not found <= {old, new}:
            bad = sorted(found - {old, new}, key=repr)[0]
            return states, f"after {log[cut - 1]!r} a crash can leave {bad!r}"
    if status == 0 and found != {new}:
        return states, "it says 0, but a crash can still undo the rename"
    if status == 1 and found != {old}:
        return states, "it says 1, but a crash can leave the new content"
    return states, None


def controls(good):
    """Logs that must be refused, or this checks nothing."""
    log = good["log"]
    sync, rename = log.index("FSYNC"), next(i for i, line in enumerate(log) if line.startswith("RENAME "))
    late = [line for line in log if line != "FSYNC"]
    late.insert(rename, "FSYNC")
    return {
        "no sync of the draft": {**good, "log": log[:sync] + log[sync + 1:]},
        "a sync only after the rename": {**good, "log": late},
        "a failed sync, and another that succeeds": {**good, "log": log[:sync] + ["FSYNC: EIO"] + log[sync:]},
        "no sync of the directory, and status 0": {**good, "log": [line for line in log if line != "FSYNCDIR"]},
        "the directory's sync before the rename": {
            **good, "log": log[:rename] + ["FSYNCDIR"] + [line for line in log[rename:] if line != "FSYNCDIR"],
        },
    }


def main():
    with open(sys.argv[1], encoding="utf-8") as file:
        cases = json.load(file)
    failed = 0
    for case in cases:
        states, problem = problems(case)
        failed += problem is not None
        print(f"{'ok' if problem is None else 'FAILED'}: {case['name']}: {problem or f'{states} outcomes'}")
    if not failed:
        good = next(case for case in cases if case["status"] == 0)
        for name, case in controls(good).items():
            _, problem = problems(case)
            failed += problem is None
            print(f"{'FAILED, not refused' if problem is None else 'ok, refused'}: {name}: {problem}")
    print(f"{len(cases)} runs, {failed} failed")
    sys.exit(1 if failed or not cases else 0)


main()
