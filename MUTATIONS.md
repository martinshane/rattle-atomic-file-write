# Deliberate changes

Each change was made in a copy, checked with `//put:put.dev` (packed core and std proofs), and undone. The unchanged
copy passed before and after. A trial gives no verdict, but it checks every goal of this crate.

| ID | Change | Result |
|---|---|---|
| P01 | the loop stops with one byte unwritten | rejected in `write_all`: `omega` fails at `length known.loop-bytes.bytes.now` = 1 |
| P02 | `create_new(false)`, so an old draft could be overwritten | rejected in `replace`: `create_new = true` doesn't match the options that the code sets |
| P03 | renames to `./oux` | rejected in `replace`: byte 116 expected, 120 found |
| P04 | opens `..` in place of `.` | rejected in `replace`: `fixed.directory ++ 0` expected, `46 ∷ 46 ∷ 0` found |
| P05 | after a short write, goes on with the bytes that were already sent | rejected in `write_all`: `split_at-bytes.result.0` isn't the rest |
| P06 | keeps the part of the buffer that a read didn't fill | rejected in `read_all`: `split_at.result.1` isn't what the read gave |
| P07 | reads with an empty buffer, so any read looks like the end | rejected in `read_all`: `omega` fails at `length known.loop-count.buffer` = 0 |
| G01 | code and `draft_path` agree on `./new.out`, which isn't the target's name and a suffix | rejected in `Calls.may_create`: only the claim's `IsDraftOf` catches it |
| C01 | control: a 512-byte buffer | passes |

Most of these goals are proved by hand, so a rejection shows that our proof no longer fits the changed program. It
doesn't show by itself that no proof could. Removing a call, such as the sync, breaks the hand proofs only by name, so
those changes aren't counted here.

## Session 2: exit statuses, removal, refutations

Same method. The last column names the first declaration that fails.

| ID | Change | Result |
|---|---|---|
| P08 | swaps the statuses of a good and a failed directory sync | rejected in `replace-returns`: `Exits 3` expected, `Exits 0` found |
| P09 | says 1 though the rename succeeded and only the directory's sync failed | rejected in `replace-returns`: `Exits 1` expected, `Exits 3` found |
| P10 | gives an error after a successful rename, so `main` would remove a path that is no longer its draft | rejected in `replace-returns`: that arm doesn't return `Ok` |
| P11 | forgets that it made the draft, and leaves it behind | rejected in `replace` at the three later errors: `made ≡ true` expected, `false` found |
| P12 | takes a draft that it didn't make for its own | rejected in `main-replace-requires`: `true ≡ false` |
| P13 | removes `./out`, not the draft | rejected in `main-remove-requires` and `main-returns`: `IsRemoval` of `./out` found, of the draft expected |
| P14 | says 0 when it couldn't make a draft | rejected in `main-returns-then-not-made`: `Exits 0` expected, `Exits 1` found |
| P15 | says 0 after removing its draft | rejected in `main-returns`: `Exits 0` expected, `Exits 1` found |
| G02 | `main` and its proofs give up the `ensures` | rejected only at `its_claim` in `Guarantee.antt` |
| C02 | control: G02, and `Guarantee.antt` gives it up too | passes |
| G03 | code, claim and hand proof all say 0 after a failed directory sync | rejected only in `Refutations.antt`, at `zero_asks` and at the accepted run for status 3 |
| C03 | control: G03 with the refutations commented out | passes |
| G04 | the claim alone lets a draft's suffix have a slash | rejected in `Refutations.antt`, at `creates_below` |

G03 is the one that matters most: without the refutations, a program that hides a failed directory sync would get a
verdict, since its claim says the same wrong thing.

Our first P08, P09 and G03 made both arms return one constant. The compiler then drops the step that our proof names, so
those were rejected by name only, and C03 failed too. They were replaced by the ones above and aren't counted.

## Session 3: arguments, status 2, random draft names

Same method. The first declaration that fails is in the last column.

| ID | Change | Result |
|---|---|---|
| P16 | calls `run` with DIR and NAME swapped | rejected in `main-run-always`: the names that were parsed are expected |
| P17 | builds the target as NAME/DIR | rejected in `put_at-replace-requires`: `parent` expected before the slash, `last` found |
| P18 | takes a NAME with a slash | rejected in `is_name`: `true` expected, `false` found |
| P19 | ignores a third argument | rejected in `parse`: these arguments have no names |
| P20 | gives wrong arguments status 1 | rejected in `main-returns-else-parse`: `1` in the program, `2` in the claim |
| P21 | gives good arguments status 2 if it got no random bytes | rejected in `put_at-returns-then-got-ne16`: `Settles` of 2 expected, of 1 found |
| P22 | writes how to call it to standard output | rejected in `main-write-always`: only descriptor 2 is allowed |
| P23 | makes its draft below DIR/NAME | rejected in `put_at-replace-requires`: a slash where the claim has a dot |
| P24 | asks for 8 random bytes | rejected in `put_at-replace-requires`: `omega` can't show that the name has 16 digits |
| P25 | uses uppercase digits | rejected in `digit`: the default tactic can't prove `hex_digit` |
| P26 | removes the target in place of its draft | rejected in `put_at-remove-requires`: the draft's path expected, the target's found |
| G05 | code, claim and hand proofs all agree on `put NAME DIR` | rejected only in `Refutations.antt`, first at `finds_its_names` |
| C05 | control: G05 with the refutations commented out | passes |
| G06 | code, claim and hand proofs also allow status 2 for good arguments | rejected only in `Refutations.antt` |
| C06 | control: G06 with the refutations commented out | passes |
| L01 | every run uses the digits `0000000000000000` | **passes**, and gets a verdict. Only `tests/faults.sh` catches it |

L01 shows a limit. The claim says what a draft's name looks like and that `create_new` made the file, but it can't say
that the name is random. With L01, two runs at once get in each other's way: one ends with status 1. The fault tests'
last two cases fail on its linked program, and the other 14 pass. For L01 our hand proof was changed in three places, to
name the constant digits. Without that it fails, but only because it names the variable that held the random bytes.

## Fault tests

`tests/faults.sh` runs the linked program on a file system that fails on demand, and compares the status, the files and
every request. 16 of 16 cases pass. A shell script without any sync, `cat > DIR/NAME.0123456789abcdef` and then `mv`,
passes 2 of 16.

## Crash states

`tests/crashes.py` cuts each of 12 logged runs after every request, and lists what a disk could then hold by the model
in its first lines. In every state the target is wholly old or wholly new. It is always new after status 0, and always
old after status 1. The script then changes a good log in five ways, and must refuse each:

| Change to the log | What a crash could leave |
|---|---|
| no sync of the draft | an empty target |
| the draft's sync comes after the rename | an empty target |
| the draft's sync fails, and a second one succeeds | an empty target |
| no sync of the directory, but status 0 | the old target |
| the directory's sync comes before the rename | the old target |

For the shell script above, 7 of its 12 runs could leave an empty or partial target. The model is an assumption. It
isn't part of the proof, and no real disk was cut off from power.
