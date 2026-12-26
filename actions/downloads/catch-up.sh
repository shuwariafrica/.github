#!/usr/bin/env bash
# Targets: GitHub's Ubuntu runners' bash. Puts onto the download host every published release of
# this repository that the host does not hold, the run's own tag's among them, in SemVer precedence,
# lowest first, then writes both suites' indexes and the product's page again, which every run does.
#   - The run's own tag names a SemVer version, or the run is refused.
#   - The host serves this action's copy of C1's key, and in it the subkey this run signs with is a
#     live signing subkey; otherwise nothing is published: a subkey renewed or replaced in the
#     vault before the served key carries it would sign indexes that leave this run's releases out.
#   - A release counts as held only where it proves (prove.sh release): its manifest's files stored,
#     its SHA256SUMS signed by C1 for this repository and tag, every file at the SHA-256 the sums
#     give it. A version whose paths hold a manifest that does not prove stops the run red, naming
#     them for the administrators: no honest run can replace what is written once. Where what keeps
#     it from proving is the served key, which lacks the key that signed it or holds that subkey
#     expired before it signed, the run says the served key is behind C1's instead.
#   - Another release whose tag names no SemVer version is warned of and passed over, since no path
#     on the host can hold it; a draft is never one.
#   - release/downloads.json, on the main of shuwariafrica/.github, gives the product to this
#     repository, or the run is refused.
#   - A release whose exact tag that file withholds for this repository and product is passed over
#     where the host stores nothing of it, and stated with its reason in the log, the step summary
#     and the product's page; the releases after it publish. An entry never covers what the host
#     stores: a held release stays carried, with a warning; stored paths that do not prove stop the
#     run as above; and where any path of the version is stored without its manifest, under
#     <product>/<version>/ or as this product's pool package of that version, the run stops red
#     naming them. An entry naming no published release is warned of. A run whose own tag is
#     withheld publishes nothing of it.
#   - Each missing release is proven before anything of it is written: GitHub marks it a pre-release
#     exactly where its version has a pre-release part; release-take's take.sh, at this commit, as
#     its own step runs it, proves its tag signed by an admitted core key, its SHA256SUMS signed by C1
#     for this repository and tag, and every file held to the sums and attested by WORKFLOW; and a
#     pre-release's packages carry its version, the pre-release's `-` written `~`, as their Version,
#     so Debian orders it below its release. publish.sh then publishes it, a pre-release into the
#     preview suite alone.
#   - A file WITHHELD_FILES' patterns match (withheld-files) stays in the release, its sums and
#     their attestation, and off the host and the release's manifest. A pattern that matches no
#     file of a release the run publishes refuses that release before anything of it is written.
# The first release that fails a proof or its publish stops the run red, and none after it is
# published: the host never skips a release. Every index the run writes lists each package it
# published to that index's suite, or the run is red.
# Environment: STORE and its variables; RUN; GITHUB_TOKEN_FILE (a token that reads this repository's
# contents and attestations); REPOSITORY (<owner>/<name>), REPOSITORY_ID,
# TAG (the run's own); WORKFLOW; RUNNER_TEMP; WITHHELD_FILES (withheld-files' text, optional); and
# publish.sh's PRODUCT, PRODUCT_FILE, APT_DISTRIBUTION, APT_RELEASE, GNUPGHOME, SUBKEY and REPOSITORY_REF.
# Exit 64 for a run whose tag is no SemVer version, a withheld-files pattern refused, or one that
# matches no file of a release to publish; 65 for a product release/downloads.json does not give this
# repository, a release that fails a proof, a held path that does not prove, or a withheld release the
# host stores paths of; 66 when the run's own tag has no published release; 70 when the host
# serves another C1 key than this action's, one in which this run's subkey is not live, or one that
# cannot verify a held release, or when release/downloads.json cannot be read or is not of its shape;
# take.sh's and publish.sh's codes pass through for the release that stopped the run.
# shellcheck disable=SC2154 # the variables above are publish-step.sh's
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH
[[ "${BASH_SOURCE@a}" == *a* ]] || {
  printf '%s: BASH_SOURCE is set by the environment\n' "$0" >&2
  exit 64
}

readonly API=https://api.github.com
# Where the organisation states which repository publishes each product and what the host withholds.
readonly STATED="shuwariafrica/.github's release/downloads.json"

# Whether <subkey> is a live signing subkey in <key>: listed, able to sign, neither expired, revoked,
# invalid nor disabled, under a primary that is live too (gpg's colon listing: field 2 the validity,
# 7 the expiry, 12 the capabilities). Prints yes or no.
live_subkey() { # key file, subkey fingerprint
  local home listed now
  home=$(mktemp -d -p "${WORK}")
  listed=$(gpg --homedir "${home}" --batch --with-colons --show-keys "$1" 2>/dev/null)
  gpgconf --homedir "${home}" --kill all 2>/dev/null || true # its agent may never have started
  now=$(date +%s)
  awk -F: -v want="${2^^}" -v now="${now}" '
    $1 == "pub" { primary = $2 !~ /^[erind]$/ && ($7 == "" || $7 + 0 > now); next }
    $1 == "sub" { usable = primary && $2 !~ /^[erind]$/ && $12 ~ /s/ && ($7 == "" || $7 + 0 > now); pending = 1; next }
    $1 == "fpr" && pending { if ($10 == want && usable) { found = 1 } pending = 0 }
    END { print (found ? "yes" : "no") }' <<<"${listed}"
}

# This repository's published releases, `<tag> <prerelease>` a line: every page of the list, drafts
# left out (the list holds them for a token that can push).
published() {
  local page=1 count answer
  : >"${WORK}/published"
  while :; do
    curl --fail-with-body --silent --show-error --header @"${WORK}/github.header" \
      --header 'Accept: application/vnd.github+json' \
      "${API}/repos/${REPOSITORY}/releases?per_page=100&page=${page}" >"${WORK}/page.json"
    answer=$(jq -r '.[] | select(.draft == false) | "\(.tag_name) \(.prerelease)"' "${WORK}/page.json")
    [[ -z ${answer} ]] || printf '%s\n' "${answer}" >>"${WORK}/published"
    count=$(jq 'length' "${WORK}/page.json")
    ((count == 100)) || return 0
    page=$((page + 1))
  done
}

# Reads release/downloads.json at main into <out>. Called in a condition, so curl's status is
# returned.
stated() { # out
  curl --fail-with-body --silent --show-error --retry 4 --header @"${WORK}/github.header" \
    --header 'Accept: application/vnd.github.raw' --output "$1" \
    "${API}/repos/shuwariafrica/.github/contents/release/downloads.json?ref=main"
}

# The record's `publishers`, by product, each naming its repository by id. A record that is not one
# JSON object holding them so fails jq.
publishers() { # record
  jq -s 'if length == 1 and (.[0] | type == "object") and (.[0].publishers | type == "object" and all(.[];
      type == "object" and (.repository_id | type) == "number"))
    then .[0].publishers else error("not the publishers by product") end' "$1"
}

# This repository's and product's entries of the record's `withheld`, `<tag>\t<reason>` a line. An
# array not of its shape, each tag v and SemVer characters and each reason free of line breaks and
# control characters, fails jq, since no line may carry a second entry; the tag's anchors are \A and
# \z, since jq's `$` also matches before a final line feed.
own_withheld() { # record
  jq -r --argjson id "${REPOSITORY_ID}" --arg product "${PRODUCT}" '
    .withheld | if type == "array" and all(.[];
      type == "object" and (.repository_id | type) == "number" and (.product | type) == "string"
      and (.tag | type) == "string" and (.tag | test("\\Av[0-9A-Za-z.+-]+\\z"))
      and (.reason | type) == "string"
      and (.reason | explode | all(. >= 32 and (. < 127 or . > 159) and . != 8232 and . != 8233)))
    then .[] | select(.repository_id == $id and .product == $product) | "\(.tag)\t\(.reason)"
    else error("not the withheld releases") end' "$1"
}

# What the host stores of <version>, one key a line: every key under <product>/<version>/, and this
# product's pool packages, in any suite of this distribution, whose pool name gives that version as
# Debian writes it, the pre-release's `-` as `~` (apt.sh's pool_name, which drops any epoch).
stored_of() { # version
  local version=$1 debian listed key
  debian=${version/-/\~}
  listed=$("${STORE}" list "${PRODUCT}/${version}/")
  [[ -z ${listed} ]] || printf '%s\n' "${listed}"
  listed=$("${STORE}" list "apt/${APT_DISTRIBUTION}/pool/")
  while IFS= read -r key; do
    if [[ ${key} =~ ^apt/"${APT_DISTRIBUTION}"/pool/[^/]+/"${PRODUCT}"/[^_/]+_"${debian}"_[^_/]+\.deb$ ]]; then
      printf '%s\n' "${key}"
    fi
  done <<<"${listed}"
}

# <text> as a Markdown code span whose fence is longer than any run of backticks in it, so the
# text shows as itself and cannot close the span early.
code_span() { # text
  local fence='`'
  while [[ $1 == *"${fence}"* ]]; do
    fence+='`'
  done
  printf '%s %s %s' "${fence}" "$1" "${fence}"
}

# A warning in the log, and the same line in the step summary.
warned() { # printf format, argument...
  local format=$1 line
  shift
  # shellcheck disable=SC2059 # the caller's format
  line=$(printf "${format}" "$@")
  printf '::warning::%s\n' "${line}" >&2
  [[ -z ${GITHUB_STEP_SUMMARY:-} ]] || printf -- '- %s\n' "${line}" >>"${GITHUB_STEP_SUMMARY}"
}

# A release passed over as withheld: stated with its reason in the log and the step summary, and
# kept for the product's page (WITHHELD).
withhold() { # tag, reason
  local span
  printf 'withheld: %s, which this host does not carry: %s\n' "$1" "$2"
  if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
    span=$(code_span "$2")
    printf -- '- %s is withheld; this host does not carry it: %s\n' "$1" "${span}" >>"${GITHUB_STEP_SUMMARY}"
  fi
  jq -nc --arg tag "$1" --arg reason "$2" '{tag: $tag, reason: $reason}' >>"${WORK}/withheld.lines"
}

# release-take's take.sh, under env -i with the pins its own step gives, into a new workspace; the
# token on descriptor 3. Prints the directory the release was placed in. Called in a condition, so
# each command's status is returned.
take() { # tag
  local workspace="${WORK}/take-$1"
  mkdir -m 700 "${workspace}" || return
  env -i PATH=/usr/bin:/bin RUNNER_TEMP="${RUNNER_TEMP}" GITHUB_OUTPUT="${workspace}.output" \
    GITHUB_WORKSPACE="${workspace}" GITHUB_ACTION_PATH="${TAKE_ROOT}" \
    TAKE_REPOSITORY_ID="${REPOSITORY_ID}" TAKE_TAG="$1" TAKE_WORKFLOW="${WORKFLOW}" TAKE_PATH=release \
    "${PINNED[@]}" LC_ALL=C \
    /usr/bin/bash --noprofile --norc "${TAKE_ROOT}/take.sh" 3<"${GITHUB_TOKEN_FILE}" >&2 || return
  printf '%s\n' "${workspace}/release"
}

# The proofs beside the take's: what GitHub marks the release, and, once it is taken, the Version
# its packages give. Called in a condition, so each command's status is returned.
proven_as_versioned() { # version, prerelease flag, release directory (empty before the take)
  local version=$1 flag=$2 directory=$3 pre=false file control want
  [[ ${version%%+*} != *-* ]] || pre=true
  [[ ${flag} == "${pre}" ]] || {
    printf '::error::v%s is marked prerelease=%s at GitHub, and its version says %s\n' "${version}" "${flag}" "${pre}" >&2
    return 65
  }
  [[ -n ${directory} && ${pre} == true ]] || return 0
  want=${version/-/\~}
  for file in "${directory}"/*.deb; do
    [[ -f ${file} ]] || continue
    control=$(dpkg-deb --field "${file}" Version) || return 65
    [[ ${control} == "${want}" ]] || {
      printf '::error::%s gives Version %s, not v%s'"'"'s %s, which Debian orders below its release\n' "${file##*/}" "${control}" "${version}" "${want}" >&2
      return 65
    }
  done
}

# Every file of the release directly fetched but those withheld-files names, and its packages into
# the apt repository too. A pattern that matches no file of the release refuses it before anything
# is written: a pattern that misses the file it was written for would let that file be served.
# Called in a condition, so each command's status is returned.
publish() { # tag, release directory
  local version=${1#v} channel=release file debs files pattern found
  local -a all=() packages=()
  [[ ${version%%+*} != *-* ]] || channel=preview
  while IFS= read -r pattern; do
    [[ -n ${pattern} ]] || continue
    found=no
    for file in "$2"/*; do
      # shellcheck disable=SC2053 # the pattern is a glob
      [[ ! -f ${file} || ${file##*/} != ${pattern} ]] || found=yes
    done
    [[ ${found} == yes ]] || {
      printf '::error::%s holds no file that withheld-files'"'"' pattern %s matches, so nothing of it is published: a pattern is held to the files it keeps off the host\n' "$1" "${pattern}" >&2
      return 64
    }
  done <<<"${WITHHELD_FILES}"
  for file in "$2"/*; do
    [[ -f ${file} ]] || continue
    # shellcheck disable=SC2310 # it returns its own status
    if withheld_file "${file##*/}"; then
      printf 'withheld from the host: %s\n' "${file##*/}"
      continue
    fi
    all+=("${file}")
    [[ ${file} != *.deb ]] || packages+=("${file}")
  done
  files=$(printf '%s\n' "${all[@]}")
  debs=''
  ((${#packages[@]} == 0)) || debs=$(printf '%s\n' "${packages[@]}")
  VERSION="${version}" CHANNEL="${channel}" DEBS="${debs}" FILES="${files}" "${HERE}/publish.sh"
}

main() {
  local self listed line tag version flag status order placed pins token id why live entries reason stored
  local -a tags=() missing=()
  local -A flags=() pin=() withheld=()
  self=$(realpath -- "${BASH_SOURCE[0]}")
  HERE=$(dirname -- "${self}")
  # shellcheck source=actions/downloads/lib.sh
  . "${HERE}/lib.sh"
  TAKE_ROOT=$(cd -- "${HERE}/../release-take" && pwd)
  : "${STORE:?}" "${RUN:?}" "${GITHUB_TOKEN_FILE:?}"
  : "${REPOSITORY:?}" "${REPOSITORY_ID:?}" "${TAG:?}" "${WORKFLOW:?}" "${RUNNER_TEMP:?}" "${PRODUCT:?}" "${SUBKEY:?}"
  for tool in curl jq python3 dpkg-deb cmp gpg gpgconf awk date; do
    command -v "${tool}" >/dev/null 2>&1 || refuse 69 '%s not found' "${tool}"
  done
  [[ ${TAG#v} =~ ${SEMVER} ]] || refuse 64 '%s names no SemVer version, so the host holds no release of it' "${TAG}"
  # One pattern a line, for publish(), and for publish.sh and prove.sh, which inherit it.
  WITHHELD_FILES=$(withheld_patterns "${WITHHELD_FILES:-}")
  export WITHHELD_FILES
  WORK=$(mktemp -d -p "${RUNNER_TEMP}")
  trap '((BASHPID == '"${BASHPID}"')) && rm -rf -- "${WORK}"' EXIT
  umask 077
  token=$(<"${GITHUB_TOKEN_FILE}")
  printf 'Authorization: Bearer %s\n' "${token}" >"${WORK}/github.header"

  # release-take's own pins, which take.sh is given, and its sqv, which release-key's verify.sh
  # needs for every proof the host makes.
  pins=$("${HERE}/pins.py" "${TAKE_ROOT}/action.yml")
  mapfile -t PINNED <<<"${pins}"
  for line in "${PINNED[@]}"; do
    pin[${line%%=*}]=${line#*=}
  done
  "${TAKE_ROOT}/tools.sh" "${WORK}/tools" "${pin[TAKE_GH_URL]}" "${pin[TAKE_GH_SHA256]}" "${pin[TAKE_SQV_URL]}" "${pin[TAKE_SQV_SHA256]}" >&2
  export PATH="${WORK}/tools:${PATH}"

  # The key operators are served, which must be this action's: every signature is held to it.
  status=0
  "${STORE}" get keys/shuwari-release.asc "${WORK}/served.asc" || status=$?
  ((status == 0)) || refuse 70 'the host serves no keys/shuwari-release.asc (exit %s)' "${status}"
  cmp -s -- "${WORK}/served.asc" "${HERE}/../../signing/c1-public.asc" ||
    refuse 70 'the host serves another key at keys/shuwari-release.asc than this action'"'"'s signing/c1-public.asc'
  status=0
  # shellcheck disable=SC2310 # it returns curl's status
  stated "${WORK}/downloads.json" || status=$?
  ((status == 0)) || refuse 70 '%s could not be read at main (curl exit %s)' "${STATED}" "${status}"
  # shellcheck disable=SC2310 # it returns jq's status
  publishers "${WORK}/downloads.json" >"${WORK}/publishers.json" || refuse 70 '%s does not state the publishers by product' "${STATED}"
  id=$(jq -r --arg p "${PRODUCT}" '.[$p].repository_id // empty' "${WORK}/publishers.json")
  [[ ${id} == "${REPOSITORY_ID}" ]] || refuse 65 '%s does not give %s to this repository, %s' "${STATED}" "${PRODUCT}" "${REPOSITORY_ID}"
  # shellcheck disable=SC2310 # it returns jq's status
  entries=$(own_withheld "${WORK}/downloads.json") || refuse 70 '%s does not state the withheld releases in their shape' "${STATED}"
  while IFS=$'\t' read -r tag reason; do
    [[ -z ${tag} ]] || withheld[${tag}]=${reason}
  done <<<"${entries}"
  live=$(live_subkey "${WORK}/served.asc" "${SUBKEY}")
  [[ ${live} == yes ]] ||
    refuse 70 'the served key is behind C1'"'"'s signing subkey %s: an administrator puts the renewed key at the host'"'"'s keys/shuwari-release.asc and in the action'"'"'s copy, then the run is made again' "${SUBKEY}"
  # Each publish adds its packages' keys here, and the closing refresh holds both suites' indexes to
  # them.
  : >"${WORK}/published-packages"
  export C1_SERVED="${WORK}/served.asc" PUBLISHERS="${WORK}/publishers.json" PUBLISHED="${WORK}/published-packages"

  published
  listed=$(grep -E '^v' "${WORK}/published" || true) # a repository with no release yet lists none
  while IFS=' ' read -r tag flag; do
    [[ -n ${tag} ]] || continue
    tags+=("${tag}")
    flags[${tag}]=${flag}
  done <<<"${listed}"
  [[ -n ${flags[${TAG}]+set} ]] || {
    printf '::error::%s has no published release, so nothing is published\n' "${TAG}" >&2
    exit 66
  }
  listed=$(printf '%s\n' "${!withheld[@]}" | sort)
  while IFS= read -r tag; do
    [[ -z ${tag} || -n ${flags[${tag}]+set} ]] ||
      warned '%s withholds %s, which is no published release of %s: the entry changes nothing' "${STATED}" "${tag}" "${REPOSITORY}"
  done <<<"${listed}"
  : >"${WORK}/withheld.lines"
  for tag in "${tags[@]}"; do
    version=${tag#v}
    if [[ ! ${version} =~ ${SEMVER} ]]; then
      printf '::warning::%s names no SemVer version, so the host takes no release from it\n' "${tag}" >&2
      continue
    fi
    status=0
    "${HERE}/prove.sh" release "${PRODUCT}" "${version}" "${WORK}/held.json" 2>"${WORK}/prove.err" || status=$?
    case ${status} in
      0)
        printf 'held: %s\n' "${tag}"
        [[ -z ${withheld[${tag}]+set} ]] ||
          warned '%s withholds %s, which the host carries: an entry never takes down a release the host carries' "${STATED}" "${tag}"
        ;;
      4)
        if [[ -n ${withheld[${tag}]+set} ]]; then
          # No manifest is stored, but a publish writes it last: an entry covers no path the host holds.
          stored=$(stored_of "${version}")
          if [[ -n ${stored} ]]; then
            stored=$(paste -sd ' ' <<<"${stored}")
            printf '::error::%s is withheld, but the host stores paths of it that no entry covers (%s): an administrator removes them, and the run is made again\n' \
              "${tag}" "${stored}" >&2
            exit 65
          fi
          withhold "${tag}" "${withheld[${tag}]}"
        else
          missing+=("${version}")
        fi
        ;;
      66)
        why=$(tail -n 1 "${WORK}/prove.err")
        printf '::error::%s/%s/ holds a release C1 does not prove (%s): an administrator removes its paths, and the run is made again\n' \
          "${PRODUCT}" "${version}" "${why}" >&2
        exit 65
        ;;
      67)
        why=$(tail -n 1 "${WORK}/prove.err")
        printf '::error::%s/%s/ fails its proof because the key the host serves is behind C1'"'"'s (%s): an administrator puts C1'"'"'s renewed key at the host'"'"'s keys/shuwari-release.asc and in the action'"'"'s copy, then the run is made again\n' \
          "${PRODUCT}" "${version}" "${why}" >&2
        exit 70
        ;;
      *) exit "${status}" ;;
    esac
  done
  jq -s . "${WORK}/withheld.lines" >"${WORK}/withheld-releases.json"
  export WITHHELD="${WORK}/withheld-releases.json"
  if ((${#missing[@]} > 0)); then
    order=$(printf '%s\n' "${missing[@]}" | "${HERE}/page.py" order)
    mapfile -t missing <<<"${order}"
    printf 'to publish, in order: %s\n' "${missing[*]}"
  elif [[ -s ${WORK}/withheld.lines ]]; then
    printf 'the host holds every published release not withheld\n'
  else
    printf 'the host holds every published release\n'
  fi
  for version in "${missing[@]}"; do
    status=0
    # shellcheck disable=SC2310 # it returns each command's status
    proven_as_versioned "${version}" "${flags[v${version}]}" '' || status=$?
    if ((status == 0)); then
      # shellcheck disable=SC2310 # take returns each command's status
      placed=$(take "v${version}") || status=$?
    fi
    if ((status == 0)); then
      # shellcheck disable=SC2310 # it returns each command's status
      proven_as_versioned "${version}" "${flags[v${version}]}" "${placed}" || status=$?
    fi
    if ((status != 0)); then
      printf '::error::v%s failed a proof (exit %s); it and every release after it stay off the host\n' "${version}" "${status}" >&2
      exit "${status}"
    fi
    status=0
    # shellcheck disable=SC2310 # publish returns each command's status
    publish "v${version}" "${placed}" || status=$?
    if ((status != 0)); then
      printf '::error::v%s failed to publish (exit %s); it and every release after it stay off the host\n' "${version}" "${status}" >&2
      exit "${status}"
    fi
  done
  "${HERE}/publish.sh" --refresh
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
