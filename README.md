# Atomic file writes in Rattle: `put`

[Before you use it](#before-you-use-it) · [Build and check](#build-and-check-it) · [What is trusted](TRUST.md) · [Apache-2.0](LICENSE)

```console
$ put DIR NAME < new-content
```

`put` replaces the file NAME in the directory DIR with all of its standard input. It writes a draft beside the file, syncs
and closes it, renames it over the old file, and then syncs the directory. Written in
[Rattle](https://github.com/anthropics/rattle), it has a machine-checked proof about the linked x86-64 program: whatever
the system answers to each call, the target is renamed into place only after every byte was written and synced, and the
exit status says how far it got.

| Status | What it means |
|---|---|
| 0 | The new file is in place, and the directory was synced after that. |
| 3 | The new file is in place, but the directory's sync failed. So a crash may still bring the old one back. |
| 1 | No rename succeeded. If `put` had made a draft, it tried to remove that. |
| 2 | The arguments are wrong. No file was touched, and standard error says how to call it. |

## An example of what goes wrong without this

`cat > draft && mv draft file` never syncs. For 7 of our 12 test runs with such a script, a crash could leave the target
empty or with a part of its content, by the model in [`tests/crashes.py`](tests/crashes.py). For `put` it is none of 12.

A program that hides a failed sync is as bad. We changed the code, the claim and the hand-written proof together, so that
all of them said 0 after the directory's sync had failed. They agreed with each other, and only a separate list of logs
that the claim must refuse caught it (G03 in [MUTATIONS.md](MUTATIONS.md)).

## What is proved, and what isn't

[`put/specs/Claim.antt`](put/specs/Claim.antt) is the whole claim, and is meant to be read. After every system call that
completes:

- The only file that is ever named as a target is DIR/NAME, from the program's own arguments.
- It is renamed once at most. The draft was new, and got exactly the bytes that were read, up to the end of the input.
  Each write, the sync and the close succeeded.
- `put` removes nothing but a draft that it made and hasn't renamed.
- Each exit status means what the table says. With good arguments it is never 2, and with wrong ones always.

It is not proved that:

- a kernel, file system or disk keeps what it has synced;
- the program ends;
- the draft's name is random. The proof covers its form and that the file was new. A version that always uses the same
  name passes the proof, and only the tests catch it (L01);
- anything holds if descriptor 0, 1 or 2 is closed at the start. Rattle assumes that they are open. The tests try it.

[TRUST.md](TRUST.md) lists what has to be trusted.

## Before you use it

- A producer that dies looks like the end of the input. So `cmd | put DIR NAME` can install a part of its output, or an
  empty file. If that matters, use `cmd > file && put DIR NAME < file`.
- It keeps the input in memory, and gives status 1 for more than 1 GiB.
- The new file has the default mode, 0666 less the umask, whatever the old one had. Owner, times and extended attributes
  aren't kept either.
- If the target is a symbolic link, the link is replaced, and not what it points to.
- Runs at the same time use drafts of their own, and the last rename wins.
- A draft is called NAME, a dot and 16 hexadecimal digits. One that a crash leaves stops no later run, but it stays until
  someone deletes it.
- NAME can have 238 bytes where the file system allows 255. It can't be empty, `.` or `..`, or have a slash. DIR can't be
  empty.
- There are no options, so `put -- DIR NAME` is a usage error, and a NAME that starts with a dash is fine.
- A remote file system may rename a file and still answer with an error. Then the status is 1, though the file is new.

## Build and check it

You need Docker, and about 16 GB of memory for the first build. It also needs the network, to fetch Bazel's modules.

```bash
image=ghcr.io/martinshane/rattle-toolchain@sha256:31c9d8ccd5b2340cdeeaab08a767a8aa426a063632bd0c123c2c7d358234e137
docker pull --platform linux/amd64 "$image"
git archive HEAD | docker run --rm --init -i --platform linux/amd64 --workdir /opt/site \
  --device /dev/fuse --cap-add SYS_ADMIN --security-opt apparmor=unconfined "$image" bash -euc '
    tar -xf - >&2
    bash scripts/check.sh >&2
    bash tests/faults.sh bazel-bin/put/put /tmp/logs.json >&2
    python3 -IB tests/crashes.py /tmp/logs.json >&2
    cat bazel-bin/put/put
  ' > put-linux && chmod +x put-linux
```

This leaves a static x86-64 Linux program in `./put-linux`. It needs a processor with AVX2.

- `scripts/check.sh` proves the program and the library code that it uses, with no prechecked proofs. It compares the
  program with its verdict, requires that no axioms are listed, and tries it on real files.
- `tests/faults.sh` runs it on a file system that fails on demand, and compares each request: 16 cases.
- `tests/crashes.py` lists what a crash could leave after each of these requests.

Before publication, these sources passed all of this from a clean archive in a new container, with 4 cores and nothing cached, in 40 minutes
and 11.2 GB. Both that program and our earlier build have the SHA-256 `6fde3411a2032f5999c7903746e0104672f6c7044949f30d45037e018d9f6fa8`. It was the same machine and builder,
so this isn't an independent reproduction. Only documentation, the license and notice files changed after that.

The [workflow](.github/workflows/check.yml) runs the same check on GitHub for each push to `main` and each pull request:
[results](https://github.com/martinshane/rattle-atomic-file-write/actions/workflows/check.yml).

## How this was made

Shane Martin chose the project, its order among the others and the rule that nothing unusable is published. Claude Opus
5.6 designed and wrote the program, the claim, the proofs and the tests, and ran the checks. The reviews were by the same
model, so nobody independent has audited this.

The function `is_path` is from Rattle's own `tests/programs/cp/named` (Apache-2.0), and some proofs follow the form of its
`cp` programs. See [NOTICE](NOTICE). The project is independent of Anthropic.
