#!/usr/bin/env bash
# Targets: GitHub's Ubuntu runners and the workstation's bash 5.3, with gpg, gpgconf, sqv, jq and
# python3 on PATH. Whether a release the download host holds is one C1 proves, the rule by which a
# release counts as held, a pool package enters a signed index and a release reaches its page:
# <product>/<version>/SHA256SUMS and SHA256SUMS.asc are stored, and the signature verifies under the
# key the host serves (C1_SERVED) as release-key's verify.sh's certificate form checks it, naming the
# product's publishing repository by its id (PUBLISHERS, release/downloads.json's publishers) and
# refs/tags/v<version>.
#   prove.sh sums <product> <version>
#       prints the proven sums, `<sha256> <name>` a line;
#   prove.sh release <product> <version> <version>.json
#       also its manifest, written to that path, and the day C1 signed it to <version>.day beside it: its shape (page.py check-manifest), every file it
#       lists stored at <product>/<version>/<name> at the SHA-256 the sums give it (SHA256SUMS and
#       its signature at their own), every file the sums name among them but those WITHHELD_FILES'
#       patterns match, which it lists none of and the host stores none of, and every package it
#       lists stored at its pool key at the SHA-256 the sums give one of the release's files.
# Environment: STORE, C1_SERVED, PUBLISHERS; WITHHELD_FILES, catch-up.sh's patterns, optional. Exit 0 proven; 66 not proven, the reason on stderr; 67
# not proven because the key the host serves is behind C1's: it holds no key that made the
# signature, or holds the subkey that made it expired before it was made; 4 (release) no manifest
# is stored; 64 usage; the store's codes otherwise.
# shellcheck disable=SC2154 # STORE, C1_SERVED and PUBLISHERS are the caller's
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH
[[ "${BASH_SOURCE@a}" == *a* ]] || {
  printf '%s: BASH_SOURCE is set by the environment\n' "$0" >&2
  exit 64
}

unproven() { # printf format, argument...
  local format=$1
  shift
  # shellcheck disable=SC2059 # the caller's format
  printf "prove.sh: ${format}\n" "$@" >&2
  exit 66
}

# Gets <key> into <out>; returns 4 where nothing is stored there.
fetched() { # key, out
  local status=0
  "${STORE}" get "$1" "$2" || status=$?
  case ${status} in
    0 | 4) return "${status}" ;;
    *) exit "${status}" ;;
  esac
}

stored_sha256() { # key: the SHA-256 the store holds for it, empty where none is stored
  local head status=0
  head=$("${STORE}" head "$1") || status=$?
  case ${status} in
    0) jq -r '.sha256 // ""' <<<"${head}" ;;
    4) printf '' ;;
    *) exit "${status}" ;;
  esac
}

# The signing key's fingerprint or id where the key the host serves is what keeps a signature from
# verifying: an ERRSIG whose code is 9, a missing public key, or a VALIDSIG whose signature time is
# at or after the expiry the served key gives its subkey (GnuPG's doc/DETAILS, both lines). Prints
# nothing otherwise.
behind() { # signature, signed file
  local home
  home=$(mktemp -d -p "${WORK}")
  gpg --homedir "${home}" --batch --quiet --import "${C1_SERVED}" 2>/dev/null
  gpg --homedir "${home}" --batch --with-colons --list-keys >"${WORK}/served.colons"
  # gpg's verdict is read from its status lines, so its exit status, non-zero for any signature it
  # refuses, is not.
  gpg --homedir "${home}" --batch --status-fd 1 --verify "$1" "$2" >"${WORK}/served.status" 2>/dev/null || true
  gpgconf --homedir "${home}" --kill all 2>/dev/null || true # its agent may never have started
  awk -v colons="${WORK}/served.colons" '
    FILENAME == colons {
      split($0, f, ":")
      if (f[1] == "pub" || f[1] == "sub") { expiry = f[7]; pending = 1 }
      else if (f[1] == "fpr" && pending) { expires[f[10]] = expiry; pending = 0 }
      next
    }
    $1 == "[GNUPG:]" && $2 == "ERRSIG" && $8 == 9 { print ($9 != "" && $9 != "-") ? $9 : $3; exit }
    $1 == "[GNUPG:]" && $2 == "VALIDSIG" && $5 ~ /^[0-9]+$/ && expires[$3] ~ /^[0-9]+$/ && $5 + 0 >= expires[$3] + 0 { print $3; exit }
  ' "${WORK}/served.colons" "${WORK}/served.status"
}

sums() { # product, version
  local product=$1 version=$2 id status line why key
  id=$(jq -r --arg p "${product}" '.[$p].repository_id // empty' "${PUBLISHERS}")
  [[ ${id} =~ ^[1-9][0-9]*$ ]] || unproven '%s has no publisher in release/downloads.json' "${product}"
  mkdir -p "${WORK}/release" "${WORK}/published"
  status=0
  # shellcheck disable=SC2310 # fetched returns 0 or 4 itself and exits on any other status
  fetched "${product}/${version}/SHA256SUMS" "${WORK}/release/SHA256SUMS" || status=$?
  ((status == 0)) || unproven '%s/%s/SHA256SUMS is not stored' "${product}" "${version}"
  # shellcheck disable=SC2310 # as above
  fetched "${product}/${version}/SHA256SUMS.asc" "${WORK}/release/SHA256SUMS.asc" || status=$?
  ((status == 0)) || unproven '%s/%s/SHA256SUMS.asc is not stored' "${product}" "${version}"
  # No keyserver is read: the key the host serves is the one its operators hold, and C1's revocation
  # reaches them through it.
  status=0
  "${HERE}/../release-key/verify.sh" certificate "${C1_SERVED}" "${WORK}/published" "${id}:refs/tags/v${version}" \
    "${WORK}/release/SHA256SUMS" >/dev/null 2>"${WORK}/verify.err" || status=$?
  why=$(tail -n 1 "${WORK}/verify.err")
  if ((status != 0)); then
    key=$(behind "${WORK}/release/SHA256SUMS.asc" "${WORK}/release/SHA256SUMS")
    if [[ -n ${key} ]]; then
      printf 'prove.sh: %s/%s/SHA256SUMS.asc is signed by %s, which the key the host serves does not hold live: that key is behind C1'"'"'s\n' \
        "${product}" "${version}" "${key}" >&2
      exit 67
    fi
    unproven '%s/%s/SHA256SUMS.asc is no signature C1 made for %s:refs/tags/v%s: %s' "${product}" "${version}" "${id}" "${version}" "${why}"
  fi
  : >"${WORK}/sums"
  while IFS= read -r line || [[ -n ${line} ]]; do
    [[ ${line} =~ ^([0-9a-f]{64})\ [\ *]([A-Za-z0-9][A-Za-z0-9._+~-]*)$ ]] ||
      unproven '%s/%s/SHA256SUMS holds a line that names no one file: %s' "${product}" "${version}" "${line}"
    printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" >>"${WORK}/sums"
  done <"${WORK}/release/SHA256SUMS"
  [[ -s ${WORK}/sums ]] || unproven '%s/%s/SHA256SUMS names nothing' "${product}" "${version}"
}

release() { # product, version, manifest out
  local product=$1 version=$2 out=$3 status=0 name sha want stored key here_sum why
  # shellcheck disable=SC2310 # fetched returns 0 or 4 itself and exits on any other status
  fetched "${product}/${version}/manifest.json" "${WORK}/manifest.json" || status=$?
  ((status == 0)) || exit 4
  sums "${product}" "${version}"
  status=0
  "${HERE}/page.py" check-manifest "${WORK}/manifest.json" "${product}" "${version}" 2>"${WORK}/shape.err" || status=$?
  why=$(tail -n 1 "${WORK}/shape.err")
  ((status == 0)) || unproven '%s/%s/manifest.json: %s' "${product}" "${version}" "${why}"
  jq -r '.files[] | "\(.sha256) \(.name)"' "${WORK}/manifest.json" >"${WORK}/listed"
  while read -r sha name; do
    # shellcheck disable=SC2310 # it returns its own status
    ! withheld_file "${name}" || unproven '%s/%s/manifest.json lists %s, which withheld-files keeps off the host' "${product}" "${version}" "${name}"
    case ${name} in
      SHA256SUMS | SHA256SUMS.asc)
        here_sum=$(sha256sum <"${WORK}/release/${name}")
        want=${here_sum%% *}
        ;;
      *) want=$(awk -v n="${name}" '$2 == n {print $1; exit}' "${WORK}/sums") ;;
    esac
    [[ -n ${want} && ${sha} == "${want}" ]] || unproven '%s/%s/manifest.json lists %s at a SHA-256 the sums do not give it' "${product}" "${version}" "${name}"
    stored=$(stored_sha256 "${product}/${version}/${name}")
    [[ ${stored} == "${want}" ]] || unproven '%s/%s/%s is not stored at the SHA-256 the sums give it' "${product}" "${version}" "${name}"
  done <"${WORK}/listed"
  while read -r sha name; do
    # shellcheck disable=SC2310 # it returns its own status
    if withheld_file "${name}"; then
      stored=$(stored_sha256 "${product}/${version}/${name}")
      [[ -z ${stored} ]] || unproven '%s/%s/%s is stored, and withheld-files keeps it off the host' "${product}" "${version}" "${name}"
      continue
    fi
    grep -qxF -- "${sha} ${name}" "${WORK}/listed" || unproven '%s/%s/manifest.json does not list %s, which the sums name' "${product}" "${version}" "${name}"
  done <"${WORK}/sums"
  jq -r '.packages[] | "\(.sha256) \(.key)"' "${WORK}/manifest.json" >"${WORK}/packages"
  while read -r sha key; do
    awk -v s="${sha}" '$1 == s {found = 1} END {exit !found}' "${WORK}/sums" ||
      unproven '%s/%s/manifest.json lists %s, which is none of the sums'"'"' files' "${product}" "${version}" "${key}"
    stored=$(stored_sha256 "${key}")
    [[ ${stored} == "${sha}" ]] || unproven '%s is not stored at the SHA-256 the sums give it' "${key}"
  done <"${WORK}/packages"
  signed_day "${WORK}/release/SHA256SUMS.asc" >"${out%.json}.day"
  cp -- "${WORK}/manifest.json" "${out}"
}

main() {
  local self
  self=$(realpath -- "${BASH_SOURCE[0]}")
  HERE=$(dirname -- "${self}")
  # shellcheck source=actions/downloads/lib.sh
  . "${HERE}/lib.sh"
  : "${STORE:?}" "${C1_SERVED:?}" "${PUBLISHERS:?}"
  for tool in gpg gpgconf sqv jq python3 sha256sum awk; do
    command -v "${tool}" >/dev/null 2>&1 || {
      printf '%s not found\n' "${tool}" >&2
      exit 69
    }
  done
  WORK=$(mktemp -d)
  trap '((BASHPID == '"${BASHPID}"')) && rm -rf -- "${WORK}"' EXIT
  case ${1:-} in
    sums)
      (($# == 3)) || {
        printf 'usage: prove.sh sums <product> <version>\n' >&2
        exit 64
      }
      sums "$2" "$3"
      cat -- "${WORK}/sums"
      ;;
    release)
      (($# == 4)) || {
        printf 'usage: prove.sh release <product> <version> <manifest out>\n' >&2
        exit 64
      }
      release "$2" "$3" "$4"
      ;;
    *)
      printf 'usage: prove.sh sums|release ...\n' >&2
      exit 64
      ;;
  esac
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
