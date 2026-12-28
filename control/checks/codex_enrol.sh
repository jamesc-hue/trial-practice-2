#!/usr/bin/env bash
# FLAGGED: this is the only script that creates a real credential. Stage C only.
#
# It makes the runner's OWN Codex sign-in by one-time code. The job log (private to the owner)
# shows a link and a short code. James opens the link on his phone, signs in to ChatGPT and
# types the code. No sign-in file is copied from any computer, and nobody handles the file:
# it is written on the runner, encrypted at once with VAULT_KEY, and the plain copy is deleted.
# This step is given no GitHub token. The next step stores the encrypted file.
set -uo pipefail
ROOT="$1"
W="$2"
CHECKS="$ROOT/control/checks"
fail() { rm -rf "${CODEX_HOME:-$W/codex-home}" "${GNUPGHOME:-$W/none}"; echo "STOP enrol: $1"; exit 1; }

source "$CHECKS/gitio.sh"
source "$CHECKS/codex_client.sh"

[ -n "${VAULT_KEY:-}" ] || fail "INPUT_MISSING_VAULT_KEY"
[ "${#VAULT_KEY}" -ge 24 ] || fail "VAULT_KEY is too short: use at least 24 random characters"
mkdir -p "$W"
codex_client_install "$ROOT/control/limits.json" "$W/client" || fail "the pinned client is not available"
codex_home "$W"

echo "A link and a one-time code follow. Open the link on your phone within 15 minutes."
token="$(openssl rand -hex 16)"
echo "::stop-commands::$token"
( cd "$W/empty" && timeout -k 10 900 env -i HOME="$W/client-home" PATH=/usr/bin:/bin CODEX_HOME="$CODEX_HOME" \
    "$CODEX_BIN" login --device-auth )
rc=$?
echo "::$token::"
[ "$rc" -eq 0 ] || fail "the sign-in did not complete (status $rc)"
[ -s "$CODEX_HOME/auth.json" ] || fail "the client did not write a sign-in file"
jq -e '(.tokens.refresh_token // "") != ""' "$CODEX_HOME/auth.json" > /dev/null || fail "the sign-in cannot renew itself"
vault_encrypt "$VAULT_KEY" "$CODEX_HOME/auth.json" "$W/blob.gpg" || fail "the sign-in could not be encrypted"
[ -s "$W/blob.gpg" ] || fail "the encrypted sign-in is empty"
rm -rf "$CODEX_HOME" "${GNUPGHOME:-$W/none}"
echo "ENROLLED: the encrypted sign-in is ready to be stored. The plain copy has been deleted."
