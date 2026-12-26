#!/usr/bin/env bash
# Targets: GitHub's Ubuntu runners' bash. The downloads action's step, which action.yml starts under
# `env -i`: checks the inputs, keeps the bucket's secret access key (descriptor 3) and the repository
# token (descriptor 4) in files only this job reads, and puts every published release the host lacks
# onto it through catch-up.sh, with store.py as its store.
# Environment: ENDPOINT, BUCKET and ACCESS_KEY_ID (the caller's DOWNLOADS_* variables), RUN,
# RUNNER_TEMP, GITHUB_STEP_SUMMARY (where the job has one), REPOSITORY, REPOSITORY_ID, TAG, WORKFLOW
# and publish.sh's. Exit 64 for an input or token refused; catch-up.sh's codes pass through.
# shellcheck disable=SC2154 # the variables above are action.yml's env
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH
[[ "${BASH_SOURCE@a}" == *a* ]] || {
  printf '%s: BASH_SOURCE is set by the environment\n' "$0" >&2
  exit 64
}

main() {
  local here secret token
  here=$(realpath -- "${BASH_SOURCE[0]}")
  here=$(dirname -- "${here}")
  # shellcheck source=actions/downloads/lib.sh
  . "${here}/lib.sh"
  : "${ENDPOINT?}" "${BUCKET?}" "${ACCESS_KEY_ID?}" "${RUN:?}" "${RUNNER_TEMP:?}"
  : "${REPOSITORY:?}" "${REPOSITORY_ID:?}" "${TAG:?}" "${WORKFLOW?}"
  [[ ${ENDPOINT} =~ ^https://[0-9a-f]{32}\.r2\.cloudflarestorage\.com$ ]] ||
    refuse 64 'endpoint is https://<account>.r2.cloudflarestorage.com: [%s]; the job takes it from vars.DOWNLOADS_ENDPOINT' "${ENDPOINT}"
  [[ ${BUCKET} =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] ||
    refuse 64 'bucket is an R2 bucket name: [%s]; the job takes it from vars.DOWNLOADS_BUCKET' "${BUCKET}"
  [[ ${ACCESS_KEY_ID} =~ ^[0-9a-f]{32}$ ]] ||
    refuse 64 'access-key-id is an R2 access key id, 32 hexadecimal digits: [%s]; the job takes it from vars.DOWNLOADS_ACCESS_KEY_ID' "${ACCESS_KEY_ID}"
  [[ ${RUN} =~ ^[0-9]+-[0-9]+$ ]] || refuse 64 'not a run id and attempt: [%s]' "${RUN}"
  [[ ${REPOSITORY} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && ${REPOSITORY_ID} =~ ^[1-9][0-9]*$ ]] ||
    refuse 64 'not a repository and its id: [%s] [%s]' "${REPOSITORY}" "${REPOSITORY_ID}"
  [[ ${TAG} == v* ]] || refuse 64 'the run is no release tag'"'"'s: [%s]' "${TAG}"
  [[ ${WORKFLOW} =~ ^\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml$ ]] ||
    refuse 64 'workflow is the release workflow that attests the files, .github/workflows/<name>.yml: [%s]' "${WORKFLOW}"
  secret=''
  IFS= read -r -u 3 secret || [[ -n ${secret} ]] || refuse 64 'no secret access key on descriptor 3'
  exec 3<&-
  [[ ${secret} =~ ^[0-9a-f]{64}$ ]] ||
    refuse 64 'secret-access-key is no R2 secret access key, 64 hexadecimal digits; the job takes it from secrets.DOWNLOADS_SECRET_ACCESS_KEY'
  token=''
  IFS= read -r -u 4 token || [[ -n ${token} ]] || refuse 64 'no repository token on descriptor 4'
  exec 4<&-
  [[ -n ${token} ]] || refuse 64 'token is empty: the job passes github.token, with contents and attestations read'
  for tool in curl jq python3; do
    command -v "${tool}" >/dev/null 2>&1 || refuse 69 '%s not found' "${tool}"
  done

  # Global, as the EXIT trap runs after main has returned.
  WORK=$(mktemp -d -p "${RUNNER_TEMP}")
  trap '((BASHPID == '"${BASHPID}"')) && rm -rf -- "${WORK}"' EXIT
  umask 077
  # Neither credential is ever an argument: each goes through a file.
  printf '{"AccessKeyId": "%s", "SecretAccessKey": "%s"}\n' "${ACCESS_KEY_ID}" "${secret}" >"${WORK}/store.json"
  printf '%s\n' "${token}" >"${WORK}/github.token"
  export STORE="${here}/store.py" STORE_ENDPOINT="${ENDPOINT}" STORE_BUCKET="${BUCKET}" STORE_CREDENTIALS="${WORK}/store.json" \
    GITHUB_TOKEN_FILE="${WORK}/github.token"
  "${here}/catch-up.sh"
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
