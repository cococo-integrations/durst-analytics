#!/usr/bin/env bash
# Backfill each printer's status for a range of UTC days through the
# sync_status Action, following its next_after cursor until the printer is
# done, paced so the API key's other users keep their share.
#
#   backfill-status.sh FROM_DATE TO_DATE PRINTERS_CSV [PAUSE_SECONDS]
#
# PRINTERS_CSV has a header and a durst_id column (as durst-printers.csv).
# Each call reads up to requests_per_minute - 1 pages of 100 events and
# stops; the next call carries on from its cursor. Calls are PAUSE_SECONDS
# apart (default 20), on top of the scheduled sync's own requests.
#
# Safe to run again: events Cococo already has are skipped. Each call is
# logged as a tab-separated line with its duration. A printer that fails
# three calls in a row is left for later and written to the retry file,
# to run again with RETRY_FILE=... .
#
# DRY_RUN=1 prints the printers without calling anything.
set -euo pipefail

if [[ $# -lt 3 ]]; then
  sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
fi

from=$1 to=$2 csv=$3 pause=${4:-20}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
log=${LOG_FILE:-backfill-status-$stamp.tsv}
retry=${RETRY_OUT:-backfill-status-$stamp.retry}

now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }

printers() {
  python3 -I -c '
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1], newline="")))
if not rows or "durst_id" not in rows[0]: sys.exit("no durst_id column in " + sys.argv[1])
for r in rows:
    if r["durst_id"].strip(): print(r["durst_id"].strip())
' "$csv"
}

if [[ -n ${RETRY_FILE:-} ]]; then list=$(cat "$RETRY_FILE"); else list=$(printers); fi
total=$(printf '%s\n' "$list" | grep -c .)

if [[ -n ${DRY_RUN:-} ]]; then
  n=0
  for p in $list; do n=$((n + 1)); echo "[$n/$total] cococo durst sync-status $from $to $p"; done
  exit 0
fi

printf 'printer\tcall\tseconds\texit\tresult\n' > "$log"
: > "$retry"
n=0
for printer in $list; do
  n=$((n + 1))
  after="" calls=0 failures=0 written=0
  while :; do
    calls=$((calls + 1))
    args=("$from" "$to" "$printer")
    [[ -n $after ]] && args+=("after=$after")
    start=$(now)
    set +e
    out=$(cococo durst sync-status "${args[@]}" 2>&1)
    code=$?
    set -e
    secs=$(perl -e "printf '%.1f', $(now) - $start")
    printf '%s\t%s\t%s\t%s\t%s\n' "$printer" "$calls" "$secs" "$code" "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-500)" >> "$log"

    events=$(printf '%s' "$out" | grep -o -E '"events":[0-9]+' | head -1 | cut -d: -f2 || true)
    written=$((written + ${events:-0}))
    next=$(printf '%s' "$out" | grep -o -E '"next_after":"[^"]+"' | head -1 | cut -d'"' -f4 || true)
    counts=$(printf '%s' "$out" | grep -o -E '"(rows|events|skipped|folded|failed)":[0-9]+' | tr '\n' ' ' || true)
    echo "[$n/$total] $printer call $calls ${secs}s exit=$code $counts"
    [[ $code -ne 0 && -z $counts ]] && echo "  $(printf '%s' "$out" | tail -1 | cut -c1-300)"
    if printf '%s' "$out" | grep -q 'not approved'; then
      echo "The durst plugin needs approving (cococo plugin approve durst); stopping."
      exit 1
    fi

    if [[ $code -eq 0 ]]; then
      break                                   # finished this printer
    elif [[ -n $next ]]; then
      after=$next failures=0                  # stopped early: carry on from its page
    elif printf '%s' "$out" | grep -q 'has no work centre'; then
      echo "  $printer has no work centre; skipped"
      break
    else
      failures=$((failures + 1))              # refused or failed: try the same page again
      if [[ $failures -ge 3 ]]; then
        echo "  $printer failed 3 times; left for later"
        echo "$printer" >> "$retry"
        break
      fi
    fi
    sleep "$pause"
  done
  echo "  $printer: $written events recorded in $calls calls"
  [[ $n -lt $total ]] && sleep "$pause"
done

echo "Log: $log"
left=$(grep -c . "$retry" || true)
if [[ $left -gt 0 ]]; then
  echo "$left printers to run again: RETRY_FILE=$retry $0 $from $to $csv $pause"
else
  echo "All $total printers finished."
  rm -f "$retry"
fi
