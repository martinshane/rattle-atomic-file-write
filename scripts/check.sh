#!/usr/bin/env bash
# Checks the linked program and its verdict from scratch, and then tries it on real files.
set -euo pipefail
cd "$(dirname "$0")/.."

test "$(uname -m)" = x86_64
test "$(cat /opt/rattle-revision)" = 3237c1496bb7566637d2bacf51c67d8c984d4e56
test "${RATTLE_HOME:-}" = /opt/rattle/rattle
test ../rattle/rattle -ef "$RATTLE_HOME"
test -x "$RATTLE_HOME/build/rattle"
test "$(bazel --version)" = "bazel 9.3.1"

echo "f33002fbf311d44a0c1d4df229dbcbed5bdb06e401a992fb12f615fdc35747e0  $RATTLE_HOME/build/rattle" | sha256sum -c -

flags=(--config=recheck --jobs=4 --remote_download_outputs=all)
if [[ -d /opt/vendor ]]; then
    flags+=(--vendor_dir=/opt/vendor)
fi

check_verdict() {
    local exe="$1"
    test -x "$exe"
    test -s "$exe.verdict"
    cmp "$exe" "$exe.verdict"
    test ! -e "$exe.verdict.axioms"
    test ! -L "$exe.verdict.axioms"
    sha256sum "$exe.verdict"
}

# A failed build can leave an old verdict behind. `set -e` stops here if it fails.
bazel --batch build "${flags[@]}" //put:put
check_verdict bazel-bin/put/put

# ---- Plain runs. The verdict says what each status means, and these check that they come up. `tests/faults.sh` has
# the failures that need a file system of their own.

export LC_ALL=C
umask 022
put="$(realpath bazel-bin/put/put)"
run=("$put")
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
    echo "FAILED: $1" >&2
    exit 1
}

# Makes an empty directory for one case, and goes there.
begin() {
    name="$1"
    mkdir "$work/$name"
    cd "$work/$name"
}

# Runs `put` with the other arguments, on this function's own input. It says how to call it for status 2, and else
# nothing.
expect_status() {
    local want="$1" got=0
    shift
    "${run[@]}" "$@" > "$work/said" 2> "$work/complained" || got=$?
    [[ "$got" == "$want" ]] || fail "$name: status $got, not $want"
    [[ ! -s "$work/said" ]] || fail "$name: it wrote to standard output"
    if [[ "$want" == 2 ]]; then
        cmp "$work/complained" <(printf 'usage: put DIR NAME\n') || fail "$name: another message"
    else
        [[ ! -s "$work/complained" ]] || fail "$name: it wrote to standard error"
    fi
}

expect_same() {
    cmp "$1" "$2" || fail "$name: $1 differs from $2"
}

# Everything below this directory. A draft's name is random, so this is how one that was left would show.
expect_files() {
    : > "$work/wanted"
    (($# == 0)) || printf '%s\0' "$@" | sort -z > "$work/wanted"
    find . -mindepth 1 -printf '%P\0' | sort -z > "$work/found"
    cmp -s "$work/wanted" "$work/found" || fail "$name: it has $(tr '\0' ' ' < "$work/found" | cat -v)"
}

printf 'new\n' > "$work/new"
new="$work/new"

begin small
printf 'old and longer than the new text\n' > out
expect_status 0 . out < "$new"
expect_same out "$new"
expect_files out

begin no_target_yet
expect_status 0 . out < "$new"
expect_same out "$new"
expect_files out

# The other way round, these arguments would fail.
begin another_directory
mkdir d
printf 'old\n' > d/out
printf 'mine\n' > out
expect_status 0 d out < "$new"
expect_same d/out "$new"
expect_status 0 "$PWD/d/" more < "$new"
expect_same d/more "$new"
expect_same out <(printf 'mine\n')
expect_files d d/more d/out out

begin empty
printf 'old\n' > out
expect_status 0 . out < /dev/null
expect_same out /dev/null
expect_files out

# Its reads are short, and there are many of them.
begin slow_pipe
head -c 100000 /dev/urandom > "$work/slow"
for ((i = 0; i < 100; i++)); do
    dd if="$work/slow" bs=1000 skip="$i" count=1 status=none
    sleep 0.01
done | expect_status 0 . out
expect_same out "$work/slow"
expect_files out

# ---- Arguments

# These touch no file. They get no pipe, since `put` doesn't read its input then.
begin usage
mkdir a
printf 'old\n' > out
expect_status 2 < "$new"
expect_status 2 . < "$new"
expect_status 2 --help < "$new"
expect_status 2 . out more < "$new"
expect_status 2 -- . out < "$new"
expect_status 2 '' out < "$new"
expect_status 2 . '' < "$new"
for bad in . .. / a/b /out out/ ./out; do
    expect_status 2 . "$bad" < "$new"
done
expect_same out <(printf 'old\n')
expect_files a out

# It has no options, and names are bytes. The second is no UTF-8.
begin odd_names
mkdir -- -d
odd=(' a b ' $'\xff\xfe' -f --help ... .a '*' $'a\nb' 'a\b')
for one in "${odd[@]}"; do
    expect_status 0 -d "$one" < "$new"
    expect_same "./-d/$one" "$new"
done
expect_files -d "${odd[@]/#/-d/}"

# A draft's name is 17 bytes longer, and Linux allows 255. A path has to be shorter than 4096.
begin long_names
fits="$(printf 'n%.0s' {1..238})"
expect_status 0 . "$fits" < "$new"
expect_same "$fits" "$new"
expect_status 1 . "${fits}n" < "$new"
expect_status 1 "$(printf './%.0s' {1..2048})" out < "$new"
expect_files "$fits"

# ---- What may be there already

# It neither uses nor removes a draft that it didn't create, and none stops it.
begin leftover_drafts
printf 'old\n' > out
printf 'stale\n' > out.0123456789abcdef
printf 'stale\n' > out.new
expect_status 0 . out < "$new"
expect_status 0 . out < "$new"
expect_same out "$new"
expect_same out.0123456789abcdef <(printf 'stale\n')
expect_same out.new <(printf 'stale\n')
expect_files out out.0123456789abcdef out.new

# Only the rename fails, and it removes its draft.
begin target_is_directory
mkdir out
expect_status 1 . out < "$new"
[[ -d out && ! -L out ]] || fail "$name: out is no longer a directory"
expect_files out
rmdir out
expect_status 0 . out < "$new"
expect_same out "$new"
expect_files out

# It replaces the link, and not what this points to.
begin target_is_link
printf 'old\n' > real
ln -s real out
ln -s nowhere broken
expect_status 0 . out < "$new"
expect_status 0 . broken < "$new"
for one in out broken; do
    [[ -f "$one" && ! -L "$one" ]] || fail "$name: $one is still a link"
    expect_same "$one" "$new"
done
expect_same real <(printf 'old\n')
expect_files broken out real

# DIR may be a link, since it is only opened.
begin directory_is_link
mkdir real
ln -s real d
expect_status 0 d out < "$new"
expect_same real/out "$new"
expect_files d real real/out

# ---- What may fail

# Reading a directory fails, and no file may exist by then.
begin unreadable_input
printf 'old\n' > out
expect_status 1 . out < .
expect_same out <(printf 'old\n')
expect_files out

# Rattle assumes that descriptors 0 to 2 are open at the start, so no verdict covers these. Without an input, it fails
# before it opens a file. Without the other two, the draft and the directory get their numbers.
begin closed_streams
printf 'old\n' > out
got=0
"$put" . out <&- || got=$?
[[ "$got" == 1 ]] || fail "$name: status $got without an input"
expect_same out <(printf 'old\n')
got=0
"$put" 2>&- || got=$?
[[ "$got" == 2 ]] || fail "$name: status $got without a standard error"
got=0
"$put" . out < "$new" >&- 2>&- || got=$?
[[ "$got" == 0 ]] || fail "$name: status $got without an output"
expect_same out "$new"
expect_files out

begin no_directory
printf 'old\n' > file
expect_status 1 nowhere out < "$new"
expect_status 1 file out < "$new"
expect_same file <(printf 'old\n')
expect_files file

# Root may write anywhere, so this needs another user. That one can't reach Bazel's output.
begin closed_directory
mkdir d
printf 'old\n' > d/out
chmod 555 d
if [[ "$(id -u)" == 0 ]]; then
    cp "$put" "$work/copy"
    chmod 755 "$work" "$work/copy"
    run=(setpriv --reuid=65534 --regid=65534 --clear-groups "$work/copy")
    # Or the next one could pass only because this user can't run anything.
    expect_status 2 < "$new"
fi
expect_status 1 d out < "$new"
run=("$put")
chmod 755 d
expect_same d/out <(printf 'old\n')
expect_files d d/out

# ---- Two runs at once. Each has its own draft, and the last rename wins.

begin two_at_once
head -c 3000000 /dev/urandom > "$work/one"
head -c 4000000 /dev/urandom > "$work/two"
for ((i = 0; i < 25; i++)); do
    "$put" . out < "$work/one" &
    first=$!
    "$put" . out < "$work/two" &
    second=$!
    wait "$first" || fail "$name: the first had status $?"
    wait "$second" || fail "$name: the second had status $?"
    cmp -s out "$work/one" || cmp -s out "$work/two" || fail "$name: out is neither input"
    expect_files out
done

echo "put session 3 checks passed"
