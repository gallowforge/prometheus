#!/usr/bin/env bash
# Proof for "promtool: return stdout write errors from tsdb dump".
# Usage: proof/run.sh <base-sha> <out-dir>
# Runs the new test and the real command with and without the fix.
set -u
BASE="$1"; OUT="$2"; mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
SUM="$OUT/summary.txt"; : > "$SUM"
FAIL=0
say() { echo "$*" | tee -a "$SUM"; }
expect() { # name got want
  if [ "$2" = "$3" ]; then say "OK    $1: $2"; else say "WRONG $1: got $2, want $3"; FAIL=1; fi
}
T='TestTSDBDumpReturnsWriteError'
CONTROL='TestTSDBDump$|TestTSDBDumpOpenMetrics|TestTSDBDumpNativeHistogram|TestFormatSeriesSet'

go version | tee "$OUT/go-version.txt"
git log -1 --format='head %H %s' | tee -a "$OUT/go-version.txt"
echo "base $BASE" | tee -a "$OUT/go-version.txt"

say "== tests with the fix"
for n in 1 2; do
  go test ./cmd/promtool/ -run "$T" -count=1 -v > "$OUT/test-after-new-$n.txt" 2>&1; expect "after, new test, run $n, exit" $? 0
  go test ./cmd/promtool/ -run "$CONTROL" -count=1 -v > "$OUT/test-after-control-$n.txt" 2>&1; expect "after, existing dump tests, run $n, exit" $? 0
done
go test -race ./cmd/promtool/ -count=1 > "$OUT/test-after-package-race.txt" 2>&1; expect "after, go test -race ./cmd/promtool/ (whole package), exit" $? 0
go build -o "$OUT/promtool-after" ./cmd/promtool || { say "WRONG build after"; FAIL=1; }

say "== tests without the fix (tsdb.go from $BASE, test file kept)"
git show "$BASE:cmd/promtool/tsdb.go" > cmd/promtool/tsdb.go
git diff --stat | tee "$OUT/before-tree-diffstat.txt"
for n in 1 2; do
  go test ./cmd/promtool/ -run "$T" -count=1 -v > "$OUT/test-before-new-$n.txt" 2>&1; expect "before, new test, run $n, exit" $? 1
  expect "before, new test, run $n, FAIL lines for the 3 formats" "$(grep -c -- "--- FAIL: $T/" "$OUT/test-before-new-$n.txt")" 3
  go test ./cmd/promtool/ -run "$CONTROL" -count=1 -v > "$OUT/test-before-control-$n.txt" 2>&1; expect "before, existing dump tests, run $n, exit" $? 0
done
go build -o "$OUT/promtool-before" ./cmd/promtool || { say "WRONG build before"; FAIL=1; }
git checkout -q -- cmd/promtool/tsdb.go
expect "tree clean again" "$(git status --porcelain -- cmd | wc -l)" 0

say "== test blocks"
W="$OUT/work"; mkdir -p "$W"
"$OUT/promtool-after" tsdb create-blocks-from openmetrics cmd/promtool/testdata/dump-openmetrics-roundtrip-test.prom "$W/small" > "$OUT/create-small.txt" 2>&1; expect "create small block, exit" $? 0
python3 - > "$W/big.om" <<'PY'
import sys
w = sys.stdout.write
w("# TYPE proof_metric gauge\n")
t0 = 1700000000
for s in range(500):
    for i in range(2000):
        w('proof_metric{series="%04d",job="proof"} %d.5 %d\n' % (s, (s * 7 + i) % 1000, t0 + i * 15))
w("# EOF\n")
PY
"$OUT/promtool-after" tsdb create-blocks-from openmetrics "$W/big.om" "$W/big" > "$OUT/create-big.txt" 2>&1; expect "create big block (1,000,000 samples), exit" $? 0
mkdir -p "$W/small/wal" "$W/big/wal"

say "== real command, output to a file with room (control) and byte-for-byte comparison"
modes=("dump" "dump --format=seriesjson" "dump-openmetrics")
names=("dump" "seriesjson" "openmetrics")
for db in small big; do
  for i in 0 1 2; do
    for v in before after; do
      # shellcheck disable=SC2086
      "$OUT/promtool-$v" tsdb ${modes[$i]} "$W/$db" > "$W/$db-${names[$i]}-$v.out" 2> "$W/$db-${names[$i]}-$v.err"
      expect "$v, ${names[$i]}, $db, to a file, exit" $? 0
    done
    b="$(sha256sum < "$W/$db-${names[$i]}-before.out")"; a="$(sha256sum < "$W/$db-${names[$i]}-after.out")"
    say "      ${names[$i]} $db: $(wc -c < "$W/$db-${names[$i]}-before.out") bytes before, $(wc -c < "$W/$db-${names[$i]}-after.out") bytes after, $(wc -l < "$W/$db-${names[$i]}-after.out") lines"
    expect "${names[$i]}, $db, same bytes before and after" "$a" "$b"
  done
done
sha256sum "$W"/*.out > "$OUT/sha256-outputs.txt"

say "== real command, stdout on /dev/full"
for db in small big; do
  for i in 0 1 2; do
    # shellcheck disable=SC2086
    "$OUT/promtool-before" tsdb ${modes[$i]} "$W/$db" > /dev/full 2> "$OUT/devfull-$db-${names[$i]}-before.err"; rc=$?
    expect "before, ${names[$i]}, $db, > /dev/full, exit" $rc 0
    expect "before, ${names[$i]}, $db, > /dev/full, bytes on stderr" "$(wc -c < "$OUT/devfull-$db-${names[$i]}-before.err")" 0
    for n in 1 2; do
      # shellcheck disable=SC2086
      "$OUT/promtool-after" tsdb ${modes[$i]} "$W/$db" > /dev/full 2> "$OUT/devfull-$db-${names[$i]}-after-$n.err"; rc=$?
      expect "after, ${names[$i]}, $db, > /dev/full, run $n, exit" $rc 1
      say "      stderr: $(head -c 300 "$OUT/devfull-$db-${names[$i]}-after-$n.err")"
    done
  done
done

say "== real command, output file on a file system with 64 KiB"
sudo mkdir -p /mnt/tiny && sudo mount -t tmpfs -o size=64k,mode=1777 tmpfs /mnt/tiny; expect "mount 64k tmpfs" $? 0
for i in 0 1 2; do
  want="$(wc -c < "$W/big-${names[$i]}-after.out")"
  for v in before after; do
    rm -f /mnt/tiny/out
    # shellcheck disable=SC2086
    "$OUT/promtool-$v" tsdb ${modes[$i]} "$W/big" > /mnt/tiny/out 2> "$OUT/tiny-${names[$i]}-$v.err"; rc=$?
    got="$(wc -c < /mnt/tiny/out)"
    say "      $v, ${names[$i]}, big: exit $rc, file has $got of $want bytes, stderr: $(head -c 300 "$OUT/tiny-${names[$i]}-$v.err")"
    if [ "$want" -gt 65536 ]; then
      if [ "$v" = before ]; then expect "before, ${names[$i]}, big, 64k file system, exit" $rc 0; else expect "after, ${names[$i]}, big, 64k file system, exit" $rc 1; fi
    else
      expect "$v, ${names[$i]}, big, fits in 64k, exit" $rc 0
    fi
  done
done
sudo umount /mnt/tiny

say "== iterator error still reported, and lines before it still printed (corrupt chunk, as in issue 20254)"
cp -r "$W/small" "$W/corrupt"
chunk="$(ls "$W"/corrupt/*/chunks/000001 | tail -1)"
size="$(wc -c < "$chunk")"
printf '\x7f' | dd of="$chunk" bs=1 seek=$((size - 6)) conv=notrunc 2>/dev/null
for v in before after; do
  "$OUT/promtool-$v" tsdb dump "$W/corrupt" > "$W/corrupt-$v.out" 2> "$OUT/corrupt-$v.err"; rc=$?
  say "      $v: exit $rc, $(wc -l < "$W/corrupt-$v.out") lines on stdout, stderr: $(head -c 300 "$OUT/corrupt-$v.err")"
done
expect "corrupt chunk, same stdout before and after" "$(sha256sum < "$W/corrupt-after.out")" "$(sha256sum < "$W/corrupt-before.out")"

say "== write system calls (strace -f -c -e trace=write), big block, default format"
if command -v strace > /dev/null || sudo apt-get install -y -q strace > /dev/null 2>&1; then
  for v in before after; do
    strace -f -c -e trace=write -o "$OUT/strace-$v.txt" "$OUT/promtool-$v" tsdb dump "$W/big" > /dev/null 2>&1
    say "      $v: $(awk '$NF=="write"{print $4}' "$OUT/strace-$v.txt") write calls"
  done
else
  say "      strace not available, not measured"
fi

say "== timing, big block (1,000,000 samples), default format, 7 runs each, alternating"
nproc | sed 's/^/      cpus: /' | tee -a "$SUM"
: > "$OUT/timing.tsv"
for dest in devnull file pipe; do
  for n in 1 2 3 4 5 6 7; do
    for v in before after; do
      s=$(date +%s%N)
      case $dest in
        devnull) "$OUT/promtool-$v" tsdb dump "$W/big" > /dev/null ;;
        file) "$OUT/promtool-$v" tsdb dump "$W/big" > "$W/timing.out" ;;
        pipe) "$OUT/promtool-$v" tsdb dump "$W/big" | wc -c > /dev/null ;;
      esac
      e=$(date +%s%N)
      printf '%s\t%s\t%s\t%s\n' "$dest" "$v" "$n" "$(( (e - s) / 1000000 ))" >> "$OUT/timing.tsv"
    done
  done
done
python3 - "$OUT/timing.tsv" <<'PY' | tee -a "$SUM"
import sys, statistics, collections
d = collections.defaultdict(list)
for line in open(sys.argv[1]):
    dest, v, n, ms = line.split()
    d[(dest, v)].append(int(ms))
for dest in ("devnull", "file", "pipe"):
    for v in ("before", "after"):
        x = d[(dest, v)]
        print("      %-8s %-6s median %5d ms, min %5d, max %5d, runs %s" % (dest, v, statistics.median(x), min(x), max(x), x))
PY

rm -rf "$W/big" "$W/small" "$W/corrupt" "$W"/*.out "$W/big.om" "$OUT/promtool-before" "$OUT/promtool-after"
say "== result: $([ $FAIL = 0 ] && echo every expectation met || echo SOME EXPECTATION NOT MET)"
exit $FAIL
