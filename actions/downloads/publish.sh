#!/usr/bin/env bash
# Targets: GitHub's Ubuntu runners and the workstation's bash 5.3. Publishes one release of one
# product to the download host, through the store interface STORE, in this order:
#   - its directly fetched files at <product>/<version>/ (windows.sh), and its Linux packages into
#     the apt repository apt/<distribution>/, in suite <release> or, for a pre-release,
#     <release>-preview (apt.sh add), each written once: the same release published again keeps
#     them, and one whose bytes differ is refused before anything is written;
#   - the suite's index again from the packages C1's proven releases name (apt.sh index), refused
#     before it is signed where it leaves out a package of this release, and the product's page,
#     <product>/index.html, from its proven releases and this one (page.py);
#   - its manifest, <product>/<version>/manifest.json, by which a later run counts it held once
#     it proves (prove.sh): a release that stopped before it is published again whole;
#   - last, each proven release's own page, <product>/<version>/index.html (page.py each).
# `publish.sh --refresh` writes again both suites' indexes and the product's pages alone, which every
# run does, so a lost or stale index or page recovers at any publisher's next run. Where PUBLISHED
# names a file, a release's publish adds its packages' keys to it, and a refresh holds both indexes
# to every key it holds: the packages the run published. Where WITHHELD names catch-up.sh's list of
# the releases it passed over as withheld, the product's page states them (page.py).
# The host's own page, index.html, and C1's key at keys/ are its administrators', which no publish
# writes. All of it is written while this publish holds the host's lock (lock.sh), so one
# publish at a time, across every publishing repository, writes the shared indexes.
# Usage: publish.sh [--refresh]
# Environment: STORE; PRODUCT, APT_DISTRIBUTION, APT_RELEASE; GNUPGHOME and SUBKEY (release-key's
# outputs); REPOSITORY_REF (<repository id>:<ref>); RUN (<run id>-<attempt>); prove.sh's C1_SERVED and
# PUBLISHERS; PUBLISHED, WITHHELD and WITHHELD_FILES (catch-up.sh's patterns, one a line), optional; and for a release VERSION (SemVer), CHANNEL
# (`release`, or `preview` for a pre-release), DEBS and FILES (paths, one a line) and PRODUCT_FILE.
# Exit 64 for an input refused, 65 for a file the store holds otherwise or a package of the run its
# index leaves out, the scripts' codes otherwise.
# shellcheck disable=SC2153,SC2154 # the variables above are the step's
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH
[[ "${BASH_SOURCE@a}" == *a* ]] || {
  printf '%s: BASH_SOURCE is set by the environment\n' "$0" >&2
  exit 64
}

# Paths of the host's own beside its products'.
readonly LAYOUT_NAMES=' apt dists pool keys locks by-hash index.html '

listed() { # text: its non-blank lines, one a line
  printf '%s\n' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d'
}

# What a refresh needs as much as a release.
validate_host() {
  [[ ${PRODUCT} =~ ^[a-z0-9][a-z0-9-]*$ && ${LAYOUT_NAMES} != *" ${PRODUCT} "* ]] ||
    refuse 64 'product is lower-case letters, digits and hyphens, and none of%s: [%s]' "${LAYOUT_NAMES% }" "${PRODUCT}"
  [[ ${APT_DISTRIBUTION} =~ ^[a-z][a-z0-9-]*$ && ${APT_RELEASE} =~ ^[a-z][a-z0-9-]*$ ]] ||
    refuse 64 'apt-distribution and apt-release are lower-case names: [%s] [%s]' "${APT_DISTRIBUTION}" "${APT_RELEASE}"
  # An index is told from a package, and either from a product, by these words' places in a key.
  [[ ${LAYOUT_NAMES} != *" ${APT_DISTRIBUTION} "* && ${LAYOUT_NAMES} != *" ${APT_RELEASE} "* ]] ||
    refuse 64 'apt-distribution and apt-release are none of%s: [%s] [%s]' "${LAYOUT_NAMES% }" "${APT_DISTRIBUTION}" "${APT_RELEASE}"
  [[ -n ${GNUPGHOME} && -n ${SUBKEY} ]] || refuse 64 'gnupghome and subkey, from release-key, sign the index'
  [[ ${REPOSITORY_REF} =~ ^[1-9][0-9]*:refs/(tags|heads)/[^[:space:]]+$ ]] || refuse 64 'not a repository id and ref: [%s]' "${REPOSITORY_REF}"
  [[ -f ${C1_SERVED} && -f ${PUBLISHERS} ]] || refuse 64 'no served key or publishers file: [%s] [%s]' "${C1_SERVED}" "${PUBLISHERS}"
  [[ -z ${WITHHELD:-} || -f ${WITHHELD} ]] || refuse 64 'no withheld releases file: [%s]' "${WITHHELD}"
}

validate() {
  local text file name
  validate_host
  [[ ${VERSION} =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ ]] ||
    refuse 64 'version is a SemVer version: [%s]' "${VERSION}"
  case ${CHANNEL} in
    release) [[ ${VERSION%%+*} != *-* ]] || refuse 64 '%s is a pre-release, which goes to channel preview' "${VERSION}" ;;
    preview) [[ ${VERSION%%+*} == *-* ]] || refuse 64 '%s is no pre-release; channel preview holds pre-releases alone' "${VERSION}" ;;
    *) refuse 64 'channel is release or preview: [%s]' "${CHANNEL}" ;;
  esac
  SUITE=${APT_RELEASE}
  [[ ${CHANNEL} == release ]] || SUITE="${APT_RELEASE}-preview"

  debs=() files=()
  text=$(listed "${DEBS}")
  [[ -z ${text} ]] || mapfile -t debs <<<"${text}"
  text=$(listed "${FILES}")
  [[ -z ${text} ]] || mapfile -t files <<<"${text}"
  ((${#debs[@]} + ${#files[@]} > 0)) || refuse 64 'debs and files name nothing to publish'
  declare -A seen=()
  for file in "${files[@]}"; do
    [[ -f ${file} ]] || refuse 64 'no file %s' "${file}"
    name=${file##*/}
    [[ ${name} =~ ^[A-Za-z0-9][A-Za-z0-9._+~-]*$ && ${name} != manifest.json ]] ||
      refuse 64 'a file is named with letters, digits and ._+~- and is not manifest.json: [%s]' "${name}"
    [[ -z ${seen[${name}]+set} ]] || refuse 64 'two files are named %s' "${name}"
    # shellcheck disable=SC2310 # it returns its own status
    ! withheld_file "${name}" || refuse 64 '%s is withheld from the host by withheld-files, so no publish writes it' "${name}"
    seen[${name}]=1
  done
  for file in "${debs[@]}"; do
    [[ -f ${file} && ${file} == *.deb ]] || refuse 64 'no package %s' "${file}"
    "${HERE}/apt.sh" stanza "${file}" x >/dev/null
  done
  [[ -f ${PRODUCT_FILE} ]] || refuse 64 'no product file %s' "${PRODUCT_FILE}"
  "${HERE}/page.py" check "${PRODUCT_FILE}"
}

# The release's manifest as this publish would write it, and the path and bytes of everything it
# writes once.
plan() {
  local file sum size key
  : >"${WORK}/files"
  : >"${WORK}/packages"
  : >"${WORK}/once"
  : >"${WORK}/own"
  for file in "${files[@]}"; do
    sum=$(sha256sum <"${file}")
    size=$(stat -c %s -- "${file}")
    printf '%s %s %s\n' "${file##*/}" "${sum%% *}" "${size}" >>"${WORK}/files"
    printf '%s/%s/%s %s\n' "${PRODUCT}" "${VERSION}" "${file##*/}" "${sum%% *}" >>"${WORK}/once"
  done
  local pool package version architecture named
  for file in "${debs[@]}"; do
    sum=$(sha256sum <"${file}")
    named=$("${HERE}/apt.sh" name "${file}")
    read -r pool package version architecture <<<"${named}"
    key="apt/${APT_DISTRIBUTION}/pool/${SUITE}/${PRODUCT}/${pool}"
    printf '%s %s %s %s %s %s %s\n' "${APT_DISTRIBUTION}" "${SUITE}" "${key}" "${package}" "${version}" "${architecture}" "${sum%% *}" >>"${WORK}/packages"
    printf '%s %s\n' "${key}" "${sum%% *}" >>"${WORK}/once"
    printf '%s\n' "${key}" >>"${WORK}/own"
  done
  "${HERE}/page.py" manifest "${PRODUCT}" "${VERSION}" "${CHANNEL}" "${PRODUCT_FILE}" "${WORK}/files" "${WORK}/packages" >"${WORK}/manifest.json"
  sum=$(sha256sum <"${WORK}/manifest.json")
  printf '%s/%s/manifest.json %s\n' "${PRODUCT}" "${VERSION}" "${sum%% *}" >>"${WORK}/once"
}

# Refuses, before anything is written, a release whose written-once paths hold other bytes.
held_otherwise() {
  local key sum status head stored
  while read -r key sum; do
    status=0
    head=$("${STORE}" head "${key}") || status=$?
    case ${status} in
      0)
        stored=$(jq -r '.sha256 // ""' <<<"${head}")
        [[ ${stored} == "${sum}" ]] || refuse 65 '%s is published already, with other content' "${key}"
        ;;
      4) ;;
      *) exit "${status}" ;;
    esac
  done <"${WORK}/once"
}

# The product's page, from every release of it that proves, and <manifest> for this run's release,
# which is not stored until the page and the index are written.
page() { # [manifest]
  local own=${1:-} listed key version status page_type why file offered
  mkdir -p "${WORK}/pages"
  listed=$("${STORE}" list "${PRODUCT}/")
  while IFS= read -r key; do
    [[ ${key} =~ ^${PRODUCT}/([^/]+)/manifest\.json$ ]] || continue
    version=${BASH_REMATCH[1]}
    [[ -z ${own} || ${version} != "${VERSION}" ]] || continue
    status=0
    "${HERE}/prove.sh" release "${PRODUCT}" "${version}" "${WORK}/pages/${version}.json" 2>"${WORK}/prove.err" || status=$?
    case ${status} in
      0 | 4) ;;
      66 | 67)
        why=$(tail -n 1 "${WORK}/prove.err")
        printf '::warning::%s %s is left off its page: %s\n' "${PRODUCT}" "${version}" "${why}" >&2
        [[ -z ${GITHUB_STEP_SUMMARY:-} ]] || printf -- '- %s %s is left off its page: %s\n' "${PRODUCT}" "${version}" "${why}" >>"${GITHUB_STEP_SUMMARY}"
        ;;
      *) exit "${status}" ;;
    esac
  done <<<"${listed}"
  if [[ -n ${own} ]]; then
    cp -- "${own}" "${WORK}/pages/${VERSION}.json"
    for file in "${files[@]}"; do
      [[ ${file##*/} != SHA256SUMS.asc ]] || signed_day "${file}" >"${WORK}/pages/${VERSION}.day"
    done
  fi
  # The version an administrator names for whoever comes to the page: the newest may be one that not every
  # office takes yet.
  : >"${WORK}/offered"
  status=0
  "${STORE}" get "${PRODUCT}/offered.txt" "${WORK}/offered" || status=$?
  ((status == 0 || status == 4)) || exit "${status}"
  offered=$(tr -d '[:space:]' <"${WORK}/offered")
  status=0
  "${HERE}/page.py" product "${PRODUCT}" "${WORK}/pages" "${WORK}/page.html" "${offered}" ${WITHHELD:+"${WITHHELD}"} || status=$?
  if ((status == 67)); then
    # The last page that was right serves better than one that offers another version than the named.
    printf '::warning::%s/index.html is left as it stands: %s/offered.txt names %s, which does not stand here and prove\n' "${PRODUCT}" "${PRODUCT}" "${offered@Q}" >&2
    return
  fi
  ((status == 0)) || exit "${status}"
  page_type=$(content_type index.html)
  "${STORE}" put "${PRODUCT}/index.html" "${WORK}/page.html" "${page_type}" "${REPLACED}" >/dev/null
}

# Each release's own page, at <product>/<version>/, from what `page` proved. After the manifest, since a version that
# holds a file and no manifest is one whose publish stopped.
release_pages() {
  local page_type file name
  mkdir -p "${WORK}/each"
  "${HERE}/page.py" each "${PRODUCT}" "${WORK}/pages" "${WORK}/each"
  page_type=$(content_type index.html)
  for file in "${WORK}/each"/*.html; do
    [[ -f ${file} ]] || continue
    name=${file##*/}
    "${STORE}" put "${PRODUCT}/${name%.html}/index.html" "${file}" "${page_type}" "${REPLACED}" >/dev/null
  done
}

write() {
  local manifest_type
  plan
  held_otherwise
  if ((${#files[@]} > 0)); then
    "${HERE}/windows.sh" "${PRODUCT}" "${VERSION}" "${files[@]}"
  fi
  if ((${#debs[@]} > 0)); then
    "${HERE}/apt.sh" add "${APT_DISTRIBUTION}" "${SUITE}" "${PRODUCT}" "${debs[@]}"
    "${HERE}/apt.sh" index "${APT_DISTRIBUTION}" "${SUITE}" --require "${WORK}/own"
  fi
  page "${WORK}/manifest.json"
  manifest_type=$(content_type manifest.json)
  put_once "${PRODUCT}/${VERSION}/manifest.json" "${WORK}/manifest.json" "${manifest_type}"
  release_pages
  [[ -z ${PUBLISHED:-} ]] || cat -- "${WORK}/own" >>"${PUBLISHED}"
  printf 'published %s %s (%s): %d files, %d packages\n' "${PRODUCT}" "${VERSION}" "${CHANNEL}" "${#files[@]}" "${#debs[@]}"
}

refresh() {
  local suite
  local -a required=()
  [[ ! -s ${PUBLISHED:-} ]] || required=(--require "${PUBLISHED}")
  for suite in "${APT_RELEASE}" "${APT_RELEASE}-preview"; do
    "${HERE}/apt.sh" index "${APT_DISTRIBUTION}" "${suite}" "${required[@]}"
  done
  page
  release_pages
  printf 'refreshed apt/%s/dists/%s and %s-preview, and %s/index.html\n' "${APT_DISTRIBUTION}" "${APT_RELEASE}" "${APT_RELEASE}" "${PRODUCT}"
}

main() {
  local self
  self=$(realpath -- "${BASH_SOURCE[0]}")
  HERE=$(dirname -- "${self}")
  # shellcheck source=actions/downloads/lib.sh
  . "${HERE}/lib.sh"
  : "${STORE:?}" "${PRODUCT?}" "${APT_DISTRIBUTION?}" "${APT_RELEASE?}" "${GNUPGHOME?}" "${SUBKEY?}" "${REPOSITORY_REF?}" "${RUN?}"
  : "${C1_SERVED?}" "${PUBLISHERS?}"
  for tool in dpkg-deb jq sha256sum stat sed python3 timeout; do
    command -v "${tool}" >/dev/null 2>&1 || refuse 69 '%s not found' "${tool}"
  done
  local mode=${1:-}
  case ${mode} in
    --refresh | --refreshing) validate_host ;;
    '' | --held)
      : "${VERSION?}" "${CHANNEL?}" "${DEBS?}" "${FILES?}" "${PRODUCT_FILE?}"
      validate
      ;;
    *) refuse 64 'usage: publish.sh [--refresh]' ;;
  esac
  WORK=$(mktemp -d)
  trap '((BASHPID == '"${BASHPID}"')) && rm -rf -- "${WORK}"' EXIT
  case ${mode} in
    --held)
      write
      return
      ;;
    --refreshing)
      refresh
      return
      ;;
    *) ;;
  esac
  # Who holds the lock, for any publish that waits on it.
  jq -n --arg repository_ref "${REPOSITORY_REF}" --arg run "${RUN}" --arg product "${PRODUCT}" --arg version "${VERSION:-refresh}" \
    '{holder: "\($repository_ref) run \($run)", product: $product, version: $version}' >"${WORK}/holder.json"
  if [[ ${mode} == --refresh ]]; then
    "${HERE}/lock.sh" run "${WORK}/holder.json" -- "${self}" --refreshing
  else
    "${HERE}/lock.sh" run "${WORK}/holder.json" -- "${self}" --held
  fi
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
