#!/usr/bin/env bash
# Targets: GitHub's Ubuntu runners and the workstation's bash 5.3. Runs a command while this publish
# holds the download host's one lock, locks/publish, so that one publish at a time, across every
# publishing repository, writes the shared indexes and the page.
# The lock is taken by a put that S3 makes only where no object is (If-None-Match: *); of concurrent
# takers the first to finish wins and the others get 412 (the S3 User Guide's "Conditional write
# behavior"). The lock's body carries a token of this take's own, its run and attempt and a random
# part, so a 412 met by the store's resend of a put that had taken effect is read as this take's.
# A hold is the fixed LEASE from the lock's Last-Modified, measured against the Date S3 answers
# with, so neither a runner's clock nor what a holder writes in the body decides it: a lock older
# than LEASE is a dead job's, and is taken over by a put on its ETag (If-Match), which a second
# taker loses with 412. The command is stopped before its lease ends, and the lock is removed by a
# delete on the ETag this publish took it with, which leaves any other holder's lock in place.
# Usage: lock.sh run <holder file> -- <command> [<argument>...]
# Environment: STORE, RUN (<run id>-<attempt>). Exit: the command's status; 75 when the lock stays
# held past WAIT; 70 when this publish's lock was taken from it; 64 for usage.
# shellcheck disable=SC2154 # STORE and RUN are the caller's
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH
[[ "${BASH_SOURCE@a}" == *a* ]] || {
  printf '%s: BASH_SOURCE is set by the environment\n' "$0" >&2
  exit 64
}

readonly KEY=locks/publish
# A publish's work ends at BOUND, inside its LEASE; a publish waits WAIT for the lock, polling every
# POLL. Waiting and working both fit the one-hour role session.
readonly LEASE=1800 BOUND=1500 WAIT=1800 POLL=15

# Prints the ETag this publish holds the lock under.
take() { # holder file
  local holder=$1 status started now head etag modified date held_token token
  token=$(jq -r .token "${holder}")
  started=$(date +%s)
  while :; do
    status=0
    etag=$("${STORE}" put "${KEY}" "${holder}" application/json no-store --create) || status=$?
    case ${status} in
      0)
        printf '%s' "${etag}"
        return
        ;;
      3) ;;
      *) return "${status}" ;;
    esac
    status=0
    head=$("${STORE}" head "${KEY}") || status=$?
    case ${status} in
      0) ;;
      4) continue ;; # released between the two calls
      *) return "${status}" ;;
    esac
    etag=$(jq -r .etag <<<"${head}")
    modified=$(jq -r .last_modified <<<"${head}")
    date=$(jq -r .date <<<"${head}")
    status=0
    "${STORE}" get "${KEY}" "${WORK}/held.json" || status=$?
    case ${status} in
      0) ;;
      4) continue ;;
      *) return "${status}" ;;
    esac
    held_token=$(jq -r '.token // empty' "${WORK}/held.json" 2>/dev/null || true) # a malformed lock is another's
    if [[ ${held_token} == "${token}" ]]; then
      printf 'lock: held, by this take'"'"'s own put sent again\n' >&2
      printf '%s' "${etag}"
      return
    fi
    if ((date - modified > LEASE)); then
      status=0
      etag=$("${STORE}" put "${KEY}" "${holder}" application/json no-store --replace "${etag}") || status=$?
      case ${status} in
        0)
          printf 'lock: taken over from a hold that ended %ds ago: %s\n' "$((date - modified - LEASE))" "$(<"${WORK}/held.json")" >&2
          printf '%s' "${etag}"
          return
          ;;
        3 | 4) continue ;; # another publish took or released it first
        *) return "${status}" ;;
      esac
    fi
    now=$(date +%s)
    if ((now - started >= WAIT)); then
      printf '::error::the download host stays locked by %s\n' "$(<"${WORK}/held.json")" >&2
      return 75
    fi
    printf 'lock: held by %s; waiting\n' "$(<"${WORK}/held.json")" >&2
    sleep "${POLL}"
  done
}

main() {
  local described holder status nonce
  [[ $# -ge 4 && $1 == run && $3 == -- ]] || {
    printf 'usage: lock.sh run <holder file> -- <command> [<argument>...]\n' >&2
    exit 64
  }
  : "${STORE:?}" "${RUN:?}"
  command -v jq >/dev/null 2>&1 || {
    printf 'jq not found\n' >&2
    exit 69
  }
  described=$2
  shift 3
  WORK=$(mktemp -d)
  trap '((BASHPID == '"${BASHPID}"')) && rm -rf -- "${WORK}"' EXIT
  # The holder's own description, with this take's token.
  holder="${WORK}/holder.json"
  nonce=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  jq --arg token "${RUN}:${nonce}" '. + {token: $token}' "${described}" >"${holder}"
  # Global, as the EXIT trap may run once main has returned.
  ETAG=$(take "${holder}")
  # A stop between here and the release still removes the lock; a job killed outright leaves it to its
  # lease.
  trap '((BASHPID == '"${BASHPID}"')) && { "${STORE}" delete "${KEY}" --if-match "${ETAG}" || true; rm -rf -- "${WORK}"; }' EXIT # its lease ends it if this fails
  trap 'exit 143' TERM
  trap 'exit 130' INT
  printf 'lock: held\n' >&2
  status=0
  timeout --kill-after=30 "${BOUND}" "$@" || status=$?
  trap '((BASHPID == '"${BASHPID}"')) && rm -rf -- "${WORK}"' EXIT
  local released=0
  "${STORE}" delete "${KEY}" --if-match "${ETAG}" || released=$?
  case ${released} in
    0) printf 'lock: released\n' >&2 ;;
    3 | 4)
      printf '::error::the lock was taken from this publish before it ended\n' >&2
      return 70
      ;;
    *) return "${released}" ;;
  esac
  return "${status}"
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
