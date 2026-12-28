#!/usr/bin/env bash
# The independent check. Two plain HTTPS requests to the Messages API: no tools, no client
# program, no stored key, and nothing that can write. The job proves who it is with GitHub's
# own identity token; Anthropic swaps that for a short-lived token only if the federation rule
# matches this project, this environment and this exact version.
#
# Note for reviewers: raw HTTP is deliberate here. This is a shell job that must install nothing.
set -euo pipefail
ROOT="$1"
W="$2"
CHECKS="$ROOT/control/checks"
CONTROL="$ROOT/control"
API="https://api.anthropic.com"
py() { /usr/bin/python3 -I "$@"; }
fail() { echo "STOP review: $1"; exit 1; }

source "$CHECKS/gitio.sh"
mkdir -p "$W"

# 1. Missing controls stop the job.
[[ "${ANTHROPIC_FEDERATION_RULE_ID:-}" =~ ^fdrl_[A-Za-z0-9_-]{4,100}$ ]] || fail "REVIEWER_NOT_SET_UP (no federation rule id)"
[[ "${ANTHROPIC_ORGANIZATION_ID:-}" =~ ^[0-9a-f-]{36}$ ]] || fail "REVIEWER_NOT_SET_UP (no organization id)"
if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
  fail "REVIEWER_NOT_SET_UP (this job was given no identity)"
fi
: "${NONCE:?}" "${MANIFEST:?}" "${CANDIDATE_B64:?}" "${CANDIDATE_SHA256:?}" "${CHECK_EVIDENCE_B64:?}"

# 2. The exact file and its test results, as data.
printf '%s' "$CANDIDATE_B64" | base64 -d > "$W/candidate.py"
printf '%s  %s\n' "$CANDIDATE_SHA256" "$W/candidate.py" | sha256sum --check --status \
  || fail "the file handed to the checker is not the file that was tested"
printf '%s' "$CHECK_EVIDENCE_B64" | base64 -d > "$W/check.json"

# 3. Identity: one token from GitHub, exchanged once.
jwt="$(oidc_token "$API" | jq -r '.value // empty')" || fail "GitHub did not issue an identity token"
[ -n "$jwt" ] || fail "GitHub did not issue an identity token"
echo "::add-mask::$jwt"
exchange() {
  JWT="$jwt" RULE="$ANTHROPIC_FEDERATION_RULE_ID" ORG="$ANTHROPIC_ORGANIZATION_ID" jq -n \
    '{grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: env.JWT, federation_rule_id: env.RULE, organization_id: env.ORG}' \
    | curl -sS --max-time 60 -w '\n%{http_code}' -X POST "$API/v1/oauth/token" \
        -H 'content-type: application/json' --data-binary @-
}
reply="$(exchange)" || fail "the identity exchange could not be sent"
status="${reply##*$'\n'}"
if [ "$status" != "200" ]; then
  why="$(jq -r '(.error.type? // .error? // "") | tostring' <<<"${reply%$'\n'*}" 2>/dev/null | tr -cd 'A-Za-z0-9_ .-' | cut -c1-120 || true)"
  fail "Anthropic refused the identity exchange (status $status ${why:-no reason given}). The full reason is on the Console authentication history page."
fi
ACCESS_TOKEN="$(jq -r '.access_token // empty' <<<"${reply%$'\n'*}")"
unset reply jwt
[ -n "$ACCESS_TOKEN" ] || fail "the identity exchange returned no token"
echo "::add-mask::$ACCESS_TOKEN"

post_message() {   # $1 = request file, $2 = file for the reply. Prints the HTTP status.
  curl -sS --max-time 900 -o "$2" -w '%{http_code}' -X POST "$API/v1/messages" \
    -H 'anthropic-version: 2026-10-21' -H 'content-type: application/json' \
    --config - --data-binary "@$1" <<EOF
header = "authorization: Bearer ${ACCESS_TOKEN}"
EOF
}

send() {           # $1 = 1 or 2. Other arguments go to review.py. At most three sends.
  local n="$1" try status rc
  shift
  for try in 1 2 3; do
    status="$(post_message "$W/request$n.json" "$W/response$n.json" || true)"
    set +e
    py "$CHECKS/review.py" "check$n" --control "$CONTROL" --request "$W/request$n.json" \
      --response "$W/response$n.json" --http-status "$status" --out "$W/call$n.json" "$@"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then return 0; fi
    if [ "$rc" -ne 75 ]; then return 1; fi
    if [ "$try" -lt 3 ]; then sleep $((try * 20)); fi
  done
  echo "review: still no usable reply after three sends"
  return 1
}

# 4. Call 1: what does the objective require? (No file, no tests.)
py "$CHECKS/review.py" request1 --control "$CONTROL" --out "$W/request1.json"
send 1 || fail "call 1 gave no usable reply"

# 5. Call 2, only if the checker reads the objective the same way as the fixed tests.
if [ "$(jq -r '.agree' "$W/call1.json")" = "true" ]; then
  py "$CHECKS/review.py" request2 --control "$CONTROL" --candidate "$W/candidate.py" \
    --check-evidence "$W/check.json" --out "$W/request2.json"
  send 2 --candidate "$W/candidate.py" --nonce "$NONCE" --manifest "$MANIFEST" || fail "call 2 gave no usable reply"
fi

py "$CHECKS/review.py" outputs --call1 "$W/call1.json" --call2 "$W/call2.json"
