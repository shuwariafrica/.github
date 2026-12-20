#!/usr/bin/env bash
# Targets: the runner's /usr/bin/bash on Linux, 4.4 or later.
# The broker-token action's step, which action.yml starts under `env -i`: asks GitHub for this job's
# OIDC token addressed to the broker, then asks the broker for an installation token of APP, narrowed
# to PERMISSIONS and REPOSITORY_IDS where given, and writes it masked to the step's `token` output.
# The job needs `permissions: id-token: write` and an `environment:`; no token passes through an
# argument list.
# Environment: APP, PERMISSIONS, REPOSITORY_IDS (decimal ids separated by whitespace), BROKER_URL,
# GITHUB_OUTPUT and ACTIONS_ID_TOKEN_REQUEST_URL; the OIDC request token on descriptor 3. Exits 1 on
# a refusal, the broker's or this script's of an input, and 2 when curl or jq is missing.
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH

readonly AUDIENCE=urn:shuwariafrica:token-broker
# Each request's bound: a stalled endpoint fails the step instead of holding the job to its timeout.
readonly TIMEOUT_SECONDS=30

WORK=''

cleanup() {
  [[ -z ${WORK} ]] || rm -rf -- "${WORK}"
}

# The message is escaped as the runner unescapes a command's data, so an input or an answer holding a
# line break cannot start a workflow command of its own.
fail() {
  local message=$1
  message=${message//'%'/%25}
  message=${message//$'\r'/%0D}
  message=${message//$'\n'/%0A}
  printf '::error title=broker-token::%s\n' "${message}"
  exit 1
}

main() {
  local tool id oidc status refusal token summary request=''
  local -a ids=()
  for tool in curl jq; do
    command -v "${tool}" >/dev/null 2>&1 || {
      printf '::error title=broker-token::%s is required\n' "${tool}"
      exit 2
    }
  done
  : "${APP:?the app input of the action}"
  [[ -n "${BROKER_URL:-}" ]] || fail "no broker URL: pass broker-url, the organisation variable vars.TOKEN_BROKER_URL"
  # read -d '' takes the whole input and reports reaching its end as status 1.
  IFS=$' \t\n' read -r -d '' -a ids <<<"${REPOSITORY_IDS:-}" || true
  for id in "${ids[@]}"; do
    [[ ${id} =~ ^[1-9][0-9]{0,19}$ ]] ||
      fail "repository-ids holds ${id}, not a repository id: give decimal ids separated by whitespace, or none for the grant's own"
  done
  IFS= read -r -u 3 request || [[ -n ${request} ]] || fail "no OIDC request token on descriptor 3"
  exec 3<&-
  [[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" && -n "${request}" ]] ||
    fail "this job cannot request an OIDC token: it needs permissions: id-token: write"
  : "${GITHUB_OUTPUT:?the step output file of the runner}"

  WORK=$(mktemp -d)
  trap '((BASHPID == '"${BASHPID}"')) && cleanup' EXIT
  umask 077

  # Each id is a decimal integer by the check above, which jq reads without losing a digit.
  jq -cn --arg app "${APP}" --argjson permissions "${PERMISSIONS:-null}" '{app: $app}
    + if $permissions == null then {} else {permissions: $permissions} end
    + if $ARGS.positional == [] then {} else {repository_ids: ($ARGS.positional | map(tonumber))} end' \
    --args "${ids[@]}" >"${WORK}/request.json" ||
    fail "permissions is not a JSON object: ${PERMISSIONS:-}"

  printf 'Authorization: bearer %s\n' "${request}" >"${WORK}/request-header"
  unset request
  curl -fsS --max-time "${TIMEOUT_SECONDS}" -H @"${WORK}/request-header" "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=${AUDIENCE}" >"${WORK}/oidc.json" ||
    fail "GitHub refused this job an OIDC token"
  oidc=$(jq -er '.value | select(type == "string" and length > 0)' "${WORK}/oidc.json") ||
    fail "GitHub answered with no OIDC token"
  printf '::add-mask::%s\n' "${oidc}"
  printf 'Authorization: Bearer %s\n' "${oidc}" >"${WORK}/broker-header"
  unset oidc

  curl -sS --max-time "${TIMEOUT_SECONDS}" -o "${WORK}/response.json" -w '%{http_code}' -X POST -H @"${WORK}/broker-header" \
    -H 'Content-Type: application/json' --data @"${WORK}/request.json" "${BROKER_URL}" >"${WORK}/status" ||
    fail "the broker at ${BROKER_URL} did not answer within ${TIMEOUT_SECONDS} s"
  status=$(<"${WORK}/status")
  if [[ "${status}" != 200 ]]; then
    refusal=$(jq -r '"\(.refused // "unknown"): \(.reason // "no reason given")"' "${WORK}/response.json" || printf 'unreadable')
    fail "refused, ${status} ${refusal}"
  fi

  token=$(jq -er '.token | select(type == "string" and length > 0)' "${WORK}/response.json") ||
    fail "the broker answered 200 with no token"
  printf '::add-mask::%s\n' "${token}"
  printf 'token=%s\n' "${token}" >>"${GITHUB_OUTPUT}"
  summary=$(jq -c '{permissions, repositories: (.repository_ids | length), expires_at}' "${WORK}/response.json")
  printf 'broker-token: %s for %s\n' "${APP}" "${summary}"
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
