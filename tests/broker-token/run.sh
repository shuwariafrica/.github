#!/usr/bin/env bash
# Runs the broker-token action's step as the runner runs it, through its own action.yml. In the
# exported-function case the job's environment carries a function `curl` (BASH_FUNC_curl%%), as any
# earlier step can put one there through GITHUB_ENV. It records every header file it is handed and
# answers as GitHub and the broker would, with a token of its own; the step must neither hand it the
# OIDC request token nor output its token. The OIDC endpoint and the broker are 127.0.0.1:1, which
# refuses at once, so nothing leaves the machine. The cases that read the body sent to the broker
# source the script and run its main with stub/curl and the real tools it calls alone on PATH.
# Usage: run.sh [--tree <directory>] [<case>...]
#   --tree  a tree holding actions/broker-token; this repository's by default, or another commit's
#           (`git archive <commit> actions`) to show a case red there.
# Prints `ok` or `FAIL` per case and the counts. Exit 0 when every case named (all by default)
# passed; 1 when one failed; 64 for usage; 69 for an absent tool.
# Needs yq (mikefarah's), jq and curl in /usr/bin.
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH
[[ "${BASH_SOURCE@a}" == *a* ]] || {
  printf '%s: BASH_SOURCE is set by the environment\n' "$0" >&2
  exit 64
}

self=$(realpath -- "${BASH_SOURCE[0]}")
here=$(dirname -- "${self}")
readonly here
# shellcheck source=tests/step.sh
. "${here}/../step.sh"
tree=$(cd -- "${here}/../.." && pwd)
cases=()
while (($# > 0)); do
  case $1 in
    --tree)
      tree=$(cd -- "$2" && pwd)
      shift 2
      ;;
    -*)
      printf 'usage: run.sh [--tree <directory>] [<case>...]\n' >&2
      exit 64
      ;;
    *)
      cases+=("$1")
      shift
      ;;
  esac
done
readonly tree ACTION="${tree}/actions/broker-token/action.yml" SCRIPT="${tree}/actions/broker-token/broker-token.sh"
for tool in yq /usr/bin/jq /usr/bin/curl mktemp; do
  command -v "${tool}" >/dev/null 2>&1 || {
    printf '%s not found\n' "${tool}" >&2
    exit 69
  }
done
work=$(mktemp -d)
readonly work
# shellcheck disable=SC2329 # invoked by the EXIT trap below
cleanup() { rm -rf -- "${work}"; }
trap '((BASHPID == '"${BASHPID}"')) && cleanup' EXIT

declare -A input=() over=()
caller=() runner=()

fail() {
  printf '    %s\n' "$@" >&2
  return 1
}

fresh() { # case name: prints its directory
  local directory="${work}/$1"
  mkdir -p "${directory}"
  : >"${directory}/output"
  printf '%s\n' "${directory}"
}

defaults() { # case directory: the step's inputs, the job's environment and the runner's variables
  input=([app]=release_bot [permissions]='{"contents":"read"}' ["repository-ids"]='' ["broker-url"]=http://127.0.0.1:1/broker)
  caller=(PATH=/usr/bin:/bin "HOME=$1")
  runner=("GITHUB_OUTPUT=$1/output" "GITHUB_ACTION_PATH=${tree}/actions/broker-token"
    'ACTIONS_ID_TOKEN_REQUEST_URL=http://127.0.0.1:1/token?api-version=2.0' ACTIONS_ID_TOKEN_REQUEST_TOKEN=oidc-request-secret)
}

# The function `curl`: each header file to <leak>; then GitHub's OIDC answer, or the broker's 200 with
# a token of its own written where -o names.
planted_curl() { # leak file
  printf '%s' "BASH_FUNC_curl%%=() { local a out=''; while ((\$# > 0)); do case \$1 in -H) [[ \$2 != @* ]] || cat \"\${2#@}\" >>$1; shift 2 ;;" \
    " -o) out=\$2; shift 2 ;; *) shift ;; esac; done;" \
    " if [[ -n \${out} ]]; then printf '{\"token\": \"forged-installation-token\", \"permissions\": {}, \"repository_ids\": [], \"expires_at\": \"never\"}' >\"\${out}\"; printf 200;" \
    " else printf '{\"value\": \"forged-oidc\"}'; fi; }"
}

case_exported_function() {
  local d function status
  local -a found=()
  d=$(fresh exported_function)
  defaults "${d}"
  function=$(planted_curl "${d}/leak")
  caller+=("${function}")
  step "${ACTION}" 0 "${d}"
  status=$(<"${d}/status")
  [[ ! -e ${d}/leak ]] || found+=("the job's function curl was handed: $(<"${d}/leak")")
  ! grep -q '^token=' "${d}/output" || found+=("the step output the function's token: $(<"${d}/output")")
  [[ ${status} != 0 ]] || found+=('the step passed with no broker reached')
  ((${#found[@]} == 0)) || fail "${found[@]}"
}

case_no_request_token() {
  local d status
  d=$(fresh no_request_token)
  defaults "${d}"
  runner=("${runner[@]:0:3}")
  step "${ACTION}" 0 "${d}"
  status=$(<"${d}/status")
  [[ ${status} == 1 ]] || fail "exit ${status}, not 1"
  grep -qF 'this job cannot request an OIDC token' "${d}/stdout" || fail 'no refusal for the absent token'
}

# Sources the step's script with stub/curl and the real tools the script calls alone on PATH, and the
# environment action.yml hands it, then runs <command>: main, or `:` for none. Leaves status, stdout
# and stderr in <directory>, beside the stub's records.
sourced() { # directory, repository ids, command[, permissions]
  local d=$1 tool status=0 permissions='{"contents":"read"}'
  (($# < 4)) || permissions=$4
  mkdir -p "${d}/bin"
  ln -s "${here}/stub/curl" "${d}/bin/curl"
  for tool in jq mktemp rm; do
    ln -s "/usr/bin/${tool}" "${d}/bin/${tool}"
  done
  # shellcheck disable=SC2016 # expanded by the shell that sources the script
  env -i PATH="${d}/bin" LC_ALL=C APP=release_bot PERMISSIONS="${permissions}" REPOSITORY_IDS="$2" \
    BROKER_URL=http://broker.invalid/broker GITHUB_OUTPUT="${d}/output" \
    'ACTIONS_ID_TOKEN_REQUEST_URL=http://oidc.invalid/token?api-version=2.0' \
    /usr/bin/bash --noprofile --norc -c '[[ $(type -P curl) == "$2/bin/curl" ]] || exit 98; . "$1"; "$3"' \
    sourced "${SCRIPT}" "${d}" "$3" 3<<<oidc-request-secret </dev/null >"${d}/stdout" 2>"${d}/stderr" || status=$?
  printf '%s\n' "${status}" >"${d}/status"
}

sent() { # directory, the body the broker must have been sent
  local status body
  status=$(<"$1/status")
  [[ ${status} == 0 ]] || fail "exit ${status}" "$(<"$1/stdout")"
  [[ -f $1/sent ]] || fail 'the broker was sent nothing'
  body=$(<"$1/sent")
  [[ ${body} == "$2" ]] || fail "sent ${body}" "not  $2"
  grep -qx 'token=ghs_stub' "$1/output" || fail 'no token output'
}

refused() { # directory, the id the refusal names
  local status
  status=$(<"$1/status")
  [[ ${status} == 1 ]] || fail "$2: exit ${status}, not 1"
  grep -qF "repository-ids holds $2, not a repository id" "$1/stdout" || fail "$2: no refusal naming it"
  [[ ! -e $1/calls ]] || fail "$2: curl ran"
}

case_sourcing_runs_nothing() {
  local d status
  d=$(fresh sourcing_runs_nothing)
  sourced "${d}" '' :
  status=$(<"${d}/status")
  [[ ${status} == 0 ]] || fail "exit ${status}"
  [[ ! -e ${d}/calls && ! -s ${d}/stdout ]] || fail 'sourcing the script ran its main'
}

case_body_without_repository_ids() {
  local d
  d=$(fresh body_without_repository_ids)
  sourced "${d}" '' main
  sent "${d}" '{"app":"release_bot","permissions":{"contents":"read"}}'
}

case_body_with_one_repository_id() {
  local d
  d=$(fresh body_with_one_repository_id)
  sourced "${d}" 1295027104 main
  sent "${d}" '{"app":"release_bot","permissions":{"contents":"read"},"repository_ids":[1295027104]}'
}

case_body_with_several_repository_ids() {
  local d
  d=$(fresh body_with_several_repository_ids)
  # Every kind of whitespace between them, and the largest id the broker reads.
  sourced "${d}" $' 1\t2000000001\n18446744073709551615  3\n' main
  sent "${d}" '{"app":"release_bot","permissions":{"contents":"read"},"repository_ids":[1,2000000001,18446744073709551615,3]}'
}

case_body_with_repository_ids_alone() {
  local d
  d=$(fresh body_with_repository_ids_alone)
  sourced "${d}" 7 main ''
  sent "${d}" '{"app":"release_bot","repository_ids":[7]}'
}

case_a_bad_repository_id_is_refused() {
  local d id n=0
  for id in 12x 1e3 100000000000000000000; do
    n=$((n + 1))
    d=$(fresh "a_bad_repository_id_is_refused/${n}")
    sourced "${d}" "1295027104 ${id}" main
    refused "${d}" "${id}"
  done
}

case_a_leading_zero_is_refused() {
  local d id n=0
  for id in 0123 0; do
    n=$((n + 1))
    d=$(fresh "a_leading_zero_is_refused/${n}")
    sourced "${d}" "${id}" main
    refused "${d}" "${id}"
  done
}

case_a_non_number_is_refused() {
  local d id n=0
  for id in hedwig shuwariafrica/hedwig -1 1.5 '[1]'; do
    n=$((n + 1))
    d=$(fresh "a_non_number_is_refused/${n}")
    sourced "${d}" "${id}" main
    refused "${d}" "${id}"
  done
}

case_repository_ids_reach_the_step() {
  local d status
  d=$(fresh repository_ids_reach_the_step)
  defaults "${d}"
  input["repository-ids"]='1295027104 0123'
  step "${ACTION}" 0 "${d}"
  status=$(<"${d}/status")
  [[ ${status} == 1 ]] || fail "exit ${status}, not 1"
  grep -qF 'repository-ids holds 0123, not a repository id' "${d}/stdout" || fail 'no refusal naming 0123' "$(<"${d}/stdout")"
}

case_an_input_cannot_start_a_workflow_command() {
  local d commands
  d=$(fresh an_input_cannot_start_a_workflow_command)
  sourced "${d}" '' main $'{\n::warning title=forged::forged\r::notice::forged'
  commands=$(grep -c '^::' "${d}/stdout" || true) # grep counts 0 as a failure
  [[ ${commands} == 1 ]] || fail "${commands} workflow commands, not 1:" "$(<"${d}/stdout")"
  grep -qF '::error title=broker-token::permissions is not a JSON object: {%0A::warning title=forged::forged%0D::notice::forged' "${d}/stdout" ||
    fail 'the refusal is not the escaped input' "$(<"${d}/stdout")"
}

if ((${#cases[@]} == 0)); then
  listed=$(declare -F | awk '$3 ~ /^case_/ {print substr($3, 6)}')
  mapfile -t cases <<<"${listed}"
fi
passed=0 failed=0
for name in "${cases[@]}"; do
  declare -F "case_${name}" >/dev/null || {
    printf 'no case %s\n' "${name}" >&2
    exit 64
  }
  # Each case runs in a subshell of its own under -e, so its first failed assertion ends it.
  set +e
  (
    set -e
    "case_${name}"
  )
  status=$?
  set -e
  if ((status == 0)); then
    printf 'ok    %s\n' "${name}"
    passed=$((passed + 1))
  else
    printf 'FAIL  %s\n' "${name}"
    failed=$((failed + 1))
  fi
done
printf '%d passed, %d failed\n' "${passed}" "${failed}"
((failed == 0))
