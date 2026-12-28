#!/usr/bin/env bash
# Fixed helpers: git for the record branches, GitHub's API, the job's identity token and the
# vault file. Sourced by the other scripts. Tokens and keys travel in the environment or on a
# file descriptor. They are never written to disk and never placed on a command line.

retry() {          # run a command up to three times, ten seconds apart
  local try
  for try in 1 2 3; do
    if "$@"; then return 0; fi
    if [ "$try" -lt 3 ]; then sleep 10; fi
  done
  return 1
}

git_auth() {
  : "${GH_TOKEN:?the job token is missing}"
  export GIT_TERMINAL_PROMPT=0
  export GIT_CONFIG_COUNT=1
  export GIT_CONFIG_KEY_0="http.https://github.com/.extraheader"
  export GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)"
}

branch_fetch() {   # $1 = branch, $2 = folder (replaced)
  git_auth
  rm -rf "$2"
  git -c init.defaultBranch=work init -q "$2"
  retry git -C "$2" fetch -q --depth 1 "https://github.com/${GITHUB_REPOSITORY}.git" "refs/heads/$1"
  git -C "$2" checkout -q -B "$1" FETCH_HEAD
}

branch_push() {    # $1 = branch, $2 = folder, $3 = message. An ordinary push: never forced.
  git_auth
  git -C "$2" add -A
  if git -C "$2" diff --cached --quiet; then
    echo "nothing new to record on $1"
    return 0
  fi
  git -C "$2" -c user.name="trial-controller" -c user.email="trial-controller@users.noreply.github.com" \
    commit -q -m "$3"
  retry git -C "$2" push -q "https://github.com/${GITHUB_REPOSITORY}.git" "HEAD:refs/heads/$1"
}

gh_api() {         # $1 = path under this repository (may be empty), $2 = file for the reply. Prints the HTTP status.
  : "${GH_TOKEN:?the job token is missing}"
  curl -sS --max-time 60 -o "$2" -w '%{http_code}' --config - \
    "${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}$1" <<EOF
header = "Authorization: Bearer ${GH_TOKEN}"
header = "Accept: application/vnd.github+json"
header = "X-GitHub-Api-Version: 2026-03-10"
EOF
}

gh_api_post() {    # $1 = path, $2 = file holding the JSON to send, $3 = file for the reply. Prints the HTTP status.
  : "${GH_TOKEN:?the job token is missing}"
  curl -sS --max-time 60 -o "$3" -w '%{http_code}' -X POST --data-binary "@$2" --config - \
    "${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}$1" <<EOF
header = "Authorization: Bearer ${GH_TOKEN}"
header = "Accept: application/vnd.github+json"
header = "X-GitHub-Api-Version: 2026-03-10"
header = "Content-Type: application/json"
EOF
}

oidc_token() {     # $1 = audience. Prints GitHub's reply (JSON with the token in .value).
  curl -sS --fail --max-time 60 --config - "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=$1" <<EOF
header = "Authorization: Bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}"
EOF
}

vault_home() {     # a private, empty GnuPG folder for this step
  export GNUPGHOME="${RUNNER_TEMP}/gnupg-$$"
  mkdir -p "$GNUPGHOME"
  chmod 700 "$GNUPGHOME"
}

vault_encrypt() {  # $1 = key, $2 = plain file, $3 = encrypted file (replaced)
  vault_home
  gpg --batch --yes --quiet --pinentry-mode loopback --passphrase-fd 3 \
    --symmetric --cipher-algo AES256 --output "$3" "$2" 3<<<"$1"
}

vault_decrypt() {  # $1 = key, $2 = encrypted file, $3 = plain file (replaced)
  vault_home
  gpg --batch --yes --quiet --pinentry-mode loopback --passphrase-fd 3 \
    --decrypt --output "$3" "$2" 3<<<"$1"
}

say_untrusted() {  # $1 = file. Print text we did not write, with workflow commands switched off.
  local token
  token="$(openssl rand -hex 16)"
  echo "::stop-commands::$token"
  tail -n 60 "$1" | cut -c1-400 || true
  echo "::$token::"
}
