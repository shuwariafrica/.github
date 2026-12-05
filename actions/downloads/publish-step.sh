#!/usr/bin/env bash
# Targets: GitHub's Ubuntu runners' bash. The downloads action's step, which action.yml starts under
# `env -i`: checks the inputs, keeps the OIDC request token (descriptor 3) and the repository token
# (descriptor 4) in files only this job reads, and puts every published release the host lacks onto
# it through catch-up.sh, with store.py as its store. Each request to the bucket names the role's own
# account as the bucket's owner, so a bucket of that name in another account is never written.
# Environment: ROLE_ARN, BUCKET and REGION (the GitHub root's DOWNLOADS_* variables), RUN,
# RUNNER_TEMP, GITHUB_STEP_SUMMARY (where the job has one), ACTIONS_ID_TOKEN_REQUEST_URL, REPOSITORY,
# REPOSITORY_ID, TAG, WORKFLOW and publish.sh's. Exit 64 for an input or token refused; catch-up.sh's codes pass through.
# shellcheck disable=SC2154 # the variables above are action.yml's env
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH
[[ "${BASH_SOURCE@a}" == *a* ]] || {
  printf '%s: BASH_SOURCE is set by the environment\n' "$0" >&2
  exit 64
}

main() {
  local here request token account
  here=$(realpath -- "${BASH_SOURCE[0]}")
  here=$(dirname -- "${here}")
  # shellcheck source=actions/downloads/lib.sh
  . "${here}/lib.sh"
  : "${ROLE_ARN?}" "${BUCKET?}" "${REGION?}" "${RUN:?}" "${RUNNER_TEMP:?}"
  : "${REPOSITORY:?}" "${REPOSITORY_ID:?}" "${TAG:?}" "${WORKFLOW?}"
  [[ ${ROLE_ARN} =~ ^arn:aws:iam::([0-9]{12}):role/[A-Za-z0-9+=,.@_-]{1,64}$ ]] ||
    refuse 64 'role-arn is an IAM role ARN: [%s]; the job takes it from vars.DOWNLOADS_ROLE_ARN' "${ROLE_ARN}"
  account=${BASH_REMATCH[1]}
  [[ ${BUCKET} =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] ||
    refuse 64 'bucket is an S3 bucket name: [%s]; the job takes it from vars.DOWNLOADS_BUCKET' "${BUCKET}"
  [[ ${REGION} =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] ||
    refuse 64 'region is an AWS region: [%s]; the job takes it from vars.DOWNLOADS_REGION' "${REGION}"
  [[ ${RUN} =~ ^[0-9]+-[0-9]+$ ]] || refuse 64 'not a run id and attempt: [%s]' "${RUN}"
  [[ ${REPOSITORY} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && ${REPOSITORY_ID} =~ ^[1-9][0-9]*$ ]] ||
    refuse 64 'not a repository and its id: [%s] [%s]' "${REPOSITORY}" "${REPOSITORY_ID}"
  [[ ${TAG} == v* ]] || refuse 64 'the run is no release tag'"'"'s: [%s]' "${TAG}"
  [[ ${WORKFLOW} =~ ^\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml$ ]] ||
    refuse 64 'workflow is the release workflow that attests the files, .github/workflows/<name>.yml: [%s]' "${WORKFLOW}"
  request=''
  IFS= read -r -u 3 request || [[ -n ${request} ]] || refuse 64 'no OIDC request token on descriptor 3'
  exec 3<&-
  [[ -n ${request} ]] || refuse 64 'the job needs permissions: id-token: write'
  : "${ACTIONS_ID_TOKEN_REQUEST_URL:?the job needs permissions: id-token: write}"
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
  # Neither token is ever an argument: each goes through a file.
  printf 'Authorization: bearer %s\n' "${request}" >"${WORK}/oidc.header"
  printf '%s\n' "${token}" >"${WORK}/github.token"
  export STORE="${here}/store.py" STORE_BUCKET="${BUCKET}" STORE_REGION="${REGION}" STORE_OWNER="${account}" \
    OIDC_HEADER_FILE="${WORK}/oidc.header" GITHUB_TOKEN_FILE="${WORK}/github.token"
  "${here}/catch-up.sh"
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
