# What has to be trusted

The proof is about the linked program, and is checked at Rattle revision `3237c1496bb7566637d2bacf51c67d8c984d4e56`. The
verdict lists no axioms, and there is no foreign code.

## The claim itself

A proof is only as good as its statement. [`put/specs/Claim.antt`](put/specs/Claim.antt) has all of it, with the names
from Rattle's library that it uses. `put/proofs/Guarantee.antt` fails if the verdict claims anything else, or if `main`
loses a clause. `put/proofs/Refutations.antt` shows that the claim refuses certain logs, such as a rename without a sync,
a target that is NAME/DIR, or status 0 after a failed sync. It also has at least one accepted log for each status, so the
claim isn't empty.

The claim speaks of system calls and their answers. It doesn't say:

- what the draft holds before the rename. After status 1 a draft may remain, with any part of the input;
- that the draft's name is random, or made from the bytes that `getrandom` gave;
- that the program ends. A read or a sync may wait forever;
- that the file that is removed is still the draft, if another process has replaced it meanwhile. A removal goes by path;
- anything about memory or time.

## What a crash leaves

That is outside the proof. `tests/crashes.py` states a model: a sync that succeeded settles the writes before it, a
directory's sync settles its names, and each unsettled change may be kept or lost. We ran no test that cuts the power, and
no test on a disk. Some disks and file systems, remote ones above all, don't keep to that model.

## Rattle

From its `docs/THREAT_MODEL.md`: AnTT's kernel and elaborator, the translation of source and contracts, the definitions
of the semantics and of the library's contracts, the models of x86-64 and Linux, the compiler's executable and its
bootstrap, and Bazel. It assumes that descriptors 0, 1 and 2 are open at the start, that no other process changes the
program's memory, and that Linux behaves as version 6.18 is meant to.

The compiler comes from the image `ghcr.io/martinshane/rattle-toolchain`, which the same author publishes.
`scripts/check.sh` compares its SHA-256 with `f33002fb...747e0`, which others have also got from their own bootstraps.

## Tests

The Python programs are tests, and no proof covers them. They ran on x86-64 emulated on an Apple M4, unless a line in the
README says otherwise.
