#!/usr/bin/env bash
# The build step for a real builder. Ordinary software starts Codex Cloud directly through the
# official client, in the isolated environment James created, and collects the final message as
# data. No AI passes the message on. This step is given no GitHub token.
#
# Whatever happens, the state of the sign-in file is reported exactly once on exit:
#   NOT_OPENED  the stored sign-in was never used            (stored copy is still current)
#   UNCHANGED   the client ran and did not change the file   (stored copy is still current)
#   CHANGED     the client refreshed it; the new copy is handed on, encrypted, to be stored
#   UNKNOWN     anything else: every later run is halted until the sign-in is enrolled again
set -uo pipefail
ROOT="$1"
W="$2"
CHECKS="$ROOT/control/checks"
state="NOT_OPENED"
blob=""
report() {
  {
    echo "vault_state=$state"
    echo "vault_blob_b64=$blob"
  } >> "$GITHUB_OUTPUT"
  if [ -f "${CODEX_HOME:-$W/codex-home}/auth.json" ]; then shred -u "${CODEX_HOME:-$W/codex-home}/auth.json" || true; fi
  rm -rf "${CODEX_HOME:-$W/codex-home}" "${GNUPGHOME:-$W/none}"
  echo "sign-in state: $state"
}
trap report EXIT
fail() { echo "STOP build: $1"; exit 1; }

source "$CHECKS/gitio.sh"
source "$CHECKS/codex_client.sh"

# 1. Every input must be present before the sign-in is touched.
[[ "${CODEX_ENV_ID:-}" =~ ^[A-Za-z0-9_.:-]{4,100}$ ]] || fail "INPUT_MISSING_CODEX_ENV_ID"
[ -n "${VAULT_KEY:-}" ] || fail "INPUT_MISSING_VAULT_KEY"
[ -s "$W/blob.gpg" ] || fail "INPUT_MISSING_CODEX_SIGNIN_NOT_ENROLLED"
[ -s "$W/prompt.txt" ] || fail "the assignment was not written"
timeout_seconds="$(jq -r '.codex.timeout_seconds' "$ROOT/control/limits.json")"
[[ "$timeout_seconds" =~ ^[0-9]+$ ]] || fail "limits.json has no time limit for the builder"
codex_client_install "$ROOT/control/limits.json" "$W/client" || fail "the pinned client is not available"

# 2. The fixed tests and the fixtures are removed from this runner before the client starts,
#    including the copy inside the fetched git data.
rm -rf "$ROOT/control/job" "$ROOT/.git" || fail "could not clear the fixed tests from this runner"

# 3. Open the stored sign-in.
codex_home "$W"
vault_decrypt "$VAULT_KEY" "$W/blob.gpg" "$CODEX_HOME/auth.json" || fail "the stored sign-in could not be opened with VAULT_KEY"
chmod 600 "$CODEX_HOME/auth.json"
before="$(sha256sum < "$CODEX_HOME/auth.json")"
state="UNKNOWN"

# 4. Start Codex Cloud. Empty folder, empty environment, the named cloud environment only.
cd "$W/empty" || fail "no empty folder"
timeout -k 30 "$timeout_seconds" env -i HOME="$W/client-home" PATH=/usr/bin:/bin CODEX_HOME="$CODEX_HOME" \
  "$CODEX_BIN" exec --cloud --env "$CODEX_ENV_ID" --skip-git-repo-check -o "$W/reply.txt" - \
  < "$W/prompt.txt" > "$W/client.log" 2>&1
rc=$?

# 5. Work out what happened to the sign-in file, and hand on a refreshed copy if there is one.
if [ -s "$CODEX_HOME/auth.json" ]; then
  if [ "$(sha256sum < "$CODEX_HOME/auth.json")" = "$before" ]; then
    state="UNCHANGED"
  elif vault_encrypt "$VAULT_KEY" "$CODEX_HOME/auth.json" "$W/new.gpg" && [ -s "$W/new.gpg" ]; then
    blob="$(base64 -w0 "$W/new.gpg")"
    state="CHANGED"
  fi
fi

# 6. The client's own log is text we did not write. It is shown only when the step fails, and
#    then only its last lines, with workflow commands switched off.
if [ "$rc" -ne 0 ] || [ ! -s "$W/reply.txt" ]; then
  say_untrusted "$W/client.log"
fi
[ "$rc" -eq 0 ] || fail "the client ended with status $rc"
[ -s "$W/reply.txt" ] || fail "the client returned no final message"
echo "the builder returned a final message of $(wc -c < "$W/reply.txt") bytes"
