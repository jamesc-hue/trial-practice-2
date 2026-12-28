#!/usr/bin/env bash
# Checks the owner starts by hand. Dummy values only: no AI, no credential, no real secret.
#   install-check    the three record branches start exactly as reviewed
#   notice-test      one test notice, to see whether it reaches the phone, once, with no email
#   timing-first     write a new dummy value after a pause    } together these show that work
#   timing-second    started during the pause; must read it   } already queued gets a refreshed value
#   identity-claims  print the identity GitHub gives the reviewer job (never the token itself)
#   clear-halt       remove a halt, after the owner has read why it was set
set -euo pipefail
ROOT="$1"
MODE="$2"
CHECKS="$ROOT/control/checks"
source "$CHECKS/gitio.sh"
py() { /usr/bin/python3 -I "$@"; }
DUMMY_KEY="dummy-key-not-a-secret"
W="$RUNNER_TEMP/owner-checks"
mkdir -p "$W"

case "$MODE" in
  install-check)
    git_auth
    git ls-remote --heads "https://github.com/${GITHUB_REPOSITORY}.git" > "$W/heads.txt"
    py "$CHECKS/controller.py" install-check --limits "$ROOT/control/limits.json" --heads "$W/heads.txt"
    ;;
  notice-test)
    RUN_REF="$GITHUB_RUN_ID" TITLE="[trial] run $GITHUB_RUN_ID | TEST: this is only a test notice" \
      BODY_B64="$(printf 'TEST ONLY. If this reached your phone once, and no email came, notices work. Nothing was run.' | base64 -w0)" \
      bash "$CHECKS/notice.sh" "$ROOT"
    ;;
  timing-first)
    branch_fetch vault-test "$W/vt"
    echo "holding for 150 seconds: start the timing-second check now"
    sleep 150
    printf '{"written_by_run":"%s","written_at":"%s"}\n' "$GITHUB_RUN_ID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$W/value.json"
    vault_encrypt "$DUMMY_KEY" "$W/value.json" "$W/vt/blob.gpg"
    branch_push vault-test "$W/vt" "timing test value (run $GITHUB_RUN_ID)"
    echo "TIMING FIRST DONE: wrote $(cat "$W/value.json")"
    ;;
  timing-second)
    branch_fetch vault-test "$W/vt"
    [ -s "$W/vt/blob.gpg" ] || { echo "TIMING NOT SHOWN: run timing-first before this"; exit 1; }
    vault_decrypt "$DUMMY_KEY" "$W/vt/blob.gpg" "$W/value.json"
    status="$(gh_api "/actions/runs/$GITHUB_RUN_ID" "$W/run.json" || true)"
    [ "$status" = "200" ] || { echo "STOP timing: this run's start time could not be read (status $status)"; exit 1; }
    created="$(jq -r '.created_at' "$W/run.json")"
    written="$(jq -r '.written_at' "$W/value.json")"
    writer="$(jq -r '.written_by_run' "$W/value.json")"
    if [ "$writer" != "$GITHUB_RUN_ID" ] && [[ "$created" < "$written" ]]; then
      echo "TIMING PASS: this run was queued at $created. Run $writer wrote the value at $written. This run read that newer value."
    else
      echo "TIMING NOT SHOWN: this run was queued at $created and the value was written at $written. Start timing-second while timing-first is still holding."
      exit 1
    fi
    ;;
  identity-claims)
    if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
      echo "STOP identity: this job was given no identity"
      exit 1
    fi
    jwt="$(oidc_token "https://api.anthropic.com" | jq -r '.value // empty')" || { echo "STOP identity: no token was issued"; exit 1; }
    [ -n "$jwt" ] || { echo "STOP identity: no token was issued"; exit 1; }
    echo "::add-mask::$jwt"
    OIDC_JWT="$jwt" py "$CHECKS/controller.py" claims --audience "https://api.anthropic.com"
    ;;
  clear-halt)
    branch_fetch ledger "$W/ledger"
    if [ ! -f "$W/ledger/state/halt.json" ]; then
      echo "no halt is set: nothing changed"
      exit 0
    fi
    echo "the halt being cleared was: $(jq -r '.reason // "unknown"' "$W/ledger/state/halt.json" | tr -cd 'A-Za-z0-9_ -' | cut -c1-80)"
    mkdir -p "$W/ledger/state/cleared"
    mv "$W/ledger/state/halt.json" "$W/ledger/state/cleared/halt-cleared-by-run-$GITHUB_RUN_ID.json"
    branch_push ledger "$W/ledger" "halt cleared by the owner (run $GITHUB_RUN_ID)"
    echo "HALT CLEARED. The old halt record is kept under state/cleared/."
    ;;
  *)
    echo "STOP owner-checks: unknown check"
    exit 1
    ;;
esac
