#!/usr/bin/env bash
# Capture everything Durst Analytics holds for one printer, over one time
# range, as a canonical data set on disk.
#
#   scripts/capture-printer.sh PRINTER_ID FROM TO [OUT_DIR]
#
# Run it from the project that installs this module, with the durst plugin
# approved. FROM and TO are ISO-8601 times (2026-12-01T00:00:00Z).
#
# Each request goes through the dump_endpoint Action (via the plugin's
# dump-endpoint --meta): one Durst request, one page. Endpoints an earlier run
# captured completely are skipped, so a rerun spends no requests on them.
# The API key is often shared with the customer's own use of the API, so this stays
# well inside Durst's limits (5/s, 60/min, one at a time):
#   - requests are SPACING seconds apart (default 2: at most 30 a minute);
#   - each paged endpoint reads at most MAX_PAGES pages (default 5);
#   - it waits for the window to reset when RateLimit-Remaining runs low, and
#     stops at the first refusal (429) rather than retrying.
#
# Writes OUT_DIR/<endpoint>.json (or <endpoint>.<page>.json when paged), the
# body exactly as Durst sent it, and OUT_DIR/requests.jsonl: one line per
# request with its status and rate-limit headers, as evidence for planning
# the sync's request budget.
set -euo pipefail

if [[ $# -lt 3 ]]; then
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
fi

printer=$1 from=$2 to=$3
out=${4:-tmp/durst/$printer}
spacing=${SPACING:-2}
max_pages=${MAX_PAGES:-5}
low_water=${LOW_WATER:-10}

[[ $printer =~ ^[A-Za-z0-9_-]+$ ]] || { echo "Not a Durst printer ID: $printer" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }
mkdir -p "$out"
log="$out/requests.jsonl"
requests=0

# One dump_endpoint call through `cococo durst dump-endpoint --meta`, which
# prints a JSON line of status and rate-limit headers, then the body exactly
# as Durst sent it. Sets next_after to the body's next cursor, if any.
# Not run in a subshell, so the request count and spacing hold.
next_after=""
fetch() {
  local endpoint=$1 page=$2 file output meta status body
  shift 2
  next_after=""
  if (( requests > 0 )); then sleep "$spacing"; fi
  requests=$((requests + 1))

  # A non-2xx answer exits non-zero after printing; judge by the status line.
  output=$(cococo durst dump-endpoint --meta "$endpoint" "$printer" "$@") || true
  meta=$(head -n 1 <<<"$output")
  if ! status=$(jq -er '.status' <<<"$meta" 2>/dev/null); then
    echo "Stopped at $endpoint page $page before Durst answered; see the error above. Not retrying." >&2
    exit 1
  fi
  body=$(tail -n +2 <<<"$output")
  if [[ $status == 200 ]]; then
    next_after=$(jq -r '.cursors.after // empty' <<<"$body" 2>/dev/null || true)
  fi
  jq -c --arg endpoint "$endpoint" --argjson page "$page" --arg at "$(date -u +%FT%TZ)" \
    --argjson bytes "${#body}" --arg next "$next_after" \
    '{at: $at, endpoint: $endpoint, page: $page, status: .status, bytes: $bytes, next: $next, rate: .rate}' \
    <<<"$meta" >>"$log"

  file="$out/$endpoint.json"
  if (( page > 1 )) || [[ -n $next_after ]]; then file="$out/$endpoint.$page.json"; fi
  # Pretty-print valid JSON for reading; keep anything else byte for byte.
  if jq . <<<"$body" >"$file" 2>/dev/null; then :; else printf '%s' "$body" >"$file"; fi
  echo "  $endpoint page $page: HTTP $status, ${#body} bytes -> $file" >&2

  if [[ $status == 429 ]]; then
    echo "Durst refused the request (429). Stopping; the key may be shared." >&2
    exit 1
  fi
  local remaining reset now
  remaining=$(jq -r '.rate["ratelimit-remaining"] // empty' <<<"$meta")
  reset=$(jq -r '.rate["ratelimit-reset"] // empty' <<<"$meta")
  if [[ -n $remaining && -n $reset && $remaining -le $low_water ]]; then
    now=$(date +%s)
    if (( reset > now )); then
      echo "  $remaining requests left in Durst's window; waiting $((reset - now + 1))s." >&2
      sleep $((reset - now + 1))
    fi
  fi
}

# True when an earlier run captured every page of this endpoint: its last
# logged request succeeded with no further cursor.
captured() {
  [[ -f $log ]] && jq -se --arg e "$1" \
    '[.[] | select(.endpoint == $e)] | last | . != null and .status == 200 and .next == ""' \
    "$log" >/dev/null 2>&1
}

single() {
  if captured "$1"; then echo "  $1: already captured" >&2; return; fi
  fetch "$1" 1
}

paged() {
  local endpoint=$1 ranged=$2 page=1 after=""
  if captured "$endpoint"; then echo "  $endpoint: already captured" >&2; return; fi
  while :; do
    local args=()
    if [[ $ranged == true ]]; then args+=("from=$from" "to=$to"); fi
    if [[ -n $after ]]; then args+=("after=$after"); fi
    fetch "$endpoint" "$page" ${args[@]+"${args[@]}"}
    after=$next_after
    [[ -z $after ]] && break
    if (( page >= max_pages )); then
      echo "  $endpoint: stopped after $max_pages pages; more remain (raise MAX_PAGES or narrow the range)." >&2
      break
    fi
    page=$((page + 1))
  done
}

echo "Capturing $printer from $from to $to into $out" >&2
single printer
single status
paged substrates false
for endpoint in messages kpis jobs ink-batches events; do
  paged "$endpoint" true
done
echo "Done: $requests requests. Request log: $log" >&2
