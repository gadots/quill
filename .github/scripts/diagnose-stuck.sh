#!/usr/bin/env bash
# Print what a recording that never got going was doing, since a hosted
# runner's artifacts are the only other trace. Usage: PID ROOT LOGPREFIX
pid="$1" root="$2" prefix="$3"
echo "--- stdout"; cat "$prefix.out" 2>/dev/null
echo "--- stderr"; cat "$prefix.err" 2>/dev/null
echo "--- session root"; ls -laR "$root" 2>/dev/null
if kill -0 "$pid" 2>/dev/null; then
  echo "--- still running; main-thread stack"
  sample "$pid" 2 -mayDie 2>/dev/null | sed -n '/Call graph/,/Total number in stack/p' | head -80
  kill -9 "$pid" 2>/dev/null
else
  wait "$pid" 2>/dev/null; echo "--- exited with code $?"
fi
echo "--- TCC log (last 2 min)"
log show --last 2m --style compact --predicate 'subsystem == "com.apple.TCC"' 2>/dev/null | grep -iE 'quill|AudioCapture|Microphone' | tail -30
echo "--- coreaudiod log (last 2 min)"
log show --last 2m --style compact --predicate 'process == "coreaudiod"' 2>/dev/null | grep -iE 'tap|aggregate|quill|error' | tail -30
