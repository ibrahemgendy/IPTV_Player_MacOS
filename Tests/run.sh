#!/bin/zsh
# Runs every test at once, each with its own fake server. Usage: Tests/run.sh SCRATCH_DIR [scenario...]
cd "${0:A:h}/.."; T=$1; shift; mkdir -p $T/out
S=("$@"); (( $#S )) || S=(api mp4 mkv live livets fallback episodes share limits strict dl dlplay cats subs night ui picture plain boost boost18 even facetime max change); PORT=18900; pids=()
for s in $S; do
  PORT=$((PORT+1))
  ( python3 Tests/fake_server.py $PORT $T/media & sv=$!; sleep 0.7; $T/T.app/Contents/MacOS/tests $s $PORT $T/out > $T/out/$s.log 2>&1 & t=$!
    for i in {1..95}; do kill -0 $t 2>/dev/null || break; sleep 1; done; kill $t 2>/dev/null && echo "TIMEOUT $s" >> $T/out/$s.log; kill $sv ) &
done; wait
for s in $S; do echo "== $s"; grep -E '^(  ok|  FAIL|PASS|FAILED|TIMEOUT)|[Cc]rash|Fatal' $T/out/$s.log; done
