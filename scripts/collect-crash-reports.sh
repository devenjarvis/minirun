#!/bin/bash
# Copies minirun's crash reports into ci-logs/crashes. macOS writes a report some time after the
# crash, and on a loaded runner that's later than the failure step runs, so when a log in ci-logs/
# shows a crash this waits for the report (up to MINIRUN_CRASH_WAIT seconds, default 60).
set -uo pipefail
reports="$HOME/Library/Logs/DiagnosticReports"
found() { compgen -G "$reports/minirun*.ips" > /dev/null; }

if grep -qsE 'Segmentation fault|Bus error|Trace/BPT trap|Abort trap|Illegal instruction' ci-logs/*.log; then
  deadline=$((SECONDS + ${MINIRUN_CRASH_WAIT:-60}))
  until found || (( SECONDS >= deadline )); do sleep 1; done
  if found; then
    sleep 2   # let it finish writing
  else
    echo "::warning::minirun crashed, but macOS wrote no crash report in time."
  fi
fi
if found; then
  mkdir -p ci-logs/crashes
  cp "$reports"/minirun*.ips ci-logs/crashes/
  echo "Saved $(ls ci-logs/crashes | wc -l | tr -d ' ') crash report(s)."
fi
exit 0
