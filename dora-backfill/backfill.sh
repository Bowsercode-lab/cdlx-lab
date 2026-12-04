#!/usr/bin/env bash
# backfill.sh: replay Datadog DORA deployment history into Coralogix, one time.
#
# For every historical deploy it runs the SAME report-deploy.sh that reports live deploys (in its
# DRY_RUN mode, unmodified), so lead time, stage times, batch size, PR count, rollback, revert,
# hotfix and remediation are computed by the same code. It then stamps each record with the
# deploy's own finish time and sends it to Coralogix.
#
# It never writes to GitHub: report-deploy.sh runs behind a read-only curl stand-in (shim/curl),
# which also answers the "previous deploy" lookup from the replayed history instead of the live
# deploy/<env>/<service> tag.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: backfill.sh (--input FILE | --datadog) --map FILE [options]

Input (one of):
  --input FILE        Datadog DORA deployments export: the JSON returned by
                      POST /api/v2/dora/deployments (one response, several responses, or a plain
                      array of deployment events)
  --datadog           Fetch the export from Datadog, paged. Needs DD_API_KEY and DD_APP_KEY
                      (permission dora_metrics_read) and DD_SITE (default datadoghq.com).
                      Use with --since and --until. Optional: --dd-query 'env:production'

Required:
  --map FILE          JSON: environment names and, per service, the monorepo folder
                      (see services.example.json)
  --until ISO8601     Send only deploys that finished BEFORE this time. Set it to the moment live
                      reporting started for the service, so no deploy is counted twice.
                      Required unless --dry-run

Options:
  --since ISO8601     Skip deploys that finished before this time. The last one before it is
                      still used as the "previous deploy" of the first one sent
  --dry-run           Compute and write every record to WORK/dry-run.ndjson. Send nothing
  --work DIR          Working folder: checkpoint, records, GitHub cache (default ./backfill-work).
                      Keep it between runs: it is what makes a second run skip what was sent
  --report-script F   Path to report-deploy.sh (default: ../../share/dora/report-deploy/report-deploy.sh
                      next to this script, or ./report-deploy.sh)
  --only REGEX        Only services whose name matches this regular expression
  --dd-query Q        Datadog search query for --datadog
  --dd-limit N        Datadog page size for --datadog (default 1000, the API maximum)
  -h, --help          This text

Environment:
  GH_TOKEN            GitHub token that can read the repository contents and pull requests
  CX_LOGS_URL         Coralogix REST endpoint, for example https://ingress.us2.coralogix.com/logs/v1/singles
  CX_API_KEY          Coralogix Send-Your-Data API key
  CX_APPLICATION      default cicd        CX_SUBSYSTEM   default deployments

Exit code: 0 = every deploy in range was computed (and sent, unless --dry-run); 1 = usage or
setup error; 2 = finished, but some deploys could not be computed (see WORK/errors.ndjson).
USAGE
}

die() { echo "backfill: $*" >&2; exit 1; }
note() { echo "backfill: $*" >&2; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INPUT=""; USE_DD=0; MAP=""; UNTIL=""; SINCE=""; DRY=0; WORK="./backfill-work"; REPORT=""; ONLY=""; DD_QUERY=""; DD_LIMIT=1000
while (( $# )); do
  case "$1" in
    --input) INPUT="${2:?}"; shift 2 ;;
    --datadog) USE_DD=1; shift ;;
    --map) MAP="${2:?}"; shift 2 ;;
    --until) UNTIL="${2:?}"; shift 2 ;;
    --since) SINCE="${2:?}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --work) WORK="${2:?}"; shift 2 ;;
    --report-script) REPORT="${2:?}"; shift 2 ;;
    --only) ONLY="${2:?}"; shift 2 ;;
    --dd-query) DD_QUERY="${2:?}"; shift 2 ;;
    --dd-limit) DD_LIMIT="${2:?}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

for tool in jq curl awk; do command -v "$tool" >/dev/null 2>&1 || die "${tool} is required"; done
REAL_CURL="$(command -v curl)"
[[ -n "$INPUT" || "$USE_DD" == 1 ]] || { usage >&2; die "give --input FILE or --datadog"; }
[[ -n "$INPUT" && "$USE_DD" == 1 ]] && die "give --input or --datadog, not both"
[[ -n "$MAP" && -r "$MAP" ]] || die "--map FILE is required and must be readable"
jq -e 'type == "object"' "$MAP" >/dev/null 2>&1 || die "--map file is not a JSON object"
if [[ -z "$REPORT" ]]; then
  for c in "$HERE/report-deploy.sh" "$HERE/../../share/dora/report-deploy/report-deploy.sh"; do
    [[ -r "$c" ]] && { REPORT="$c"; break; }
  done
fi
[[ -n "$REPORT" && -r "$REPORT" ]] || die "report-deploy.sh not found; pass --report-script"
[[ -x "$HERE/shim/curl" ]] || die "shim/curl is missing or not executable next to backfill.sh"
if [[ "$DRY" != 1 ]]; then
  [[ -n "$UNTIL" ]] || die "--until is required when sending (the time live reporting started)"
  [[ -n "${CX_LOGS_URL:-}" && -n "${CX_API_KEY:-}" ]] || die "CX_LOGS_URL and CX_API_KEY are required when sending"
fi
[[ -n "${GH_TOKEN:-}" ]] || note "GH_TOKEN is not set: GitHub allows only 60 requests an hour without a token"

# ISO 8601 (Z, numeric offset, optional fractional seconds) -> epoch seconds. Shared by every jq call.
# shellcheck disable=SC2016  # a jq program, not a shell expression
JQ_TIME='def to_epoch:
  if . == null or . == "" then null
  elif type == "number" then (if . > 100000000000 then (. / 1000 | floor) else floor end)
  else (capture("^(?<d>[0-9]{4}-[0-9]{2}-[0-9]{2})[Tt ](?<t>[0-9]{2}:[0-9]{2}:[0-9]{2})(?:[.][0-9]+)?(?<z>[Zz]|[+-][0-9]{2}:?[0-9]{2})?$") // null) as $m
    | if $m == null then null
      else (($m.d + "T" + $m.t + "Z") | fromdateiso8601) as $base
        | (if $m.z == null or ($m.z | ascii_downcase) == "z" then 0
           else ($m.z | gsub(":"; "")) as $o
             | (($o[1:3] | tonumber) * 3600 + ($o[3:5] | tonumber) * 60) * (if $o[0:1] == "-" then -1 else 1 end) end) as $off
        | $base - $off end
  end;
def iso: todateiso8601;'
to_epoch() { jq -rn --arg t "$1" "${JQ_TIME} \$t | to_epoch // empty"; }
UNTIL_E=""; SINCE_E=""
if [[ -n "$UNTIL" ]]; then UNTIL_E="$(to_epoch "$UNTIL")"; [[ -n "$UNTIL_E" ]] || die "--until is not an ISO 8601 time: $UNTIL"; fi
if [[ -n "$SINCE" ]]; then SINCE_E="$(to_epoch "$SINCE")"; [[ -n "$SINCE_E" ]] || die "--since is not an ISO 8601 time: $SINCE"; fi

mkdir -p "$WORK/records" "$WORK/cache"
WORK="$(cd "$WORK" && pwd)"
SENT="$WORK/sent.log"; ERRORS="$WORK/errors.ndjson"; DRYOUT="$WORK/dry-run.ndjson"; CALLS="$WORK/github-calls.log"
touch "$SENT"; : >"$ERRORS"; : >"$DRYOUT"
SECRETS="$(mktemp -d "$WORK/.secrets.XXXXXX")"; chmod 700 "$SECRETS"
trap 'rm -rf "$SECRETS"' EXIT
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }

# --- Datadog export, paged ------------------------------------------------------------------------------
# The list endpoint has no cursor (limit: default 10, maximum 1000). Pages are read oldest first; each
# next page starts at the finish time of the last event read, and events are de-duplicated by id.
dd_fetch() {
  : "${DD_API_KEY:?DD_API_KEY is required for --datadog}" "${DD_APP_KEY:?DD_APP_KEY is required for --datadog}"
  [[ -n "$SINCE" && -n "$UNTIL" ]] || die "--datadog needs --since and --until (the time range to export)"
  local base="${DD_API_URL:-https://api.${DD_SITE:-datadoghq.com}}" out="$WORK/datadog-export.json"
  local from page n total last pages=0 code
  from="$(jq -rn --argjson e "$SINCE_E" 'def iso: todateiso8601; $e | iso')"
  local to; to="$(jq -rn --argjson e "$UNTIL_E" 'def iso: todateiso8601; $e | iso')"
  printf 'DD-API-KEY: %s\nDD-APPLICATION-KEY: %s\n' "$DD_API_KEY" "$DD_APP_KEY" >"$SECRETS/dd.hdr"; chmod 600 "$SECRETS/dd.hdr"
  echo '[]' >"$out"
  while :; do
    pages=$((pages + 1)); page="$WORK/.dd-page.json"
    code="$(jq -cn --arg from "$from" --arg to "$to" --arg q "$DD_QUERY" --argjson limit "$DD_LIMIT" \
        '{data: {type: "dora_deployments_list_request",
                 attributes: ({from: $from, to: $to, limit: $limit, sort: "finished_at"} + (if $q == "" then {} else {query: $q} end))}}' \
      | "$REAL_CURL" -sS --max-time 120 -o "$page" -w '%{http_code}' -X POST "${base}/api/v2/dora/deployments" \
          -H "Content-Type: application/json" -H "Accept: application/json" -H @"$SECRETS/dd.hdr" --data-binary @-)" || code="000"
    if [[ "$code" == 429 || "$code" == 5* || "$code" == 000 ]]; then
      (( pages > 200 )) && die "Datadog keeps answering HTTP ${code}"
      note "Datadog answered HTTP ${code}; waiting 30 s"; sleep 30; continue
    fi
    [[ "$code" == 200 ]] || die "Datadog answered HTTP ${code}: $(jq -c '.errors // .' "$page" 2>/dev/null | head -c 300)"
    n="$(jq '.data | length' "$page")"
    jq -c --slurpfile p "$page" '. + $p[0].data | unique_by(.id)' "$out" >"$out.tmp" && mv "$out.tmp" "$out"
    total="$(jq 'length' "$out")"
    note "Datadog page ${pages}: ${n} events from ${from} (total ${total})"
    (( n < DD_LIMIT )) && break
    last="$(jq -r '[.data[].attributes | (.finished_at // .started_at)] | max' "$page")"
    [[ "$last" == "$from" ]] && die "Datadog returned ${DD_LIMIT} events with the same finish time (${last}); cannot page past it. Narrow --dd-query"
    from="$last"
    (( pages > 5000 )) && die "more than 5000 Datadog pages; narrow the time range"
  done
  rm -f "$WORK/.dd-page.json"
  note "Datadog export: ${total} deployment events in ${out}"
  INPUT="$out"
}
[[ "$USE_DD" == 1 ]] && dd_fetch
[[ -r "$INPUT" ]] || die "input file not readable: $INPUT"

# --- Normalize: one row per deploy, grouped by service, env and region, oldest first -----------------------
PLAN="$WORK/plan.ndjson"
jq -c -s --slurpfile map "$MAP" --arg only "$ONLY" "${JQ_TIME}"'
  ($map[0]) as $m
  | [ .[] | if type == "array" then .[] else . end | if (type == "object" and has("data")) then .data[] else . end ]
  | unique_by(.id // [.attributes.service, .attributes.env, .attributes.finished_at, .attributes.git.commit_sha])
  | map(.attributes as $a
      | ($m.services[$a.service] // {}) as $s | ($m.default // {}) as $d
      | (($a.finished_at // $a.started_at) | to_epoch) as $fin
      | (($a.started_at // $a.finished_at) | to_epoch) as $start
      | {id: (.id // ""), dd_service: $a.service,
         service: ($s.service // $a.service),
         env: ($m.envs[$a.env // ""] // $a.env // ""),
         region: ($s.region // ([($a.custom_tags // [])[] | select(startswith("region:")) | ltrimstr("region:")] | first) // ""),
         team: ($s.team // $a.team // $d.team // ""),
         version: ($a.version // ""),
         sha: ($a.git.commit_sha // ""),
         repo: ($s.repo // (($a.git.repository_id // $a.git.repository_url // "") | sub("^https?://"; "") | sub("^github[.]com/"; "") | sub("[.]git$"; "")) // ""),
         project_path: ($s.project_path // $d.project_path // ""),
         fin: $fin, start: (if $start == null or $fin == null or $start > $fin then $fin else $start end)}
      | select($only == "" or (.service | test($only))))
  | sort_by([.service, .env, .region, .fin, .id]) | .[]' "$INPUT" >"$PLAN" || die "could not read the Datadog export (is it the /api/v2/dora/deployments response?)"
TOTAL="$(wc -l <"$PLAN" | tr -d ' ')"
note "${TOTAL} deployment events in the export"

# --- Run the live script for one deploy, read-only -----------------------------------------------------------
# env -i: nothing from this shell (or from a GitHub Actions runner: GITHUB_RUN_ID, GITHUB_SHA ...) leaks in.
compute() {  # compute ROW_JSON OUT_FILE ; uses TAG_SHA RUNNING_SHA PREV_FIN
  local row="$1" out="$2" raw="$WORK/.raw.out" rc=0
  env -i PATH="$HERE/shim:$PATH" HOME="${HOME:-/tmp}" \
    BF_REAL_CURL="$REAL_CURL" BF_CACHE_DIR="$WORK/cache" BF_CALL_LOG="$CALLS" \
    BF_MAX_TRIES="${BF_MAX_TRIES:-8}" BF_MAX_WAIT="${BF_MAX_WAIT:-3900}" \
    BF_TAG_SHA="$TAG_SHA" BF_RUNNING_SHA="$RUNNING_SHA" BF_PREV_FINISHED_AT="$PREV_FIN" \
    GH_TOKEN="${GH_TOKEN:-}" GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}" GITHUB_SERVER_URL="${GITHUB_SERVER_URL:-https://github.com}" \
    SERVICE="$(jq -r '.service' <<<"$row")" TEAM="$(jq -r '.team' <<<"$row")" PROJECT_PATH="$(jq -r '.project_path' <<<"$row")" \
    DEPLOY_ENV="$(jq -r '.env' <<<"$row")" DEPLOY_REGION="$(jq -r '.region' <<<"$row")" DEPLOY_STATUS=success \
    GITHUB_REPOSITORY="$(jq -r '.repo' <<<"$row")" GITHUB_SHA="$(jq -r '.sha' <<<"$row")" VERSION="$(jq -r '.version' <<<"$row")" \
    DEPLOY_STARTED_AT="$(jq -r '.start | todateiso8601' <<<"$row")" DEPLOY_FINISHED_AT="$(jq -r '.fin | todateiso8601' <<<"$row")" \
    MAX_COMMITS="${MAX_COMMITS:-3000}" CX_APPLICATION="${CX_APPLICATION:-cicd}" CX_SUBSYSTEM="${CX_SUBSYSTEM:-deployments}" DRY_RUN=1 \
    bash "$REPORT" >"$raw" 2>"$WORK/.raw.err" || rc=$?
  if (( rc != 0 )); then return "$rc"; fi
  # The script prints notices (warnings) and then the records as one pretty-printed JSON array.
  awk 'f || /^\[$/ {f = 1; next} {print}' "$raw" | sed 's/^::warning:://' | sed 's/^/  report-deploy: /' >&2
  awk 'f || /^\[$/ {f = 1; print}' "$raw" >"$WORK/.raw.json"
  jq -e 'type == "array" and length > 0 and .[0].dora.event_type == "deployment"' "$WORK/.raw.json" >/dev/null 2>&1 || return 90
  # Backfill-only fields. Nothing computed by report-deploy.sh is changed, except run_url: history has no
  # workflow run to link to, so it points at the deployed commit.
  jq -c --arg id "$BFID" --arg ddid "$(jq -r '.id' <<<"$row")" --arg url "${GITHUB_SERVER_URL:-https://github.com}/$(jq -r '.repo' <<<"$row")/commit/$(jq -r '.sha' <<<"$row")" \
    'map(.dora += {source: "backfill", backfill_id: $id, datadog_event_id: (if $ddid == "" then null else $ddid end), run_url: $url}
         | if .github then .github.workflow_run.html_url = $url else . end)' "$WORK/.raw.json" >"$out.tmp" && mv "$out.tmp" "$out"
}

send() {  # send RECORDS_FILE EPOCH_SECONDS ; Coralogix REST singles, each entry stamped with the deploy finish time (ms)
  local file="$1" fin="$2" code try=0 wait_s=5
  printf 'Authorization: Bearer %s\n' "$CX_API_KEY" >"$SECRETS/cx.hdr"; chmod 600 "$SECRETS/cx.hdr"
  while :; do
    try=$((try + 1))
    code="$(envelope "$file" "$fin" | jq -cs '.' \
      | "$REAL_CURL" -sS --max-time 60 -o "$WORK/.send.out" -w '%{http_code}' -X POST "$CX_LOGS_URL" \
          -H "Content-Type: application/json" -H @"$SECRETS/cx.hdr" --data-binary @-)" || code="000"
    [[ "$code" == 2* ]] && return 0
    if [[ "$code" == 429 || "$code" == 5* || "$code" == 000 ]] && (( try < 6 )); then
      note "Coralogix answered HTTP ${code}; retry ${try}/5 in ${wait_s} s"; sleep "$wait_s"; wait_s=$((wait_s * 2)); continue
    fi
    note "Coralogix answered HTTP ${code}: $(head -c 300 "$WORK/.send.out" 2>/dev/null)"; return 1
  done
}
envelope() {  # one singles entry per line
  jq -c --arg app "${CX_APPLICATION:-cicd}" --arg sub "${CX_SUBSYSTEM:-deployments}" --argjson fin "$2" \
    '.[] | {applicationName: $app, subsystemName: $sub, severity: 3, timestamp: ($fin * 1000), text: (. | tojson)}' "$1"
}

# --- Replay ---------------------------------------------------------------------------------------------------
n_dep=0; n_chg=0; n_sent=0; n_already=0; n_until=0; n_since=0; n_err=0; n_skip=0; n_bytes=0; i=0
KEY=""; TAG_SHA=""; RUNNING_SHA=""; PREV_FIN=""
fail_row() {  # fail_row ROW REASON
  n_err=$((n_err + 1)); note "  NOT computed: $2"
  jq -c --arg reason "$2" '{service, env, region, sha, finished_at: (.fin | todateiso8601?), id, reason: $reason}' <<<"$1" >>"$ERRORS"
}
while IFS= read -r row; do
  i=$((i + 1))
  key="$(jq -r '[.service, .env, .region] | join("|")' <<<"$row")"
  if [[ "$key" != "$KEY" ]]; then KEY="$key"; TAG_SHA=""; RUNNING_SHA=""; PREV_FIN=""; fi
  sha="$(jq -r '.sha' <<<"$row")"; fin="$(jq -r '.fin // empty' <<<"$row")"
  label="$(jq -r '"\(.service) \(.env)\(if .region != "" then " " + .region else "" end) \(.sha[0:12]) \(.fin | todateiso8601? // "no time")"' <<<"$row")"
  if [[ -z "$fin" ]]; then n_skip=$((n_skip + 1)); fail_row "$row" "no started_at or finished_at"; continue; fi
  if [[ ! "$sha" =~ ^[0-9a-fA-F]{40}$ ]]; then n_skip=$((n_skip + 1)); fail_row "$row" "no git commit SHA on the Datadog event"; continue; fi
  if [[ -z "$(jq -r '.repo' <<<"$row")" || -z "$(jq -r '.project_path' <<<"$row")" || -z "$(jq -r '.env' <<<"$row")" ]]; then
    n_skip=$((n_skip + 1)); fail_row "$row" "no repo, env or project_path (add the service to the --map file)"; continue
  fi
  if [[ -n "$UNTIL_E" ]] && (( fin >= UNTIL_E )); then n_until=$((n_until + 1)); continue; fi
  if [[ -n "$SINCE_E" ]] && (( fin < SINCE_E )); then
    n_since=$((n_since + 1)); TAG_SHA="$sha"; RUNNING_SHA="$sha"; PREV_FIN="$(jq -r '.fin | todateiso8601' <<<"$row")"; continue
  fi
  BFID="$(printf '%s|%s|%s' "$key" "$sha" "$fin" | sha256 | cut -c1-20)"
  rec="$WORK/records/${BFID}.json"
  echo "[${i}/${TOTAL}] ${label}" >&2
  if [[ -s "$rec" && "$(jq -r '.[0].dora.previous_sha' "$rec" 2>/dev/null)" == "$TAG_SHA" ]]; then
    :   # computed by an earlier run against the same previous deploy
  else
    if grep -qx "$BFID" "$SENT" && [[ -s "$rec" ]]; then
      note "  WARNING: this deploy was already sent, computed against a different previous deploy. It is not sent again."
    else
      rc=0; compute "$row" "$rec" || rc=$?
      if (( rc != 0 )); then fail_row "$row" "report-deploy.sh failed (exit ${rc}): $(tr '\n' ' ' <"$WORK/.raw.err" | tail -c 300)"; continue; fi
    fi
  fi
  cmp="$(jq -r '.[0].dora.compare' "$rec")"; chg=$(( $(jq 'length' "$rec") - 1 ))
  n_dep=$((n_dep + 1)); n_chg=$((n_chg + chg))
  n_bytes=$(( n_bytes + $(envelope "$rec" "$fin" | wc -c) ))
  note "  compare=${cmp} batch=$(jq -r '.[0].dora.batch_size' "$rec") prs=${chg} remediation=$(jq -r '.[0].dora.remediation' "$rec")"
  # Same bookkeeping as the live deploy tag: a rollback leaves the tag on the newer commit and records what is live.
  if [[ "$cmp" == behind ]]; then
    RUNNING_SHA="$sha"; PREV_FIN="${PREV_FIN:-$(jq -r '.fin | todateiso8601' <<<"$row")}"
  else
    TAG_SHA="$sha"; RUNNING_SHA="$sha"; PREV_FIN="$(jq -r '.fin | todateiso8601' <<<"$row")"
  fi
  if [[ "$DRY" == 1 ]]; then envelope "$rec" "$fin" >>"$DRYOUT"; continue; fi
  if grep -qx "$BFID" "$SENT"; then n_already=$((n_already + 1)); note "  already sent, skipped"; continue; fi
  if send "$rec" "$fin"; then echo "$BFID" >>"$SENT"; n_sent=$((n_sent + 1))
  else die "send failed at ${label}. Nothing after it was sent. Fix the cause and run the same command again: it resumes here."; fi
done <"$PLAN"

gh_calls=0; [[ -f "$CALLS" ]] && gh_calls="$(grep -c "$(printf '\thttp_')" "$CALLS" || true)"
jq -n --argjson events "$TOTAL" --argjson dep "$n_dep" --argjson chg "$n_chg" --argjson sent "$n_sent" --argjson already "$n_already" \
  --argjson until "$n_until" --argjson since "$n_since" --argjson err "$n_err" --argjson bytes "$n_bytes" --argjson calls "$gh_calls" --argjson dry "$DRY" \
  '{mode: (if $dry == 1 then "dry-run" else "send" end), datadog_events: $events, deployment_records: $dep, change_records: $chg,
    records_total: ($dep + $chg), deploys_sent_this_run: $sent, deploys_already_sent: $already,
    skipped_at_or_after_until: $until, skipped_before_since: $since, not_computed: $err,
    payload_bytes: $bytes, github_requests_all_runs: $calls}' | tee "$WORK/summary.json"
if (( n_err > 0 )); then note "${n_err} deploy(s) not computed: see ${ERRORS}"; exit 2; fi
