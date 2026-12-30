#!/usr/bin/env bash
# Helper functions for the AppScan on Cloud REST API (v4), used by the
# "AppScan Correlation Demo" workflow. Source this file, do not execute it.
# Requires: curl, jq. Env: ASOC_URL (e.g. https://cloud.appscan.com),
# ASOC_KEY, ASOC_SECRET.
set -euo pipefail

API="${ASOC_URL%/}/api/v4"

# Login with API key; exports ASOC_TOKEN (masked in GitHub logs).
asoc_login() {
  local t
  t=$(curl -sS -X POST "$API/Account/ApiKeyLogin" \
        -H 'Content-Type: application/json' -H 'Accept: application/json' \
        -d "$(jq -n --arg k "$ASOC_KEY" --arg s "$ASOC_SECRET" '{KeyId:$k,KeySecret:$s}')" \
      | jq -r '.Token // empty')
  [ -n "$t" ] || { echo "::error::AppScan login failed" >&2; return 1; }
  echo "::add-mask::$t"
  export ASOC_TOKEN="$t"
}

asoc_logout() {
  [ -n "${ASOC_TOKEN:-}" ] && curl -sS "$API/Account/Logout" -H "Authorization: Bearer $ASOC_TOKEN" >/dev/null || true
}

# Generic call: asoc METHOD PATH [JSON_BODY]. Fails on HTTP >= 400 and prints the body.
asoc() {
  local method=$1 path=$2 body=${3:-} out code
  out=$(mktemp)
  if [ -n "$body" ]; then
    code=$(curl -sS -o "$out" -w '%{http_code}' -X "$method" "$API$path" \
      -H "Authorization: Bearer $ASOC_TOKEN" -H 'Content-Type: application/json' -H 'Accept: application/json' -d "$body")
  else
    code=$(curl -sS -o "$out" -w '%{http_code}' -X "$method" "$API$path" \
      -H "Authorization: Bearer $ASOC_TOKEN" -H 'Accept: application/json')
  fi
  if [ "$code" -ge 400 ]; then
    echo "::error::$method $path -> HTTP $code" >&2; cat "$out" >&2; echo >&2; rm -f "$out"; return 1
  fi
  cat "$out"; rm -f "$out"
}

# Upload a file, print its FileId. $2 = optional fileType query parameter;
# ZIP files require it (SourceCodeArchive for DAST RapidFix source archives).
# Errors go to stderr so they stay visible when the caller captures stdout.
asoc_upload() {
  local f=$1 type=${2:-} q="" out code id
  [ -n "$type" ] && q="?fileType=$type"
  out=$(mktemp)
  code=$(curl -sS -o "$out" -w '%{http_code}' -X POST "$API/FileUpload$q" \
          -H "Authorization: Bearer $ASOC_TOKEN" -F "uploadedFile=@$f")
  id=$(jq -r '.FileId // empty' "$out" 2>/dev/null || true)
  if [ "$code" -ge 400 ] || [ -z "$id" ]; then
    echo "::error::Upload of $f failed (HTTP $code)" >&2; cat "$out" >&2; echo >&2; rm -f "$out"; return 1
  fi
  rm -f "$out"
  echo "Uploaded $(basename "$f") -> FileId $id" >&2
  echo "$id"
}

# Latest execution of a scan (JSON object).
# /Scans/{id}/Executions does not return RapidFixAnalysisStatus, so read
# LatestExecution from the Scans collection instead.
asoc_latest_exec() {
  asoc GET "/Scans?\$filter=Id%20eq%20$1" | jq '.Items[0].LatestExecution'
}

# Wait until the latest execution of scan $1 is Ready (scan finished).
# $2 = timeout in minutes. Fails if the execution fails.
asoc_wait_scan() {
  local scan=$1 max=$(( ${2:-240} * 60 )) waited=0 e st prog
  while :; do
    e=$(asoc_latest_exec "$scan")
    st=$(jq -r '.Status' <<<"$e"); prog=$(jq -r '.ExecutionProgress // ""' <<<"$e")
    echo "[$(date -u +%H:%M:%S)] scan $scan: Status=$st Progress=$prog"
    case "$st" in
      Ready) return 0 ;;
      Failed) echo "::error::Scan $scan failed: $(jq -r '.UserMessage // .ErrorMessage // ""' <<<"$e")"; return 1 ;;
    esac
    [ "$waited" -ge "$max" ] && { echo "::error::Timeout waiting for scan $scan"; return 1; }
    sleep 60; waited=$((waited+60))
  done
}

# Wait until RapidFix on the latest execution of scan $1 reaches a terminal state.
# Prints the final RapidFixAnalysisStatus. $2 = timeout in minutes.
asoc_wait_rapidfix() {
  local scan=$1 max=$(( ${2:-120} * 60 )) waited=0 rf
  while :; do
    rf=$(asoc_latest_exec "$scan" | jq -r '.RapidFixAnalysisStatus // "None"')
    echo "[$(date -u +%H:%M:%S)] scan $scan: RapidFixAnalysisStatus=$rf" >&2
    case "$rf" in
      None|null|Pending|InProgress|WaitingForOtherTechnology) ;;
      *) echo "$rf"; return 0 ;;
    esac
    [ "$waited" -ge "$max" ] && { echo "Timeout"; return 0; }
    sleep 60; waited=$((waited+60))
  done
}
