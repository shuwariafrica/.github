#!/usr/bin/env bash
# Targets: GitHub's Ubuntu runners' bash. The downloads wait action's step, which its action.yml
# starts under `env -i`: reads REPOSITORY's release of TAG every INTERVAL_SECONDS until GitHub
# answers it, which it does for a published release alone ("Get a release by tag name": "Get a
# published release with the specified tag"), and refuses once TIMEOUT_MINUTES have passed.
# Environment: REPOSITORY, TAG, TIMEOUT_MINUTES, INTERVAL_SECONDS and RUNNER_TEMP; the token on
# descriptor 3. Exit 0 once published; 75 when the wait ends with none; 64 for an input refused.
# shellcheck disable=SC2154 # the variables above are action.yml's env
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH

readonly API=https://api.github.com

refuse() { # status, printf format, argument...
  local status=$1 format=$2
  shift 2
  # shellcheck disable=SC2059 # the caller's format
  printf "::error::${format}\n" "$@" >&2
  exit "${status}"
}

main() {
  local token started now code draft
  : "${REPOSITORY:?}" "${TAG:?}" "${TIMEOUT_MINUTES:?}" "${INTERVAL_SECONDS:?}" "${RUNNER_TEMP:?}"
  [[ ${REPOSITORY} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || refuse 64 'not a repository: [%s]' "${REPOSITORY}"
  [[ ${TAG} =~ ^v[0-9A-Za-z._+-]+$ ]] || refuse 64 'not a release tag: [%s]' "${TAG}"
  [[ ${TIMEOUT_MINUTES} =~ ^[1-9][0-9]*$ && ${INTERVAL_SECONDS} =~ ^[1-9][0-9]*$ ]] ||
    refuse 64 'timeout-minutes and interval-seconds are whole numbers: [%s] [%s]' "${TIMEOUT_MINUTES}" "${INTERVAL_SECONDS}"
  token=''
  IFS= read -r -u 3 token || [[ -n ${token} ]] || refuse 64 'no token on descriptor 3'
  exec 3<&-
  [[ -n ${token} ]] || refuse 64 'token is empty: the job passes github.token'
  for tool in curl jq; do
    command -v "${tool}" >/dev/null 2>&1 || refuse 69 '%s not found' "${tool}"
  done
  # Global, as the EXIT trap runs after main has returned.
  WORK=$(mktemp -d -p "${RUNNER_TEMP}")
  trap '((BASHPID == '"${BASHPID}"')) && rm -rf -- "${WORK}"' EXIT
  umask 077
  printf 'Authorization: Bearer %s\n' "${token}" >"${WORK}/header"
  started=$(date +%s)
  while :; do
    code=$(curl --silent --show-error --header @"${WORK}/header" --header 'Accept: application/vnd.github+json' \
      --output "${WORK}/release.json" --write-out '%{http_code}' "${API}/repos/${REPOSITORY}/releases/tags/${TAG}") || code=000
    if [[ ${code} == 200 ]]; then
      draft=$(jq -r '.draft' "${WORK}/release.json")
      if [[ ${draft} == false ]]; then
        printf '%s is published\n' "${TAG}"
        return
      fi
    fi
    now=$(date +%s)
    ((now - started < TIMEOUT_MINUTES * 60)) ||
      refuse 75 '%s has no published release after %s minutes; a later tag'"'"'s run publishes it' "${TAG}" "${TIMEOUT_MINUTES}"
    printf 'waiting for %s to be published (HTTP %s)\n' "${TAG}" "${code}"
    sleep "${INTERVAL_SECONDS}"
  done
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
