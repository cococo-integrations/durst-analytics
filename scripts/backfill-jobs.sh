#!/usr/bin/env bash
# Backfill production reports one printer and one UTC day at a time through
# the sync_jobs Action, paced so the API key's other users keep their share.
#
#   backfill-jobs.sh FROM_DATE TO_DATE PRINTERS_CSV [PAUSE_SECONDS]
#
# PRINTERS_CSV has a header and a durst_id column (as durst-printers.csv).
# Each call is capped at the instance's requests_per_minute Durst requests:
# one lists the printers, the rest read pages of up to 100 jobs, so one
# printer-day fits where a longer range might not. Calls are PAUSE_SECONDS
# apart (default 20), on top of the scheduled sync's own requests.
#
# Safe to run again: a report Durst already sent is recognised by its source
# identity. A printer-day with more pages than one call can read is carried
# on from where each call stopped (next_after). Each call is logged as a
# tab-separated line with its duration; a printer-day that fails three
# calls in a row is listed at the end and written to the retry file, to run
# again with RETRY_FILE=... .
#
# DRY_RUN=1 prints the calls without making them.
set -euo pipefail

if [[ $# -lt 3 ]]; then
  sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
fi

from=$1 to=$2 csv=$3 pause=${4:-20}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
log=${LOG_FILE:-backfill-jobs-$stamp.tsv}
retry=${RETRY_OUT:-backfill-jobs-$stamp.retry}

now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }

# The days from FROM_DATE to TO_DATE inclusive.
days() {
  python3 -I -c '
import datetime, sys
d = datetime.date.fromisoformat(sys.argv[1]); end = datetime.date.fromisoformat(sys.argv[2])
if d > end: sys.exit("FROM_DATE is after TO_DATE")
while d <= end:
    print(d.isoformat()); d += datetime.timedelta(days=1)
' "$from" "$to"
}

# The durst_id column of the CSV.
printers() {
  python3 -I -c '
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1], newline="")))
if not rows or "durst_id" not in rows[0]: sys.exit("no durst_id column in " + sys.argv[1])
for r in rows:
    if r["durst_id"].strip(): print(r["durst_id"].strip())
' "$csv"
}

if [[ -n ${RETRY_FILE:-} ]]; then
  pairs=$(cat "$RETRY_FILE")
else
  pairs=$(for d in $(days); do for p in $(printers); do echo "$p $d"; done; done)
fi
total=$(printf '%s\n' "$pairs" | grep -c .)

if [[ -z ${DRY_RUN:-} ]]; then
  printf 'printer\tday\tseconds\texit\tresult\n' > "$log"
  : > "$retry"
fi
n=0
while read -r printer day; do
  [[ -z $printer ]] && continue
  n=$((n + 1))
  if [[ -n ${DRY_RUN:-} ]]; then
    echo "[$n/$total] cococo durst sync-jobs $day $day $printer"
    continue
  fi
  # One printer-day; a call that stops early with next_after is carried on
  # from that page, and one that fails three times in a row is left for later.
  after="" calls=0 failures=0
  while :; do
    calls=$((calls + 1))
    args=("$day" "$day" "$printer")
    [[ -n $after ]] && args+=("after=$after")
    start=$(now)
    set +e
    out=$(cococo durst sync-jobs "${args[@]}" 2>&1)
    code=$?
    set -e
    secs=$(perl -e "printf '%.1f', $(now) - $start")
    # The result is the first line; a stop or failure message follows it.
    result=$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-400)
    printf '%s\t%s\t%s\t%s\t%s\n' "$printer" "$day" "$secs" "$code" "$result" >> "$log"
    counts=$(printf '%s' "$out" | grep -o -E '"(rows|written|conflicts|failed)":[0-9]+' | tr '\n' ' ' || true)
    next=$(printf '%s' "$out" | grep -o -E '"next_after":"[^"]+"' | head -1 | cut -d'"' -f4 || true)
    echo "[$n/$total] $printer $day call $calls ${secs}s exit=$code $counts"
    # Without a result there is only the CLI's message: show it.
    [[ $code -ne 0 && -z $counts ]] && echo "  $(printf '%s' "$out" | tail -1 | cut -c1-300)"
    if printf '%s' "$out" | grep -q 'not approved'; then
      # This call and every one not yet made, to run again once approved.
      printf '%s\n' "$pairs" | sed -n "${n},\$p" | grep . >> "$retry"
      echo "The durst plugin needs approving (cococo plugin approve durst); stopping."
      echo "To carry on afterwards: RETRY_FILE=$retry $0 $from $to $csv $pause"
      exit 1
    fi
    if [[ $code -eq 0 ]]; then
      break
    elif [[ -n $next ]]; then
      after=$next failures=0
    else
      failures=$((failures + 1))
      if [[ $failures -ge 3 ]]; then
        echo "$printer $day" >> "$retry"
        break
      fi
    fi
    sleep "$pause"
  done
  [[ $n -lt $total ]] && sleep "$pause"
done <<< "$pairs"

if [[ -n ${DRY_RUN:-} ]]; then exit 0; fi
left=$(grep -c . "$retry" || true)
echo "Log: $log"
if [[ $left -gt 0 ]]; then
  echo "$left calls to run again: RETRY_FILE=$retry $0 $from $to $csv $pause"
else
  echo "All $total calls finished."
  rm -f "$retry"
fi
