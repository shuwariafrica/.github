#!/usr/bin/env bash
# Targets: the workstation's bash 5.3 (Fedora 44). Runs the downloads action's scripts against a
# stand-in for its store on the local filesystem (tests/downloads/store), with keys made here
# standing for C1 in a copy of the tree whose signing/c1-public.asc is the test key's, each case's
# store holding that key; release/downloads.json as a stand-in GitHub answers it; its step
# as the runner runs it (tests/step.sh); store.py's own cases (store_test.py); and an operator's apt,
# in the pinned Ubuntu 26.04 image under `podman run --network none`, against the repository the
# scripts built. Nothing leaves the machine.
# Usage: run.sh [--tree <directory>] [<case>...]
#   --tree  a tree holding actions/downloads and the actions it runs; this repository's by default, or
#           another commit's (`git archive <commit> actions`) to show a case red there.
# Prints `ok` or `FAIL` per case and the counts. Exit 0 when every case named (all by default)
# passed; 1 when one failed; 64 for usage; 69 for an absent tool or image.
# Needs gpg, gpgconf, gpgv, sqv, dpkg-deb, jq, yq (mikefarah's), python3, sha256sum and podman with
# the pinned image pulled.
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH
[[ "${BASH_SOURCE@a}" == *a* ]] || {
  printf '%s: BASH_SOURCE is set by the environment\n' "$0" >&2
  exit 64
}

here=$(realpath -- "${BASH_SOURCE[0]}")
here=$(dirname -- "${here}")
readonly here
# shellcheck source=tests/step.sh
. "${here}/../step.sh"
readonly IMAGE=docker.io/library/ubuntu@sha256:c098726dd9b9733f3e885f8de0ef375206a311b0a317eadc40d347b1115fb944
readonly AZKABAN_ID=1442129357 KUFULI_ID=2000000002
readonly NOTATION=${AZKABAN_ID}:refs/tags/v1.2.3
declare -A input=() over=()
caller=() runner=() direct=()

g() { # home, gpg argument...
  local home=$1
  shift
  gpg --homedir "${work}/keys/${home}" --batch --quiet --pinentry-mode loopback --passphrase '' "$@"
}

key() { # home: a cert-only primary with one signing subkey, as C1 is
  local primary
  mkdir -m 700 "${work}/keys/$1"
  g "$1" --quick-gen-key "C1 <c1@shuwari.africa>" ed25519 cert 2y
  primary=$(g "$1" --with-colons --list-keys | awk -F: '$1 == "fpr" {print $10; exit}')
  g "$1" --quick-add-key "${primary}" ed25519 sign 2y
}

subkey() { # home: the signing subkey's fingerprint
  g "$1" --with-colons --list-keys | awk -F: '$1 == "sub" && $12 ~ /s/ {want = 1; next} $1 == "fpr" && want {print $10; exit}'
}

latest_subkey() { # home: the fingerprint of its last signing subkey
  g "$1" --with-colons --list-keys | awk -F: '$1 == "sub" && $12 ~ /s/ {want = 1; next} $1 == "fpr" && want {last = $10; want = 0} END {print last}'
}

# C1 whose signing subkey, made on 2026-11-01 for a day, was renewed after it lapsed, as the
# second read's renewal probe makes it: the home holds the renewal, and <home>-stale.asc is the key
# as it was exported before it.
renewed_key() { # home
  local primary signing
  mkdir -m 700 "${work}/keys/$1"
  g "$1" --faked-system-time 20261101T000000 --quick-gen-key "C1 <c1@shuwari.africa>" ed25519 cert 2y 2>/dev/null
  primary=$(g "$1" --with-colons --list-keys | awk -F: '$1 == "fpr" {print $10; exit}')
  g "$1" --faked-system-time 20261101T000100 --quick-add-key "${primary}" ed25519 sign 1d 2>/dev/null
  g "$1" --armor --export "${primary}" >"${work}/keys/$1-stale.asc"
  signing=$(subkey "$1")
  g "$1" --quick-set-expire "${primary}" 1y "${signing}"
}

deb() { # package, version, architecture: a package under ${work}/debs, its path printed
  local root="${work}/debs/$1-$2-$3"
  mkdir -p "${root}/DEBIAN" "${root}/usr/share/doc/$1"
  printf '%s %s\n' "$1" "$2" >"${root}/usr/share/doc/$1/release"
  cat >"${root}/DEBIAN/control" <<EOF
Package: $1
Version: $2
Architecture: $3
Maintainer: Shuwari Africa Ltd <releases@shuwari.africa>
Installed-Size: 1
Description: $1, built by the downloads tests
 A package holding one file, at version $2.
EOF
  dpkg-deb --root-owner-group -Zgzip --build "${root}" "${work}/debs/$1_$2_$3.deb" >/dev/null
  printf '%s\n' "${work}/debs/$1_$2_$3.deb"
}

# A release as its repository publishes it, in <directory>: its package, named with the SemVer
# version (a pre-release's hyphen kept) while its control file gives <control>, its installer, its
# certificate, and SHA256SUMS over the three with <signer>'s signature naming <id>:refs/tags/v<version>.
make_release() { # directory, version, signer, control version, package, repository id
  local directory=$1 version=$2 signer=$3 control=$4 package=$5 id=$6 built signing
  mkdir -p "${directory}"
  built=$(deb "${package}" "${control}" amd64)
  cp -- "${built}" "${directory}/${package}_${version}_amd64.deb"
  printf 'an installer, %s %s\n' "${package}" "${version}" >"${directory}/${package}_${version}_x64.msix"
  printf 'a certificate\n' >"${directory}/shuwari-windows-package.cer"
  (cd "${directory}" && sha256sum -- *.deb *.msix *.cer >SHA256SUMS)
  signing=$(subkey "${signer}")
  g "${signer}" --local-user "${signing}!" --sig-notation "repository-ref@shuwari.africa=${id}:refs/tags/v${version}" \
    --armor --detach-sign --output "${directory}/SHA256SUMS.asc" "${directory}/SHA256SUMS"
}

# A release of azkaban (or <package> of <product>) under ${work}/files, its directory printed.
release_files() { # version, [product, package, repository id]
  local directory="${work}/files/${2:-azkaban}-$1"
  make_release "${directory}" "$1" c1 "${1/-/\~}" "${3:-azkaban-app}" "${4:-${AZKABAN_ID}}"
  printf '%s\n' "${directory}"
}

files_of() { # release directory: every file, one a line
  printf '%s\n' "$1"/*
}

debs_of() { # release directory: its packages, one a line
  printf '%s\n' "$1"/*.deb
}

# C1's key as the host serves it (the tree's, or <key>), put into a case's store.
seed() { # store, [key]
  env -i "${direct[@]}" STORE_ROOT="$1" STORE_CALLER=seed "${here}/store" put keys/shuwari-release.asc \
    "${2:-${work}/tree/signing/c1-public.asc}" application/pgp-keys 'public, max-age=60' >/dev/null
}

# The stand-in GitHub's release/downloads.json, with these withheld: an entry for each
# `<repository id>,<product>,<tag>,<reason>`, the reason running to the argument's end.
withholding() { # entry...
  local entry id product tag reason
  for entry in "$@"; do
    IFS=, read -r id product tag reason <<<"${entry}"
    jq -n --argjson id "${id}" --arg product "${product}" --arg tag "${tag}" --arg reason "${reason}" \
      '{repository_id: $id, product: $product, tag: $tag, reason: $reason}'
  done | jq -s --slurpfile p "${work}/publishers.json" '{publishers: $p[0], withheld: .}' >"${work}/github/downloads.json"
}

fresh() { # case name, [the key the host serves]: prints its directory, its store seeded
  local directory="${work}/cases/$1"
  # A name another case took would hand this one that case's store.
  [[ ! -e ${directory} ]] || fail "fresh: ${directory} is another case's"
  mkdir -p "${directory}/store"
  seed "${directory}/store" "${2:-}"
  printf '%s\n' "${directory}"
}

# A copy of the tree under test whose signing/c1-public.asc is <key>: the action's copy beside a
# host that serves that key.
tree_with_key() { # case directory, key
  cp -R -- "${work}/tree" "$1/tree"
  cp -- "$2" "$1/tree/signing/c1-public.asc"
}

# Puts <file> into a case's store as any holder of the bucket's key can, not through the action.
planted() { # store, key, file
  env -i "${direct[@]}" STORE_ROOT="$1" STORE_CALLER=writer "${here}/store" put "$2" "$3" application/octet-stream \
    'public, max-age=31536000, immutable' --create >/dev/null
}

fail() {
  printf '    %s\n' "$@" >&2
  return 1
}

# Runs publish.sh as the catch-up does, under env -i, for at most publish_bound seconds, against the
# stand-in store at <case>/store, with publish_mode as its argument; each NAME=value after the name
# replaces that variable. Leaves <name>.status, .stdout and .stderr.
publish_bound=600 publish_mode=
publish() { # case directory, run name, NAME=value...
  local directory=$1 name=$2 status=0
  shift 2
  timeout --kill-after=10 "${publish_bound}" env -i "${direct[@]}" STORE_ROOT="${directory}/store" STORE_CALLER="${name}" \
    PRODUCT=azkaban VERSION=1.2.3 CHANNEL=release DEBS="${debs_123}" FILES="${files_123}" \
    PRODUCT_FILE="${product_file}" APT_DISTRIBUTION=ubuntu APT_RELEASE=resolute \
    GNUPGHOME="${work}/keys/c1" SUBKEY="${sub_c1}" REPOSITORY_REF="${NOTATION}" RUN=1-1 \
    GITHUB_STEP_SUMMARY="${directory}/${name}.summary" "$@" \
    bash --noprofile --norc "${work}/tree/actions/downloads/publish.sh" ${publish_mode:+"${publish_mode}"} \
    >"${directory}/${name}.stdout" 2>"${directory}/${name}.stderr" </dev/null || status=$?
  printf '%s\n' "${status}" >"${directory}/${name}.status"
}

# publish.sh --refresh, as the catch-up ends every run.
refresh() { # case directory, run name, NAME=value...
  publish_mode=--refresh publish "$@"
}

expect() { # case directory, run name, exit status, text stdout or stderr must hold
  local status tail
  status=$(<"$1/$2.status")
  tail=$(tail -n 5 "$1/$2.stderr")
  [[ ${status} == "$3" ]] || fail "$2: exit ${status}, not $3" "${tail}"
  grep -qF -- "$4" "$1/$2.stdout" "$1/$2.stderr" || fail "$2: neither stdout nor stderr holds: $4" "${tail}"
}

has() { # store, key...
  local store=$1 key
  shift
  for key in "$@"; do
    [[ -f ${store}/${key} && -f ${store}/.meta/${key}.json ]] || fail "the store holds no ${key}"
  done
}

lacks() { # store, key...
  local store=$1 key
  shift
  for key in "$@"; do
    [[ ! -e ${store}/.meta/${key}.json ]] || fail "the store holds ${key}"
  done
}

# Puts <file> at <key> as R2 would hold it, by the stand-in's own layout: a key the store's put
# refuses, which a writer's request to R2 itself can still make.
stored_raw() { # store, key, file
  local sum etag now directory
  directory=$(dirname -- "$1/$2")
  mkdir -p -- "${directory}"
  directory=$(dirname -- "$1/.meta/$2")
  mkdir -p -- "${directory}"
  cp -- "$3" "$1/$2"
  sum=$(sha256sum <"$3")
  etag=$(md5sum <"$3")
  now=$(date +%s)
  jq -n --arg e "\"${etag%% *}\"" --arg s "${sum%% *}" --argjson t "${now}" \
    '{etag: $e, sha256: $s, content_type: "application/octet-stream", cache_control: "public, max-age=31536000, immutable", last_modified: $t}' \
    >"$1/.meta/$2.json"
}

# Plants every file of <directory> at azkaban/<version>/, and the manifest page.py writes for them
# with no package, as a writer can.
planted_release() { # store, version, release directory
  local file name sum size
  : >"$3.files"
  : >"$3.packages"
  for file in "$3"/*; do
    name=${file##*/}
    planted "$1" "azkaban/$2/${name}" "${file}"
    sum=$(sha256sum <"${file}")
    size=$(stat -c %s -- "${file}")
    printf '%s %s %s\n' "${name}" "${sum%% *}" "${size}" >>"$3.files"
  done
  python3 -I "${work}/tree/actions/downloads/page.py" manifest azkaban "$2" release "${product_file}" "$3.files" "$3.packages" >"$3.manifest"
  planted "$1" "azkaban/$2/manifest.json" "$3.manifest"
}

# Removes <key> from the stand-in store, as the owner's delete of it would.
removed() { # store, key
  rm -f -- "${1:?}/${2:?}" "${1:?}/.meta/${2:?}.json"
}

meta_is() { # store, key, field, expected
  local got
  got=$(jq -r --arg f "$3" '.[$f]' "$1/.meta/$2.json")
  [[ ${got} == "$4" ]] || fail "$2: $3 is ${got}, not $4"
}

# The versions of a package a suite's Packages lists, sorted, one space between.
versions() { # store, suite, package
  awk -v want="$3" '$1 == "Package:" {p = $2} $1 == "Version:" && p == want {print $2}' \
    "$1/apt/ubuntu/dists/$2/main/binary-amd64/Packages" | sort | paste -sd ' '
}

versions_are() { # store, suite, package, expected
  local got
  got=$(versions "$1" "$2" "$3")
  [[ ${got} == "$4" ]] || fail "$2 lists $3 at [${got}], not [$4]"
}

holds() { # file, fixed text
  grep -qF -- "$2" "$1" || fail "${1##*/} does not hold: $2"
}

holds_line() { # file, line
  grep -qx -- "$2" "$1" || fail "${1##*/} holds no line: $2"
}

lacks_text() { # file, fixed text
  if grep -qF -- "$2" "$1"; then
    fail "${1##*/} holds: $2"
  fi
}

verifies() { # store, suite: InRelease and Release.gpg verify under the test C1's public key alone
  local dists="$1/apt/ubuntu/dists/$2"
  gpgv --quiet --keyring "${work}/c1.gpg" "${dists}/Release.gpg" "${dists}/Release" 2>/dev/null || fail "$2: Release.gpg does not verify"
  gpgv --quiet --keyring "${work}/c1.gpg" "${dists}/InRelease" 2>/dev/null || fail "$2: InRelease does not verify"
}

# The keys one caller wrote, by successful puts, outside the paths <skip> matches.
puts() { # store, caller, skip
  awk -v c="$2" -v skip="$3" '$2 == c && $3 == "put" && $5 == 0 && $4 !~ skip {print $4}' "$1/.calls" | paste -sd ' '
}

# When one caller's last successful put of <key> was made.
put_at() { # store, caller, key
  awk -v c="$2" -v k="$3" '$2 == c && $3 == "put" && $4 == k && $5 == 0 {t = $1} END {print t}' "$1/.calls"
}

case_a_release_lays_out_the_store() {
  local d s sum size first manifest written index page held
  d=$(fresh release)
  s="${d}/store"
  publish "${d}" run
  expect "${d}" run 0 'published azkaban 1.2.3 (release): 5 files, 1 packages'
  has "${s}" azkaban/1.2.3/azkaban-app_1.2.3_x64.msix azkaban/1.2.3/shuwari-windows-package.cer azkaban/1.2.3/SHA256SUMS \
    azkaban/1.2.3/SHA256SUMS.asc azkaban/1.2.3/azkaban-app_1.2.3_amd64.deb azkaban/1.2.3/manifest.json azkaban/index.html \
    apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.3_amd64.deb \
    apt/ubuntu/dists/resolute/InRelease apt/ubuntu/dists/resolute/Release apt/ubuntu/dists/resolute/Release.gpg \
    apt/ubuntu/dists/resolute/main/binary-amd64/Packages apt/ubuntu/dists/resolute/main/binary-amd64/Packages.gz
  # The host's page and C1's key are its administrators': no publish writes them; and no stanza
  # is stored beside a package.
  lacks "${s}" locks/publish index.html apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.3_amd64.deb.stanza
  written=$(puts "${s}" run '^(azkaban/|apt/|locks/publish$)')
  [[ -z ${written} ]] || fail "the publish put ${written}, outside its own paths"
  # The manifest, by which a later run counts the release held, is put last.
  manifest=$(put_at "${s}" run azkaban/1.2.3/manifest.json)
  index=$(put_at "${s}" run apt/ubuntu/dists/resolute/InRelease)
  page=$(put_at "${s}" run azkaban/index.html)
  held=$(python3 -I -c 'import sys; print(float(sys.argv[1]) > max(float(sys.argv[2]), float(sys.argv[3])))' "${manifest}" "${index}" "${page}")
  [[ ${held} == True ]] || fail "the manifest was put at ${manifest}, before the index (${index}) or the page (${page})"
  meta_is "${s}" apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.3_amd64.deb cache_control 'public, max-age=31536000, immutable'
  meta_is "${s}" azkaban/1.2.3/azkaban-app_1.2.3_x64.msix cache_control 'public, max-age=31536000, immutable'
  meta_is "${s}" apt/ubuntu/dists/resolute/InRelease cache_control 'public, max-age=60'
  meta_is "${s}" azkaban/index.html cache_control 'public, max-age=60'
  meta_is "${s}" apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.3_amd64.deb content_type application/vnd.debian.binary-package
  meta_is "${s}" azkaban/1.2.3/azkaban-app_1.2.3_x64.msix content_type application/msix
  first=$(head -n 1 "${s}/apt/ubuntu/dists/resolute/main/binary-amd64/Packages")
  [[ ${first} == 'Package: azkaban-app' ]] || fail "a stanza begins ${first}"
  sum=$(sha256sum <"${rel_123}/azkaban-app_1.2.3_amd64.deb")
  holds_line "${s}/apt/ubuntu/dists/resolute/main/binary-amd64/Packages" 'Filename: pool/resolute/azkaban/azkaban-app_1.2.3_amd64.deb'
  holds_line "${s}/apt/ubuntu/dists/resolute/main/binary-amd64/Packages" "SHA256: ${sum%% *}"
  size=$(stat -c %s "${rel_123}/azkaban-app_1.2.3_amd64.deb")
  holds_line "${s}/apt/ubuntu/dists/resolute/main/binary-amd64/Packages" "Size: ${size}"
  lacks_text "${s}/apt/ubuntu/dists/resolute/main/binary-amd64/Packages" 'MD5sum:'
  holds_line "${s}/apt/ubuntu/dists/resolute/Release" 'Suite: resolute'
  holds_line "${s}/apt/ubuntu/dists/resolute/Release" 'Acquire-By-Hash: yes'
  sum=$(sha256sum <"${s}/apt/ubuntu/dists/resolute/main/binary-amd64/Packages")
  size=$(stat -c %s "${s}/apt/ubuntu/dists/resolute/main/binary-amd64/Packages")
  holds_line "${s}/apt/ubuntu/dists/resolute/Release" " ${sum%% *} ${size} main/binary-amd64/Packages"
  has "${s}" "apt/ubuntu/dists/resolute/main/binary-amd64/by-hash/SHA256/${sum%% *}"
  lacks_text "${s}/apt/ubuntu/dists/resolute/Release" 'Valid-Until:'
  verifies "${s}" resolute
  manifest=$(jq -c '[.channel, (.files | length), (.packages | map(.key))]' "${s}/azkaban/1.2.3/manifest.json")
  [[ ${manifest} == '["release",5,["apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.3_amd64.deb"]]' ]] || fail "the manifest holds ${manifest}"
}

case_a_pre_release_stays_in_its_own_suite() {
  local d s
  d=$(fresh preview)
  s="${d}/store"
  publish "${d}" release
  expect "${d}" release 0 'published azkaban 1.2.3'
  publish "${d}" preview VERSION=1.3.0-alpha.1 CHANNEL=preview DEBS="${debs_130a1}" FILES="${files_130a1}"
  expect "${d}" preview 0 'published azkaban 1.3.0-alpha.1 (preview): 5 files, 1 packages'
  # Debian's own name for the package, from its control file, beside its release's asset name.
  has "${s}" apt/ubuntu/pool/resolute-preview/azkaban/azkaban-app_1.3.0~alpha.1_amd64.deb azkaban/1.3.0-alpha.1/azkaban-app_1.3.0-alpha.1_amd64.deb
  holds_line "${s}/apt/ubuntu/dists/resolute-preview/main/binary-amd64/Packages" 'Filename: pool/resolute-preview/azkaban/azkaban-app_1.3.0~alpha.1_amd64.deb'
  versions_are "${s}" resolute azkaban-app 1.2.3
  versions_are "${s}" resolute-preview azkaban-app 1.3.0~alpha.1
  verifies "${s}" resolute-preview
  # From 1.0.0 on the page offers the release, and says nothing of a pre-release of the next.
  holds "${s}/azkaban/index.html" '>Download Azkaban 1.2.3</a>'
  lacks_text "${s}/azkaban/index.html" '1.3.0-alpha.1'
}

# Before 1.0.0 an older release need not work with what stands today, so the page offers the newest
# version, a pre-release or not, with the day C1 signed it, and names no other.
case_before_one_the_page_offers_the_newest_and_no_other() {
  local d version page
  d=$(fresh newest)
  mkdir "${d}/pages"
  printf 'Azkaban-setup.exe %064d 53312304\n' 0 >"${d}/files"
  : >"${d}/packages"
  for version in 0.1.1:release 0.2.0-alpha.9:preview 0.2.0-alpha.10:preview; do
    "${work}/tree/actions/downloads/page.py" manifest azkaban "${version%:*}" "${version#*:}" "${product_file}" "${d}/files" "${d}/packages" >"${d}/pages/${version%:*}.json"
  done
  printf '2026-12-27\n' >"${d}/pages/0.2.0-alpha.10.day"
  page="${d}/page.html"
  "${work}/tree/actions/downloads/page.py" product azkaban "${d}/pages" "${page}" ''
  holds "${page}" 'href="/azkaban/0.2.0-alpha.10/Azkaban-setup.exe">Download Azkaban 0.2.0-alpha.10</a>'
  holds "${page}" 'Azkaban-setup.exe, 53 MB, 27 December 2026'
  lacks_text "${page}" '0.1.1'
  lacks_text "${page}" '0.2.0-alpha.9'
}

case_an_older_release_published_later_joins_the_index() {
  local d s
  d=$(fresh older)
  s="${d}/store"
  publish "${d}" newer
  publish "${d}" older VERSION=1.1.0 DEBS="${debs_110}" FILES="${files_110}"
  expect "${d}" older 0 'published azkaban 1.1.0 (release)'
  versions_are "${s}" resolute azkaban-app '1.1.0 1.2.3'
  holds "${s}/azkaban/index.html" '>Download Azkaban 1.2.3</a>'
  lacks_text "${s}/azkaban/index.html" '1.1.0'
}

# The same release published again, its index the same, keeps every object written once, its
# index's by-hash copies among them, and writes again only the canonical index files, the product's
# page and the release's own, and the lock.
case_the_same_release_again_writes_nothing_new() {
  local d s before after written
  d=$(fresh again)
  s="${d}/store"
  publish "${d}" first
  before=$(cd "${s}/.meta" && find azkaban/1.2.3 apt/ubuntu/pool apt/ubuntu/dists/resolute/main/binary-amd64/by-hash -type f ! -name index.html.json -print0 | sort -z | xargs -0 sha256sum)
  publish "${d}" second
  expect "${d}" second 0 'kept azkaban/1.2.3/manifest.json'
  after=$(cd "${s}/.meta" && find azkaban/1.2.3 apt/ubuntu/pool apt/ubuntu/dists/resolute/main/binary-amd64/by-hash -type f ! -name index.html.json -print0 | sort -z | xargs -0 sha256sum)
  [[ ${before} == "${after}" ]] || fail 'a written-once object changed'
  written=$(puts "${s}" second '^(locks/publish|azkaban/(1[.]2[.]3/)?index[.]html|apt/ubuntu/dists/resolute/(InRelease|Release|Release[.]gpg|main/binary-amd64/Packages|main/binary-amd64/Packages[.]gz))$')
  [[ -z ${written} ]] || fail "the second run put ${written}"
}

# A by-hash copy whose bytes are not the ones its name gives, put there before it was written once,
# stops the next publish of that index, which names it, before the index's canonical files.
case_a_by_hash_copy_that_is_not_its_name_stops_the_run() {
  local d s sum key other written
  d=$(fresh by-hash)
  s="${d}/store"
  publish "${d}" first
  sum=$(sha256sum <"${s}/apt/ubuntu/dists/resolute/main/binary-amd64/Packages")
  key="apt/ubuntu/dists/resolute/main/binary-amd64/by-hash/SHA256/${sum%% *}"
  has "${s}" "${key}"
  other="${d}/other"
  printf 'Package: planted\n' >"${other}"
  env -i "${direct[@]}" STORE_ROOT="${s}" STORE_CALLER=writer "${here}/store" put "${key}" "${other}" text/plain \
    'public, max-age=31536000, immutable' >/dev/null
  publish "${d}" second
  expect "${d}" second 65 "${key} holds other bytes than its name gives: an administrator removes it, and the run is made again"
  written=$(puts "${s}" second '^(locks/publish)$')
  [[ -z ${written} ]] || fail "the stopped run put ${written}"
}

case_a_release_with_other_bytes_is_refused_before_any_write() {
  local d s files written
  d=$(fresh other-bytes)
  s="${d}/store"
  publish "${d}" first
  files="${work}/files/changed"
  mkdir -p "${files}"
  # A file the store lacks, listed before the one it holds otherwise, which a publish that checked
  # nothing before writing would put before its refusal.
  printf 'a file the first run lacked\n' >"${files}/added.txt"
  printf 'other sums\n' >"${files}/SHA256SUMS"
  publish "${d}" second FILES="${files}/added.txt"$'\n'"${files}/SHA256SUMS"
  expect "${d}" second 65 'is published already, with other content'
  written=$(puts "${s}" second '^$')
  [[ ${written} == locks/publish ]] || fail "the refused run put ${written}"
  lacks "${s}" locks/publish azkaban/1.2.3/added.txt
}

case_a_deleted_index_is_written_again_by_the_same_publish() {
  local d s key listed
  local -a keys
  d=$(fresh recover)
  s="${d}/store"
  publish "${d}" newer
  publish "${d}" older VERSION=1.1.0 DEBS="${debs_110}" FILES="${files_110}"
  listed=$(cd "${s}/.meta" && find apt/ubuntu/dists -type f -name '*.json' | sed 's/\.json$//')
  mapfile -t keys <<<"${listed}"
  for key in "${keys[@]}"; do
    removed "${s}" "${key}"
  done
  lacks "${s}" apt/ubuntu/dists/resolute/InRelease apt/ubuntu/dists/resolute/main/binary-amd64/Packages
  publish "${d}" again
  expect "${d}" again 0 'indexed apt/ubuntu/dists/resolute: 2 packages'
  versions_are "${s}" resolute azkaban-app '1.1.0 1.2.3'
  verifies "${s}" resolute
}

# The format's "Packages" indices: "Each stanza shall begin with a "Package" field".
case_a_stanza_begins_with_package_whatever_the_control_order() {
  local d root first named status=0
  d=$(fresh order)
  root="${work}/debs/order"
  mkdir -p "${root}/DEBIAN"
  printf 'Version: 1.0.0\nArchitecture: amd64\nPackage: ordered\nMaintainer: Shuwari Africa Ltd <releases@shuwari.africa>\nDescription: fields out of order\n' >"${root}/DEBIAN/control"
  dpkg-deb --root-owner-group -Zgzip --build "${root}" "${d}/ordered.deb" >/dev/null
  env -i PATH=/usr/bin:/bin bash --noprofile --norc "${work}/tree/actions/downloads/apt.sh" stanza "${d}/ordered.deb" pool/x/ordered.deb \
    >"${d}/run.stdout" 2>"${d}/run.stderr" </dev/null || status=$?
  [[ ${status} == 0 ]] || fail "apt.sh stanza: exit ${status}" "$(<"${d}/run.stderr")"
  first=$(head -n 1 "${d}/run.stdout")
  [[ ${first} == 'Package: ordered' ]] || fail "the stanza begins ${first}"
  named=$(grep -c '^Package:' "${d}/run.stdout")
  [[ ${named} == 1 ]] || fail "the stanza names its package ${named} times"
}

# apt.sh index ubuntu resolute run as the publish runs it, against <store>; each NAME=value after
# the store replaces that variable.
index_direct() { # case directory, run name, store, NAME=value...
  local directory=$1 name=$2 store=$3 status=0
  shift 3
  env -i "${direct[@]}" STORE_ROOT="${store}" STORE_CALLER="${name}" GNUPGHOME="${work}/keys/c1" SUBKEY="${sub_c1}" \
    REPOSITORY_REF="${NOTATION}" GITHUB_STEP_SUMMARY="${directory}/${name}.summary" "$@" \
    bash --noprofile --norc "${work}/tree/actions/downloads/apt.sh" index ubuntu resolute \
    >"${directory}/${name}.stdout" 2>"${directory}/${name}.stderr" </dev/null || status=$?
  printf '%s\n' "${status}" >"${directory}/${name}.status"
}

# A package no proven release names, put into the pool by a holder of the bucket's key, stays out of every
# signed index, and is named in an annotation and the step summary; the run is not made red by it.
case_an_unproven_package_stays_out_of_the_signed_index() {
  local d s planted_deb
  d=$(fresh unproven)
  s="${d}/store"
  planted_deb=$(deb azkaban-app 9.9.9 amd64)
  planted "${s}" apt/ubuntu/pool/resolute/azkaban/azkaban-app_9.9.9_amd64.deb "${planted_deb}"
  publish "${d}" run
  expect "${d}" run 0 'published azkaban 1.2.3 (release)'
  versions_are "${s}" resolute azkaban-app 1.2.3
  verifies "${s}" resolute
  holds "${d}/run.stderr" '::warning::apt.sh: apt/ubuntu/pool/resolute/azkaban/azkaban-app_9.9.9_amd64.deb is no file of a release C1 proves for azkaban in resolute'
  # shellcheck disable=SC2016 # the summary's Markdown code span, not an expansion
  holds "${d}/run.summary" '`apt/ubuntu/pool/resolute/azkaban/azkaban-app_9.9.9_amd64.deb` is no file of a release C1 proves for azkaban in resolute'
}

# A stanza a writer stores beside a proven package, whose file fields are the package's own but which
# changes its Depends and adds a paragraph, never reaches the signed index; and the same package at
# a key its control fields do not name is left out. Each listed stanza is made from the package.
case_a_stored_stanza_never_reaches_the_signed_index() {
  local d s packages named
  d=$(fresh stanza)
  s="${d}/store"
  publish "${d}" first
  packages="${s}/apt/ubuntu/dists/resolute/main/binary-amd64/Packages"
  {
    sed '/^Description:/i Depends: planted-dependency' "${packages}"
    printf '\nPackage: planted\nVersion: 1\nArchitecture: amd64\nFilename: pool/resolute/azkaban/planted.deb\nSize: 1\nSHA256: %064d\nDescription: planted\n' 0
  } >"${d}/planted.stanza"
  holds_line "${d}/planted.stanza" 'Depends: planted-dependency'
  planted "${s}" apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.3_amd64.deb.stanza "${d}/planted.stanza"
  planted "${s}" apt/ubuntu/pool/resolute/azkaban/azkaban-app_9.9.9_amd64.deb "${rel_123}/azkaban-app_1.2.3_amd64.deb"
  refresh "${d}" again
  expect "${d}" again 0 'indexed apt/ubuntu/dists/resolute: 1 packages'
  lacks_text "${packages}" 'planted'
  named=$(grep -c '^Package:' "${packages}")
  [[ ${named} == 1 ]] || fail "Packages holds ${named} stanzas, not 1"
  versions_are "${s}" resolute azkaban-app 1.2.3
  holds "${d}/again.stderr" 'apt/ubuntu/pool/resolute/azkaban/azkaban-app_9.9.9_amd64.deb is not at the pool name its control fields give, azkaban-app_1.2.3_amd64.deb'
  verifies "${s}" resolute
}

# A writer's copy of another product's proven package, under its own pool path, is no file of a
# release of its own product, and stays out.
case_a_package_is_listed_for_its_own_products_release_alone() {
  local d s
  d=$(fresh own-product)
  s="${d}/store"
  planted "${s}" apt/ubuntu/pool/resolute/kufuli/azkaban-app_1.2.3_amd64.deb "${rel_123}/azkaban-app_1.2.3_amd64.deb"
  publish "${d}" run
  expect "${d}" run 0 'published azkaban 1.2.3 (release)'
  versions_are "${s}" resolute azkaban-app 1.2.3
  holds "${d}/run.stderr" 'apt/ubuntu/pool/resolute/kufuli/azkaban-app_1.2.3_amd64.deb is no file of a release C1 proves for kufuli in resolute'
}

# No one object at a package's key stops a suite's index: a proven file that is no package, a key
# the store does not read, and a key whose newline the store's list prints encoded are each left out
# and named, and the index is written.
case_no_object_at_a_package_key_stops_the_index() {
  local d s pool=apt/ubuntu/pool/resolute/azkaban
  d=$(fresh one-object)
  s="${d}/store"
  publish "${d}" first
  planted "${s}" "${pool}/azkaban-app_1.2.3_x64.deb" "${rel_123}/azkaban-app_1.2.3_x64.msix"
  stored_raw "${s}" "${pool}/a b.deb" "${rel_123}/azkaban-app_1.2.3_amd64.deb"
  stored_raw "${s}" "${pool}/c"$'\n'"d.deb" "${rel_123}/azkaban-app_1.2.3_amd64.deb"
  refresh "${d}" again
  expect "${d}" again 0 'indexed apt/ubuntu/dists/resolute: 1 packages'
  versions_are "${s}" resolute azkaban-app 1.2.3
  holds "${d}/again.stderr" "${pool}/azkaban-app_1.2.3_x64.deb (a file of azkaban 1.2.3) is no package this index lists: ${pool}/azkaban-app_1.2.3_x64.deb is no ar archive"
  holds "${d}/again.stderr" "${pool}/a%20b.deb is no key the store reads"
  holds "${d}/again.stderr" "${pool}/c%0Ad.deb is no key the store reads"
  # shellcheck disable=SC2016 # the summary's Markdown code span, not an expansion
  holds "${d}/again.summary" '`'"${pool}"'/a%20b.deb` is no key the store reads'
  verifies "${s}" resolute
}

# Two publishes at once: a's package reaches the pool four seconds late, and b's listing of the pool
# is answered fourteen seconds late, so without the lock b lists before a's package is there and
# writes the last index, which lacks it.
case_two_concurrent_publishes_take_turns() {
  local d s a b
  d=$(fresh concurrent)
  s="${d}/store"
  publish "${d}" a STORE_POOL_DELAY=4 &
  a=$!
  publish "${d}" b STORE_LIST_DELAY=14 PRODUCT=kufuli VERSION=2.0.0 DEBS="${debs_kufuli}" FILES="${files_kufuli}" \
    REPOSITORY_REF="${KUFULI_ID}:refs/tags/v2.0.0" &
  b=$!
  wait "${a}"
  wait "${b}"
  expect "${d}" a 0 'published azkaban 1.2.3'
  expect "${d}" b 0 'published kufuli 2.0.0'
  versions_are "${s}" resolute azkaban-app 1.2.3
  versions_are "${s}" resolute kufuli-app 2.0.0
  grep -qF 'lock: held by' "${d}/a.stderr" "${d}/b.stderr" || fail 'neither publish waited on the other'
  # Each caller's writes of the shared index lie inside its own hold, and the holds do not overlap.
  python3 -I - "${s}/.calls" <<'EOF' || fail 'the two publishes wrote the shared paths at once'
import sys
calls = [line.split() for line in open(sys.argv[1])]
holds = {}
for t, caller, op, key, status in calls:
    if key == "locks/publish" and status == "0" and op in ("put", "delete"):
        holds.setdefault(caller, []).append(float(t))
(a_start, a_end), (b_start, b_end) = holds["a"], holds["b"]
assert a_end < b_start or b_end < a_start, holds
for t, caller, op, key, status in calls:
    if op == "put" and status == "0" and key.startswith("apt/ubuntu/dists/"):
        start, end = holds[caller]
        assert start < float(t) < end, (caller, key, t, holds)
EOF
}

# A dead job's lock is taken over once the fixed lease has passed since it was put, whatever lease
# its body claims.
case_a_dead_publishs_lock_is_taken_over() {
  local d s now
  d=$(fresh dead)
  s="${d}/store"
  mkdir -p "${s}/locks" "${s}/.meta/locks"
  printf '{"holder":"a job that died","lease":99999999,"token":"9-9:dead"}' >"${s}/locks/publish"
  now=$(date +%s)
  jq -n --argjson t "$((now - 4000))" '{etag: "\"dead\"", sha256: "x", content_type: "application/json", cache_control: "no-store", last_modified: $t}' \
    >"${s}/.meta/locks/publish.json"
  # Taken over at once: a publish that waited for the dead hold would outlast this bound.
  publish_bound=90 publish "${d}" run
  expect "${d}" run 0 'published azkaban 1.2.3'
  holds "${d}/run.stderr" 'lock: taken over from a hold that ended'
  lacks "${s}" locks/publish
}

lock_run() { # case directory, NAME=value...: lock.sh over a command that does nothing, for at most 60 seconds
  local d=$1 status=0
  shift
  printf '{"holder":"this"}' >"${d}/holder.json"
  timeout --kill-after=10 60 env -i "${direct[@]}" STORE_ROOT="${d}/store" RUN=1-1 "$@" \
    bash --noprofile --norc "${work}/tree/actions/downloads/lock.sh" run "${d}/holder.json" -- true \
    >"${d}/run.stdout" 2>"${d}/run.stderr" </dev/null || status=$?
  printf '%s\n' "${status}" >"${d}/run.status"
}

# The store's resend of a take whose first attempt took effect meets that lock with 412: its token is
# this take's, so it is held, not waited on until its lease.
case_a_resent_take_holds_the_lock_it_made() {
  local d
  d=$(fresh resent)
  lock_run "${d}" STORE_LOCK_RESENT=1
  expect "${d}" run 0 "lock: held, by this take's own put sent again"
  holds "${d}/run.stderr" 'lock: released'
  lacks "${d}/store" locks/publish
}

case_a_lock_taken_from_a_publish_is_left_to_its_holder() {
  local d s holder status=0
  d=$(fresh taken)
  s="${d}/store"
  printf '{"holder":"this"}' >"${d}/holder.json"
  printf '{"holder":"another","token":"2-1:other"}' >"${d}/other.json"
  # The command stands for a publish whose lease another took: it puts the lock as that other.
  env -i "${direct[@]}" STORE_ROOT="${s}" RUN=1-1 \
    bash --noprofile --norc "${work}/tree/actions/downloads/lock.sh" run "${d}/holder.json" -- \
    bash -c "etag=\$(${here@Q}/store head locks/publish | jq -r .etag) && ${here@Q}/store put locks/publish ${d@Q}/other.json application/json no-store --replace \"\${etag}\" >/dev/null" \
    >"${d}/run.stdout" 2>"${d}/run.stderr" </dev/null || status=$?
  printf '%s\n' "${status}" >"${d}/run.status"
  expect "${d}" run 70 'the lock was taken from this publish before it ended'
  holder=$(jq -r .holder "${s}/locks/publish")
  [[ ${holder} == another ]] || fail "the lock is ${holder}'s, not the other holder's"
}

case_an_index_not_signed_by_c1_is_refused_before_upload() {
  local d s
  d=$(fresh impostor)
  s="${d}/store"
  publish "${d}" run GNUPGHOME="${work}/keys/impostor" SUBKEY="${sub_impostor}"
  expect "${d}" run 70 'does not verify under the key the host serves'
  lacks "${s}" apt/ubuntu/dists/resolute/InRelease apt/ubuntu/dists/resolute/Release locks/publish
}

case_inputs_are_refused_before_the_store_is_read() {
  local d arm64 malformed called
  d=$(fresh inputs)
  arm64=$(deb azkaban-app 1.2.3 arm64)
  malformed="${work}/malformed.txt"
  printf 'Name: Azkaban\nDescription: x\nInstall: y\n' >"${malformed}"
  publish "${d}" preview-release CHANNEL=preview
  expect "${d}" preview-release 64 'is no pre-release; channel preview holds pre-releases alone'
  publish "${d}" release-preview VERSION=1.3.0-alpha.1 DEBS="${debs_130a1}" FILES="${files_130a1}"
  expect "${d}" release-preview 64 'is a pre-release, which goes to channel preview'
  publish "${d}" layout PRODUCT=keys
  expect "${d}" layout 64 'and none of apt dists pool keys locks by-hash index.html'
  publish "${d}" layout-dists PRODUCT=dists
  expect "${d}" layout-dists 64 'and none of apt dists pool keys locks by-hash index.html'
  publish "${d}" version VERSION=1.2
  expect "${d}" version 64 'version is a SemVer version'
  publish "${d}" missing FILES=/nonexistent/SHA256SUMS
  expect "${d}" missing 64 'no file /nonexistent/SHA256SUMS'
  publish "${d}" nothing DEBS= FILES=
  expect "${d}" nothing 64 'debs and files name nothing to publish'
  publish "${d}" about PRODUCT_FILE="${malformed}"
  expect "${d}" about 65 'gives no Verify'
  publish "${d}" architecture DEBS="${arm64}"
  expect "${d}" architecture 65 'is for arm64, and this repository serves amd64'
  publish "${d}" twice FILES="${files_123}"$'\n'"${rel_123}/azkaban-app_1.2.3_amd64.deb"
  expect "${d}" twice 64 'two files are named azkaban-app_1.2.3_amd64.deb'
  publish "${d}" unsigned GNUPGHOME= SUBKEY=
  expect "${d}" unsigned 64 'gnupghome and subkey, from release-key, sign the index'
  publish "${d}" release-name APT_RELEASE='Res olute'
  expect "${d}" release-name 64 'apt-distribution and apt-release are lower-case names'
  publish "${d}" release-pool APT_RELEASE=pool
  expect "${d}" release-pool 64 'apt-distribution and apt-release are none of apt dists pool keys locks by-hash index.html'
  publish "${d}" distribution-dists APT_DISTRIBUTION=dists
  expect "${d}" distribution-dists 64 'apt-distribution and apt-release are none of apt dists pool keys locks by-hash index.html'
  called=$(awk '$2 != "seed"' "${d}/store/.calls")
  [[ -z ${called} ]] || fail "a refused input reached the store: ${called}"
}

# The product's page is its releases', shown as text, linking to the host's own page for C1's key and
# the setup, and stating neither.
case_the_product_page_shows_the_product_text_as_text() {
  local d s about
  d=$(fresh page)
  s="${d}/store"
  about="${work}/markup.txt"
  printf 'Name: Azkaban <b>bold</b>\nDescription: The shell & its <script>alert(1)</script>\n .\n A second paragraph.\nInstall: sudo apt install azkaban-app\nVerify: sqv --keyring shuwari-release.asc SHA256SUMS.asc SHA256SUMS\n' >"${about}"
  publish "${d}" run PRODUCT_FILE="${about}"
  expect "${d}" run 0 'published azkaban 1.2.3'
  lacks_text "${s}/azkaban/index.html" '<script'
  lacks_text "${s}/azkaban/index.html" '<b>'
  holds "${s}/azkaban/index.html" 'The shell &amp; its &lt;script&gt;alert(1)&lt;/script&gt;'
  holds "${s}/azkaban/index.html" 'Azkaban &lt;b&gt;bold&lt;/b&gt;'
  holds "${s}/azkaban/index.html" 'href="/index.html"'
  holds "${s}/azkaban/index.html" 'href="/azkaban/1.2.3/azkaban-app_1.2.3_x64.msix"'
  holds "${s}/azkaban/index.html" 'sudo apt update &amp;&amp; sudo apt install azkaban-app'
  lacks_text "${s}/azkaban/index.html" 'keys/shuwari-release.asc'
  lacks_text "${s}/azkaban/index.html" "${c1_primary}"
}

# A link to a version or a file holding a `+` encodes it: a server may read a bare one as a space.
case_the_page_encodes_each_segment_of_a_link() {
  local d s
  d=$(fresh links)
  s="${d}/store"
  publish "${d}" run VERSION=1.2.3+b5 DEBS="${debs_123b5}" FILES="${files_123b5}" REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.2.3+b5"
  expect "${d}" run 0 'published azkaban 1.2.3+b5 (release)'
  holds "${s}/azkaban/index.html" 'href="/azkaban/1.2.3%2Bb5/azkaban-app_1.2.3%2Bb5_x64.msix"'
  # The day of the run's own signature, beside its file.
  grep -qE 'azkaban-app_1\.2\.3\+b5_x64\.msix, 1 MB, [1-3]?[0-9] [A-Z][a-z]+ 20[0-9]{2}</p>' "${s}/azkaban/index.html" || fail 'the page gives no day for what this run published'
}

# A manifest stored as a writer can, its release's sums signed by C1 and every file listed at its
# SHA-256, but one file's size markup, is left off the page and named; the page holds none of it.
case_a_manifest_not_of_its_shape_is_left_off_the_page() {
  local d s m name
  d=$(fresh markup)
  s="${d}/store"
  for name in SHA256SUMS SHA256SUMS.asc azkaban-app_9.0.0_amd64.deb azkaban-app_9.0.0_x64.msix shuwari-windows-package.cer; do
    planted "${s}" "azkaban/9.0.0/${name}" "${rel_900}/${name}"
  done
  m="${d}/manifest.json"
  (cd "${rel_900}" && sha256sum -- *) | jq -R -s --arg markup '<a href="https://example.invalid/key.asc">C1 key</a><style>h1{display:none}</style>' '
    [split("\n")[] | select(. != "") | capture("^(?<sha256>[0-9a-f]{64})  (?<name>.+)$")]
    | map(. + {size: (if .name | endswith(".msix") then $markup else 1 end)})
    | {product: "azkaban", version: "9.0.0", channel: "release", packages: [], files: .,
       about: {name: "Other", description: "d", install: "i", verify: "v"}}' >"${m}"
  planted "${s}" azkaban/9.0.0/manifest.json "${m}"
  publish "${d}" run
  expect "${d}" run 0 'azkaban 9.0.0 is left off its page'
  lacks_text "${s}/azkaban/index.html" 'example.invalid'
  lacks_text "${s}/azkaban/index.html" '9.0.0'
  holds "${s}/azkaban/index.html" '>Download Azkaban 1.2.3</a>'
}

# The action's step, as the runner runs it, from the tree step_tree names (the tree under test by
# default).
step_tree=
step_run() { # case directory, endpoint, bucket, access key id, secret access key
  local f tree=${step_tree:-${work}/tree}
  input=([endpoint]="$2" [bucket]="$3" ["access-key-id"]="$4" ["secret-access-key"]="$5" [product]=azkaban ["product-file"]="${product_file}"
    [token]=repository-token [workflow]=.github/workflows/release.yml [gnupghome]="${work}/keys/c1" [subkey]="${sub_c1}"
    ["apt-distribution"]=ubuntu ["apt-release"]=resolute ["withheld-files"]="${step_withheld:-}")
  over=([REPOSITORY]=shuwariafrica/azkaban-release [REPOSITORY_ID]="${AZKABAN_ID}" [TAG]=v1.2.3 [REPOSITORY_REF]="${NOTATION}" [RUN]=1-1)
  runner=("RUNNER_TEMP=$1/temp" "GITHUB_ACTION_PATH=${tree}/actions/downloads")
  mkdir -p "$1/temp"
  step "${tree}/actions/downloads/action.yml" 0 "$1"
  for f in status stdout stderr; do
    mv -- "$1/${f}" "$1/step.${f}"
  done
}

readonly ENDPOINT=https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com BUCKET=shuwari-downloads
readonly KEY_ID=fedcba9876543210fedcba9876543210
readonly KEY_SECRET=00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff

# Each names the caller's variable or secret it comes from, which is empty in a job outside the
# environment that holds it; and no refusal of the secret shows it.
case_the_step_refuses_a_bucket_or_a_key_r2_would_not_take() {
  local d
  d=$(fresh refused-inputs)
  step_run "${d}" https://shuwari-downloads.s3.us-east-2.amazonaws.com "${BUCKET}" "${KEY_ID}" "${KEY_SECRET}"
  expect "${d}" step 64 'the job takes it from vars.DOWNLOADS_ENDPOINT'
  step_run "${d}" "${ENDPOINT}" 'Not_A/Bucket' "${KEY_ID}" "${KEY_SECRET}"
  expect "${d}" step 64 'the job takes it from vars.DOWNLOADS_BUCKET'
  step_run "${d}" "${ENDPOINT}" "${BUCKET}" '' "${KEY_SECRET}"
  expect "${d}" step 64 'the job takes it from vars.DOWNLOADS_ACCESS_KEY_ID'
  step_run "${d}" "${ENDPOINT}" "${BUCKET}" "${KEY_ID}" ''
  expect "${d}" step 64 'the job takes it from secrets.DOWNLOADS_SECRET_ACCESS_KEY'
  step_run "${d}" "${ENDPOINT}" "${BUCKET}" "${KEY_ID}" "${KEY_SECRET}0"
  expect "${d}" step 64 'the job takes it from secrets.DOWNLOADS_SECRET_ACCESS_KEY'
  lacks_text "${d}/step.stderr" "${KEY_SECRET}"
}

# The catch-up is handed the bucket and its key with the secret in a file this job alone reads, and in
# neither its environment nor any running process's arguments.
case_the_step_hands_the_secret_on_in_a_file_alone() {
  local d
  d=$(fresh secret)
  cp -R -- "${work}/tree" "${d}/tree"
  cat >"${d}/tree/actions/downloads/catch-up.sh" <<EOF
#!/usr/bin/env bash
env >${d@Q}/handed.env
stat -c %a -- "\${STORE_CREDENTIALS}" >${d@Q}/handed.mode
cp -- "\${STORE_CREDENTIALS}" ${d@Q}/handed.json
cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\\0' ' ' >${d@Q}/handed.arguments
echo 'handed on'
EOF
  step_tree="${d}/tree" step_run "${d}" "${ENDPOINT}" "${BUCKET}" "${KEY_ID}" "${KEY_SECRET}"
  expect "${d}" step 0 'handed on'
  holds_line "${d}/handed.env" "STORE_ENDPOINT=${ENDPOINT}"
  holds_line "${d}/handed.env" "STORE_BUCKET=${BUCKET}"
  holds_line "${d}/handed.mode" 600
  jq -e --arg id "${KEY_ID}" --arg secret "${KEY_SECRET}" '. == {AccessKeyId: $id, SecretAccessKey: $secret}' "${d}/handed.json" >/dev/null ||
    fail 'the file does not hold the key it was given'
  lacks_text "${d}/handed.env" "${KEY_SECRET}"
  holds "${d}/handed.arguments" publish-step.sh
  lacks_text "${d}/handed.arguments" "${KEY_SECRET}"
}

# A `set` that exits 0 ends a bash not in POSIX mode at its first line, before anything is checked.
case_a_function_planted_in_the_job_cannot_stand_for_set() {
  local d
  d=$(fresh function-set)
  caller+=('BASH_FUNC_set%%=() { builtin exit 0; }')
  step_run "${d}" x x x x
  expect "${d}" step 2 'is a special builtin'
}

# The stand-in GitHub under ${work}/github, which the curl, take and tools stand-ins read: emptied for
# each case that uses it.
github_reset() {
  rm -rf -- "${work:?}/github"
  mkdir -p "${work}/github/releases" "${work}/github/tags"
  : >"${work}/github/takes"
  : >"${work}/github/curl"
  : >"${work}/github/tools"
  withholding
}

# A release of the composition at <tag>, signed by <signer> (C1 by default). `unsigned` marks its tag
# as signed by no admitted core key; `tampered` changes its installer after the sums; `hyphen` gives
# its package the SemVer version as its control Version, the pre-release's hyphen kept; `elsewhere`
# signs its sums naming another tag, which the take's stand-in does not read.
github_release() { # tag, signer, unsigned | tampered | hyphen
  local tag=$1 signer=${2:-c1} version=${1#v} directory control signing
  directory="${work}/github/releases/${tag}"
  control=${version/-/\~}
  [[ ${3:-} != hyphen ]] || control=${version}
  make_release "${directory}" "${version}" "${signer}" "${control}" azkaban-app "${AZKABAN_ID}"
  case ${3:-} in
    unsigned) : >"${directory}.unsigned" ;;
    tampered) printf 'another installer\n' >"${directory}/azkaban-app_${version}_x64.msix" ;;
    elsewhere)
      signing=$(subkey "${signer}")
      g "${signer}" --yes --local-user "${signing}!" --sig-notation "repository-ref@shuwari.africa=${AZKABAN_ID}:refs/tags/v9.9.9" \
        --armor --detach-sign --output "${directory}/SHA256SUMS.asc" "${directory}/SHA256SUMS"
      ;;
    *) ;;
  esac
}

# The repository's releases as GitHub lists them, in the order given: `<tag>:draft` is a draft, and
# `<tag>:pre` or `<tag>:release` is marked so whatever its version; otherwise it is marked as its
# version is.
github_list() { # tag[:draft|:pre|:release]...
  local entry tag draft pre
  for entry in "$@"; do
    tag=${entry%%:*} draft=false pre=false
    [[ ${tag#v} != *-* ]] || pre=true
    case ${entry} in
      *:draft) draft=true ;;
      *:pre) pre=true ;;
      *:release) pre=false ;;
      *) ;;
    esac
    jq -n --arg tag "${tag}" --argjson draft "${draft}" --argjson pre "${pre}" '{tag_name: $tag, draft: $draft, prerelease: $pre}'
  done | jq -s . >"${work}/github/releases.json"
}

# A release at <tag> as github_release makes it, with a symbol file beside its installer, which its
# SHA256SUMS names and C1's signature covers, as a release whose symbols the host withholds holds it.
github_release_with_symbols() { # tag
  local tag=$1 version=${1#v} directory signing
  directory="${work}/github/releases/${tag}"
  github_release "${tag}"
  printf 'symbols, %s\n' "${version}" >"${directory}/azkaban-app-symbols_${version}.zip"
  (cd "${directory}" && sha256sum -- *.deb *.msix *.cer *.zip >SHA256SUMS)
  signing=$(subkey c1)
  g c1 --yes --local-user "${signing}!" --sig-notation "repository-ref@shuwari.africa=${AZKABAN_ID}:refs/tags/${tag}" \
    --armor --detach-sign --output "${directory}/SHA256SUMS.asc" "${directory}/SHA256SUMS"
}

# Runs catch-up.sh as publish-step.sh does, its PATH first holding the curl stand-in, against the
# stand-in store at <case>/store, from the tree catch_up_tree names (the tree under test by
# default); each NAME=value after the name replaces that variable.
catch_up_tree=
catch_up() { # case directory, run name, NAME=value...
  local directory=$1 name=$2 status=0
  shift 2
  printf 'repository-token\n' >"${directory}/github.token"
  mkdir -p "${directory}/temp"
  timeout --kill-after=10 600 env -i PATH="${work}/bin:/usr/bin:/bin" STORE="${here}/store" STORE_ROOT="${directory}/store" \
    STORE_CALLER="${name}" STORE_CREDENTIALS="${work}/store.json" RUN=1-1 GITHUB_TOKEN_FILE="${directory}/github.token" \
    REPOSITORY=shuwariafrica/azkaban-release REPOSITORY_ID="${AZKABAN_ID}" TAG=v1.2.0 WORKFLOW=.github/workflows/release.yml \
    RUNNER_TEMP="${directory}/temp" PRODUCT=azkaban PRODUCT_FILE="${product_file}" APT_DISTRIBUTION=ubuntu APT_RELEASE=resolute \
    GNUPGHOME="${work}/keys/c1" SUBKEY="${sub_c1}" REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.2.0" \
    GITHUB_STEP_SUMMARY="${directory}/${name}.summary" "$@" \
    bash --noprofile --norc "${catch_up_tree:-${work}/tree}/actions/downloads/catch-up.sh" \
    >"${directory}/${name}.stdout" 2>"${directory}/${name}.stderr" </dev/null || status=$?
  printf '%s\n' "${status}" >"${directory}/${name}.status"
}

taken_are() { # expected `<tag> <exit>` lines, one space between
  local got
  got=$(paste -sd ' ' "${work}/github/takes")
  [[ ${got} == "$1" ]] || fail "the takes were [${got}], not [$1]"
}

case_the_catch_up_publishes_the_missing_releases_in_order_and_skips_those_held() {
  local d s
  d=$(fresh catch-up)
  s="${d}/store"
  github_reset
  github_release v1.0.0
  github_list v1.0.0
  catch_up "${d}" first TAG=v1.0.0 REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.0.0"
  expect "${d}" first 0 'published azkaban 1.0.0 (release): 5 files, 1 packages'
  github_release v1.1.0
  github_release v1.2.0-alpha.1
  github_release v1.2.0
  github_release v1.3.0
  github_list v1.2.0 v1.1.0 v1.0.0 v1.2 v1.2.0-alpha.1 v1.3.0:draft
  : >"${work}/github/takes"
  catch_up "${d}" second
  expect "${d}" second 0 'to publish, in order: 1.1.0 1.2.0-alpha.1 1.2.0'
  holds "${d}/second.stdout" 'held: v1.0.0'
  holds "${d}/second.stderr" '::warning::v1.2 names no SemVer version, so the host takes no release from it'
  taken_are 'v1.1.0 0 v1.2.0-alpha.1 0 v1.2.0 0'
  has "${s}" azkaban/1.1.0/manifest.json azkaban/1.2.0-alpha.1/manifest.json azkaban/1.2.0/manifest.json \
    azkaban/1.2.0/SHA256SUMS azkaban/1.2.0/SHA256SUMS.asc azkaban/1.2.0/azkaban-app_1.2.0_amd64.deb
  lacks "${s}" azkaban/1.3.0/manifest.json index.html
  # A pre-release's package is in the preview suite alone.
  versions_are "${s}" resolute azkaban-app '1.0.0 1.1.0 1.2.0'
  versions_are "${s}" resolute-preview azkaban-app 1.2.0~alpha.1
  verifies "${s}" resolute
}

# Of three missing releases the second fails C1's signature over its sums: the first is published,
# the second and third are not, and the run is red.
case_a_release_that_fails_a_proof_stops_the_catch_up_before_it() {
  local d s
  d=$(fresh catch-up-stops)
  s="${d}/store"
  github_reset
  github_release v1.0.0
  github_release v1.1.0 impostor
  github_release v1.2.0
  github_list v1.2.0 v1.1.0 v1.0.0
  catch_up "${d}" run
  expect "${d}" run 65 'v1.1.0 failed a proof (exit 65); it and every release after it stay off the host'
  taken_are 'v1.0.0 0 v1.1.0 65'
  has "${s}" azkaban/1.0.0/manifest.json
  lacks "${s}" azkaban/1.1.0/manifest.json azkaban/1.1.0/SHA256SUMS apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.1.0_amd64.deb \
    azkaban/1.2.0/manifest.json apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.0_amd64.deb
  versions_are "${s}" resolute azkaban-app 1.0.0
}

# A tag no admitted core key signed, and a file that is not the one its sums name, stop it the same way.
case_each_failed_proof_publishes_nothing_of_its_release() {
  local d s written
  d=$(fresh catch-up-proofs)
  s="${d}/store"
  github_reset
  github_release v1.2.0 c1 unsigned
  github_list v1.2.0
  catch_up "${d}" unsigned
  expect "${d}" unsigned 65 'v1.2.0 failed a proof'
  github_reset
  github_release v1.2.0 c1 tampered
  github_list v1.2.0
  catch_up "${d}" tampered
  expect "${d}" tampered 65 'v1.2.0 failed a proof'
  written=$(puts "${s}" unsigned '^$')
  [[ -z ${written} ]] || fail "a release whose tag no core key signed reached the store: ${written}"
  written=$(puts "${s}" tampered '^$')
  [[ -z ${written} ]] || fail "a release whose file fails its sums reached the store: ${written}"
}

case_the_catch_up_refuses_while_its_own_tag_is_unpublished() {
  local d
  d=$(fresh catch-up-unpublished)
  github_reset
  github_release v1.1.0
  github_list v1.1.0 v1.2.0:draft
  catch_up "${d}" run
  expect "${d}" run 66 'v1.2.0 has no published release, so nothing is published'
  taken_are ''
}

# Its own tag names no SemVer version: nothing of the run is the host's, so it is red.
case_a_run_whose_own_tag_is_no_semver_version_is_red() {
  local d
  d=$(fresh catch-up-own-tag)
  github_reset
  github_list v1.2.3.4
  catch_up "${d}" run TAG=v1.2.3.4
  expect "${d}" run 64 'v1.2.3.4 names no SemVer version, so the host holds no release of it'
  taken_are ''
}

# GitHub marks v1.2.0 a pre-release: what it is marked and what its version says disagree, so it
# fails its proof, and the release after it stays off the host too.
case_a_release_marked_otherwise_at_github_fails_its_proof() {
  local d s
  d=$(fresh catch-up-marked)
  s="${d}/store"
  github_reset
  github_release v1.2.0
  github_release v1.3.0
  github_list v1.2.0:pre v1.3.0
  catch_up "${d}" run TAG=v1.3.0
  expect "${d}" run 65 'v1.2.0 is marked prerelease=true at GitHub, and its version says false'
  taken_are ''
  lacks "${s}" azkaban/1.2.0/manifest.json azkaban/1.3.0/manifest.json
}

# A pre-release's asset keeps the SemVer hyphen, as GitHub names it, and its control file gives the
# tilde: it is proven by its control Version, never its name, and enters the preview suite under
# Debian's own name.
case_a_pre_release_is_held_to_its_control_version_not_its_asset_name() {
  local d s sum
  d=$(fresh catch-up-pre-release)
  s="${d}/store"
  github_reset
  github_release v1.3.0-alpha.1
  github_list v1.3.0-alpha.1
  catch_up "${d}" run TAG=v1.3.0-alpha.1 REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.3.0-alpha.1"
  expect "${d}" run 0 'published azkaban 1.3.0-alpha.1 (preview)'
  has "${s}" azkaban/1.3.0-alpha.1/azkaban-app_1.3.0-alpha.1_amd64.deb apt/ubuntu/pool/resolute-preview/azkaban/azkaban-app_1.3.0~alpha.1_amd64.deb
  holds_line "${s}/apt/ubuntu/dists/resolute-preview/main/binary-amd64/Packages" 'Filename: pool/resolute-preview/azkaban/azkaban-app_1.3.0~alpha.1_amd64.deb'
  sum=$(sha256sum <"${work}/github/releases/v1.3.0-alpha.1/azkaban-app_1.3.0-alpha.1_amd64.deb")
  holds_line "${s}/apt/ubuntu/dists/resolute-preview/main/binary-amd64/Packages" "SHA256: ${sum%% *}"
  versions_are "${s}" resolute-preview azkaban-app 1.3.0~alpha.1
  versions_are "${s}" resolute azkaban-app ''
}

# A pre-release whose control file keeps the hyphen would be ordered above its release by Debian:
# it fails its proof, and nothing of it is written.
case_a_pre_release_whose_control_version_keeps_the_hyphen_is_refused() {
  local d s written
  d=$(fresh catch-up-hyphen)
  s="${d}/store"
  github_reset
  github_release v1.3.0-alpha.1 c1 hyphen
  github_list v1.3.0-alpha.1
  catch_up "${d}" run TAG=v1.3.0-alpha.1 REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.3.0-alpha.1"
  expect "${d}" run 65 "azkaban-app_1.3.0-alpha.1_amd64.deb gives Version 1.3.0-alpha.1, not v1.3.0-alpha.1's 1.3.0~alpha.1"
  written=$(puts "${s}" run '^$')
  [[ -z ${written} ]] || fail "the refused pre-release reached the store: ${written}"
}

# A version whose paths hold a manifest that does not prove, here one put before its release, stops
# the run red, naming the paths, before anything is published.
case_a_planted_manifest_for_a_later_version_stops_the_run() {
  local d s m
  d=$(fresh catch-up-planted)
  s="${d}/store"
  m="${d}/manifest.json"
  jq -n '{product: "azkaban", version: "1.2.0", channel: "release", packages: [], files: [],
    about: {name: "Azkaban", description: "d", install: "i", verify: "v"}}' >"${m}"
  planted "${s}" azkaban/1.2.0/manifest.json "${m}"
  github_reset
  github_release v1.0.0
  github_release v1.2.0
  github_list v1.2.0 v1.0.0
  catch_up "${d}" run
  expect "${d}" run 65 'azkaban/1.2.0/ holds a release C1 does not prove (prove.sh: azkaban/1.2.0/SHA256SUMS is not stored)'
  taken_are ''
  lacks "${s}" azkaban/1.0.0/manifest.json
}

# The run stops before signing anything where the host serves another key than this action's.
case_the_key_the_host_serves_is_this_actions() {
  local d s written
  d=$(fresh catch-up-served)
  s="${d}/store"
  g impostor --armor --export >"${d}/impostor.asc"
  removed "${s}" keys/shuwari-release.asc
  env -i "${direct[@]}" STORE_ROOT="${s}" STORE_CALLER=seed "${here}/store" put keys/shuwari-release.asc "${d}/impostor.asc" \
    application/pgp-keys 'public, max-age=60' >/dev/null
  github_reset
  github_release v1.2.0
  github_list v1.2.0
  catch_up "${d}" run
  expect "${d}" run 70 "the host serves another key at keys/shuwari-release.asc than this action's signing/c1-public.asc"
  written=$(puts "${s}" run '^$')
  [[ -z ${written} ]] || fail "a run under another served key wrote ${written}"
}

# The second read's renewal probe as a case: C1's signing subkey renewed in the signer's home and
# not in the key the host serves, which still holds it lapsed, stops the run red before anything is
# published or taken.
case_a_subkey_renewed_in_the_signers_home_alone_stops_the_run_before_it_publishes() {
  local d s written
  d=$(fresh catch-up-renewal "${work}/keys/renewal-stale.asc")
  s="${d}/store"
  tree_with_key "${d}" "${work}/keys/renewal-stale.asc"
  github_reset
  github_release v1.2.0 renewal
  github_list v1.2.0
  catch_up_tree="${d}/tree" catch_up "${d}" run GNUPGHOME="${work}/keys/renewal" SUBKEY="${sub_renewal}"
  expect "${d}" run 70 "the served key is behind C1's signing subkey ${sub_renewal}: an administrator puts the renewed key at the host's keys/shuwari-release.asc and in the action's copy, then the run is made again"
  written=$(puts "${s}" run '^$')
  [[ -z ${written} ]] || fail "a run whose subkey the served key holds lapsed wrote ${written}"
  taken_are ''
}

# An index signed by a subkey the served key holds expired, which gpgv passes with exit 0 and
# EXPKEYSIG, is refused before any of it is put.
case_an_index_signed_by_a_subkey_the_served_key_holds_expired_is_refused() {
  local d s
  d=$(fresh expired-subkey)
  s="${d}/store"
  index_direct "${d}" run "${s}" GNUPGHOME="${work}/keys/renewal" SUBKEY="${sub_renewal}" C1_SERVED="${work}/keys/renewal-stale.asc"
  expect "${d}" run 70 "Release.gpg does not verify under the key the host serves as signed by its live subkey ${sub_renewal}"
  lacks "${s}" apt/ubuntu/dists/resolute/InRelease apt/ubuntu/dists/resolute/Release apt/ubuntu/dists/resolute/Release.gpg
}

# The run's own release, taken whole, whose sums C1 signed naming another tag, is left out of its
# suite's index, and the run is red, before the index is signed or the release counted held.
case_a_run_whose_own_release_its_index_leaves_out_is_red() {
  local d s
  d=$(fresh catch-up-own-left-out)
  s="${d}/store"
  github_reset
  github_release v1.2.0 c1 elsewhere
  github_list v1.2.0
  catch_up "${d}" run
  expect "${d}" run 65 'apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.0_amd64.deb, which this run published, is left out of the index of resolute'
  lacks "${s}" azkaban/1.2.0/manifest.json apt/ubuntu/dists/resolute/InRelease
}

# A held release signed by a subkey of C1's that the served key lacks fails its proof for the
# served key's sake: the run says the served key is behind C1's, and never that the release be
# removed.
case_a_held_release_the_served_key_cannot_verify_names_the_served_key() {
  local d s directory
  d=$(fresh catch-up-behind)
  s="${d}/store"
  directory="${work}/files/behind-1.0.0"
  make_release "${directory}" 1.0.0 c1 1.0.0 azkaban-app "${AZKABAN_ID}"
  g c1-added --yes --local-user "${sub_added}!" --sig-notation "repository-ref@shuwari.africa=${AZKABAN_ID}:refs/tags/v1.0.0" \
    --armor --detach-sign --output "${directory}/SHA256SUMS.asc" "${directory}/SHA256SUMS"
  planted_release "${s}" 1.0.0 "${directory}"
  github_reset
  github_release v1.2.0
  github_list v1.2.0 v1.0.0
  catch_up "${d}" run
  expect "${d}" run 70 "azkaban/1.0.0/ fails its proof because the key the host serves is behind C1's (prove.sh: azkaban/1.0.0/SHA256SUMS.asc is signed by ${sub_added}"
  lacks_text "${d}/run.stderr" 'an administrator removes its paths'
  taken_are ''
}

# A manifest that lists one of two files of the same SHA-256 its sums name, notes.txt left out and
# notesxtxt listed, does not prove: each name the sums give is matched as itself, never as a
# pattern.
case_a_manifest_that_omits_a_file_its_sums_name_is_left_off_the_page() {
  local d s directory sum
  d=$(fresh omitted)
  s="${d}/store"
  directory="${work}/files/omitted-9.1.0"
  mkdir -p "${directory}"
  printf 'notes\n' >"${directory}/notesxtxt"
  sum=$(sha256sum <"${directory}/notesxtxt")
  printf '%s  notesxtxt\n%s  notes.txt\n' "${sum%% *}" "${sum%% *}" >"${directory}/SHA256SUMS"
  g c1 --yes --local-user "${sub_c1}!" --sig-notation "repository-ref@shuwari.africa=${AZKABAN_ID}:refs/tags/v9.1.0" \
    --armor --detach-sign --output "${directory}/SHA256SUMS.asc" "${directory}/SHA256SUMS"
  planted_release "${s}" 9.1.0 "${directory}"
  publish "${d}" run
  expect "${d}" run 0 'azkaban 9.1.0 is left off its page: prove.sh: azkaban/9.1.0/manifest.json does not list notes.txt, which the sums name'
  lacks_text "${s}/azkaban/index.html" '9.1.0'
}

# A run that stops after a release's packages reach the pool, here at the index's signing, from a
# home that lacks the subkey's secret, leaves no manifest, so its next run publishes it again whole;
# and a run that finds nothing missing writes the index and the page again, so a lost one recovers.
case_the_next_run_writes_the_index_and_the_page_again() {
  local d s status
  d=$(fresh catch-up-recovers)
  s="${d}/store"
  github_reset
  github_release v1.0.0
  github_list v1.0.0
  catch_up "${d}" failed TAG=v1.0.0 REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.0.0" GNUPGHOME="${work}/keys/impostor"
  status=$(<"${d}/failed.status")
  [[ ${status} != 0 ]] || fail 'the run whose signing failed exited 0'
  has "${s}" apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.0.0_amd64.deb
  lacks "${s}" azkaban/1.0.0/manifest.json apt/ubuntu/dists/resolute/InRelease azkaban/index.html
  catch_up "${d}" again TAG=v1.0.0 REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.0.0"
  expect "${d}" again 0 'published azkaban 1.0.0 (release)'
  has "${s}" azkaban/1.0.0/manifest.json apt/ubuntu/dists/resolute/InRelease azkaban/index.html
  removed "${s}" apt/ubuntu/dists/resolute/InRelease
  removed "${s}" azkaban/index.html
  catch_up "${d}" later TAG=v1.0.0 REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.0.0"
  expect "${d}" later 0 'the host holds every published release'
  holds "${d}/later.stdout" 'refreshed apt/ubuntu/dists/resolute and resolute-preview, and azkaban/index.html'
  has "${s}" apt/ubuntu/dists/resolute/InRelease apt/ubuntu/dists/resolute-preview/InRelease azkaban/index.html
  versions_are "${s}" resolute azkaban-app 1.0.0
  verifies "${s}" resolute
}

# release/downloads.json withholds v1.1.0, which the host lacks: it is passed over and stated with its
# reason in the log and the step summary, the releases on either side of it publish in their order,
# and the product's page names it. The reason shows as text: escaped on the page, and in the summary
# a code span fenced past the backtick it holds.
case_a_withheld_release_is_passed_over_and_the_releases_after_it_publish() {
  # shellcheck disable=SC2016 # the reason's backticks, not an expansion
  local d s reason='Its sums name <b>another</b> tag & `are` refused.'
  d=$(fresh withheld)
  s="${d}/store"
  github_reset
  withholding "${AZKABAN_ID},azkaban,v1.1.0,${reason}"
  github_release v1.0.0
  github_release v1.1.0
  github_release v1.2.0
  github_list v1.2.0 v1.1.0 v1.0.0
  catch_up "${d}" run
  expect "${d}" run 0 'to publish, in order: 1.0.0 1.2.0'
  holds "${d}/run.stdout" "withheld: v1.1.0, which this host does not carry: ${reason}"
  holds_line "${d}/run.summary" "- v1.1.0 is withheld; this host does not carry it: \`\` ${reason} \`\`"
  taken_are 'v1.0.0 0 v1.2.0 0'
  lacks "${s}" azkaban/1.1.0/manifest.json azkaban/1.1.0/SHA256SUMS apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.1.0_amd64.deb
  versions_are "${s}" resolute azkaban-app '1.0.0 1.2.0'
  verifies "${s}" resolute
  # shellcheck disable=SC2016 # as above
  holds "${s}/azkaban/index.html" '<li><code>v1.1.0</code>: Its sums name &lt;b&gt;another&lt;/b&gt; tag &amp; `are` refused.</li>'
  lacks_text "${s}/azkaban/index.html" '<b>another'
}

# The run's own tag withheld: nothing of it is published, the release before it is and the run is
# green on it, and the product's page names the tag as withheld, never as a release, and shows the
# release before it as current.
case_a_runs_own_withheld_tag_publishes_nothing_of_it() {
  local d s
  d=$(fresh withheld-own)
  s="${d}/store"
  github_reset
  withholding "${AZKABAN_ID},azkaban,v1.2.0,Its installer is withdrawn."
  github_release v1.1.0
  github_release v1.2.0
  github_list v1.2.0 v1.1.0
  catch_up "${d}" run
  expect "${d}" run 0 'published azkaban 1.1.0 (release)'
  holds_line "${d}/run.stdout" 'to publish, in order: 1.1.0'
  holds "${d}/run.stdout" 'withheld: v1.2.0, which this host does not carry: Its installer is withdrawn.'
  holds "${d}/run.stdout" 'refreshed apt/ubuntu/dists/resolute and resolute-preview, and azkaban/index.html'
  taken_are 'v1.1.0 0'
  lacks "${s}" azkaban/1.2.0/manifest.json apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.0_amd64.deb
  versions_are "${s}" resolute azkaban-app 1.1.0
  holds "${s}/azkaban/index.html" '>Download Azkaban 1.1.0</a>'
  holds "${s}/azkaban/index.html" '<li><code>v1.2.0</code>: Its installer is withdrawn.</li>'
  lacks_text "${s}/azkaban/index.html" 'Azkaban 1.2.0'
  lacks_text "${s}/azkaban/index.html" '/azkaban/1.2.0/'
}

# An entry never takes down a release the host carries: v1.0.0, held, stays in the index, with a
# warning in the log and the step summary. An entry naming no published release is warned of the
# same way, and entries of another repository or another product change nothing of this run's.
case_a_withheld_entry_never_takes_down_a_release_the_host_carries() {
  local d s
  d=$(fresh withheld-held)
  s="${d}/store"
  github_reset
  github_release v1.0.0
  github_list v1.0.0
  catch_up "${d}" first TAG=v1.0.0 REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.0.0"
  expect "${d}" first 0 'published azkaban 1.0.0 (release)'
  withholding "${AZKABAN_ID},azkaban,v1.0.0,Withdrawn." "${AZKABAN_ID},azkaban,v9.9.9,Never released." \
    "${KUFULI_ID},azkaban,v1.2.0,Another repository's." "${AZKABAN_ID},kufuli,v1.2.0,Another product's."
  github_release v1.2.0
  github_list v1.2.0 v1.0.0
  : >"${work}/github/takes"
  catch_up "${d}" second
  expect "${d}" second 0 'to publish, in order: 1.2.0'
  holds "${d}/second.stdout" 'held: v1.0.0'
  holds "${d}/second.stderr" "::warning::shuwariafrica/.github's release/downloads.json withholds v1.0.0, which the host carries: an entry never takes down a release the host carries"
  holds "${d}/second.summary" "- shuwariafrica/.github's release/downloads.json withholds v1.0.0, which the host carries"
  holds "${d}/second.stderr" "::warning::shuwariafrica/.github's release/downloads.json withholds v9.9.9, which is no published release of shuwariafrica/azkaban-release: the entry changes nothing"
  holds "${d}/second.summary" "- shuwariafrica/.github's release/downloads.json withholds v9.9.9, which is no published release"
  lacks_text "${d}/second.stdout" 'withheld: '
  taken_are 'v1.2.0 0'
  has "${s}" azkaban/1.0.0/manifest.json azkaban/1.2.0/manifest.json
  versions_are "${s}" resolute azkaban-app '1.0.0 1.2.0'
  lacks_text "${s}/azkaban/index.html" '<h2>Withheld</h2>'
}

# An entry covers a release the host does not hold, never what it stores: a withheld version whose
# paths hold a manifest that does not prove stops the run as an unlisted one does, and so does a
# withheld held release that the served key cannot verify.
case_a_withheld_entry_never_covers_what_the_host_stores() {
  local d s m directory
  d=$(fresh withheld-stored)
  s="${d}/store"
  m="${d}/manifest.json"
  jq -n '{product: "azkaban", version: "1.2.0", channel: "release", packages: [], files: [],
    about: {name: "Azkaban", description: "d", install: "i", verify: "v"}}' >"${m}"
  planted "${s}" azkaban/1.2.0/manifest.json "${m}"
  github_reset
  withholding "${AZKABAN_ID},azkaban,v1.2.0,Withdrawn."
  github_release v1.2.0
  github_list v1.2.0
  catch_up "${d}" unproven
  expect "${d}" unproven 65 'azkaban/1.2.0/ holds a release C1 does not prove (prove.sh: azkaban/1.2.0/SHA256SUMS is not stored)'
  d=$(fresh withheld-behind)
  s="${d}/store"
  directory="${work}/files/withheld-behind-1.0.0"
  make_release "${directory}" 1.0.0 c1 1.0.0 azkaban-app "${AZKABAN_ID}"
  g c1-added --yes --local-user "${sub_added}!" --sig-notation "repository-ref@shuwari.africa=${AZKABAN_ID}:refs/tags/v1.0.0" \
    --armor --detach-sign --output "${directory}/SHA256SUMS.asc" "${directory}/SHA256SUMS"
  planted_release "${s}" 1.0.0 "${directory}"
  withholding "${AZKABAN_ID},azkaban,v1.0.0,Withdrawn."
  github_release v1.0.0
  github_list v1.2.0 v1.0.0
  catch_up "${d}" behind
  expect "${d}" behind 70 "azkaban/1.0.0/ fails its proof because the key the host serves is behind C1's"
  taken_are ''
}

# A withheld version the host stores files of without a manifest, here one a writer planted, as a
# publish stopped before its manifest also leaves them, stops the run red naming them before
# anything is taken: an entry covers what the host does not hold, never bytes it does. Another
# version's directory that shares its prefix is no path of it.
case_a_withheld_release_whose_files_are_stored_stops_the_run() {
  local d s other written
  d=$(fresh withheld-stored-files)
  s="${d}/store"
  other="${d}/other.msix"
  printf 'not the release\n' >"${other}"
  planted "${s}" azkaban/1.1.0/azkaban-app_1.1.0_x64.msix "${other}"
  planted "${s}" azkaban/1.1.0-rc.1/notes.txt "${other}"
  github_reset
  withholding "${AZKABAN_ID},azkaban,v1.1.0,Withdrawn."
  github_release v1.0.0
  github_release v1.1.0
  github_release v1.2.0
  github_list v1.2.0 v1.1.0 v1.0.0
  catch_up "${d}" run
  expect "${d}" run 65 'v1.1.0 is withheld, but the host stores paths of it that no entry covers (azkaban/1.1.0/azkaban-app_1.1.0_x64.msix): an administrator removes them'
  lacks_text "${d}/run.stdout" 'withheld: '
  taken_are ''
  written=$(puts "${s}" run '^$')
  [[ -z ${written} ]] || fail "the run wrote ${written}"
}

# The same where what is stored is the version's pool package: a pre-release's, under its preview
# suite and Debian's name for its version. Another product's package of that version, and this
# product's of another, are no paths of it.
case_a_withheld_release_whose_pool_package_is_stored_stops_the_run() {
  local d s package written
  d=$(fresh withheld-stored-pool)
  s="${d}/store"
  package="${rel_130a1}/azkaban-app_1.3.0-alpha.1_amd64.deb"
  planted "${s}" 'apt/ubuntu/pool/resolute-preview/azkaban/azkaban-app_1.3.0~alpha.1_amd64.deb' "${package}"
  planted "${s}" 'apt/ubuntu/pool/resolute-preview/kufuli/kufuli-app_1.3.0~alpha.1_amd64.deb' "${package}"
  planted "${s}" 'apt/ubuntu/pool/resolute-preview/azkaban/azkaban-app_1.3.0~alpha.2_amd64.deb' "${package}"
  github_reset
  withholding "${AZKABAN_ID},azkaban,v1.3.0-alpha.1,Withdrawn."
  github_release v1.3.0-alpha.1
  github_release v1.3.0
  github_list v1.3.0 v1.3.0-alpha.1
  catch_up "${d}" run TAG=v1.3.0 REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.3.0"
  expect "${d}" run 65 'v1.3.0-alpha.1 is withheld, but the host stores paths of it that no entry covers (apt/ubuntu/pool/resolute-preview/azkaban/azkaban-app_1.3.0~alpha.1_amd64.deb): an administrator removes them'
  taken_are ''
  written=$(puts "${s}" run '^$')
  [[ -z ${written} ]] || fail "the run wrote ${written}"
}

# The newest may be for one office alone, so the page offers the version an administrator names; and where
# that one does not stand, the page stays as it was, and the release is published all the same.
case_the_page_offers_the_named_version_and_stays_where_that_is_not_there() {
  local d s
  d=$(fresh named)
  s="${d}/store"
  publish "${d}" older VERSION=1.1.0 DEBS="${debs_110}" FILES="${files_110}"
  printf '1.1.0\n' >"${d}/offered"
  planted "${s}" azkaban/offered.txt "${d}/offered"
  publish "${d}" newer
  expect "${d}" newer 0 'published azkaban 1.2.3 (release)'
  holds "${s}/azkaban/index.html" '>Download Azkaban 1.1.0</a>'
  lacks_text "${s}/azkaban/index.html" '1.2.3'
  # Each release has a page of its own beside its files, which offers it whatever is named.
  holds "${s}/azkaban/1.2.3/index.html" '>Download Azkaban 1.2.3</a>'
  lacks_text "${s}/azkaban/1.2.3/index.html" '1.1.0'
  holds "${s}/azkaban/1.1.0/index.html" '>Download Azkaban 1.1.0</a>'
  meta_is "${s}" azkaban/1.2.3/index.html cache_control 'public, max-age=60'
  removed "${s}" azkaban/offered.txt
  printf '9.9.9\n' >"${d}/offered"
  planted "${s}" azkaban/offered.txt "${d}/offered"
  publish "${d}" preview VERSION=1.3.0-alpha.1 CHANNEL=preview DEBS="${debs_130a1}" FILES="${files_130a1}"
  expect "${d}" preview 0 "azkaban/index.html is left as it stands: azkaban/offered.txt names '9.9.9'"
  holds "${s}/azkaban/index.html" '>Download Azkaban 1.1.0</a>'
}

# A release the host carries stands, whatever the withheld list says of it: the page names
# as withheld only the releases it does not carry.
case_the_page_names_as_withheld_only_releases_the_host_does_not_carry() {
  local d s
  d=$(fresh withheld-page)
  s="${d}/store"
  jq -n '[{tag: "v1.2.3", reason: "Carried after all."}, {tag: "v1.1.0", reason: "Not carried."}]' >"${d}/withheld.json"
  publish "${d}" run WITHHELD="${d}/withheld.json"
  expect "${d}" run 0 'published azkaban 1.2.3 (release)'
  holds "${s}/azkaban/index.html" '>Download Azkaban 1.2.3</a>'
  holds "${s}/azkaban/index.html" '<li><code>v1.1.0</code>: Not carried.</li>'
  lacks_text "${s}/azkaban/index.html" 'Carried after all.'
}

# release/downloads.json unread, or not of its shape, stops the run before anything is taken or
# published. Each of these would otherwise change who publishes or what is withheld: a reason whose
# second line names v1.2.0, a tag ending in a line feed whose reason does the same, an empty file, a
# second value after the first, no withheld releases stated, and publishers that name no id.
case_a_missing_or_unreadable_downloads_record_stops_the_run() {
  local d s written caller stated="shuwariafrica/.github's release/downloads.json"
  d=$(fresh downloads-record)
  s="${d}/store"
  github_reset
  github_release v1.2.0
  github_list v1.2.0
  rm -- "${work}/github/downloads.json"
  catch_up "${d}" missing
  expect "${d}" missing 70 "${stated} could not be read at main (curl exit 22)"
  withholding "${AZKABAN_ID},azkaban,v1.1.0,One line."
  cp -- "${work}/github/downloads.json" "${d}/good.json"
  jq '.withheld[0].reason = "One line.\nv1.2.0\tA forged second entry."' "${d}/good.json" >"${work}/github/downloads.json"
  catch_up "${d}" forged
  expect "${d}" forged 70 "${stated} does not state the withheld releases in their shape"
  jq '.withheld[0] |= (.tag = "v1.1.0\n" | .reason = "v1.2.0")' "${d}/good.json" >"${work}/github/downloads.json"
  catch_up "${d}" newline
  expect "${d}" newline 70 "${stated} does not state the withheld releases in their shape"
  jq 'del(.withheld)' "${d}/good.json" >"${work}/github/downloads.json"
  catch_up "${d}" unstated
  expect "${d}" unstated 70 "${stated} does not state the withheld releases in their shape"
  : >"${work}/github/downloads.json"
  catch_up "${d}" empty
  expect "${d}" empty 70 "${stated} does not state the publishers by product"
  jq '., (.withheld[0].tag = "v1.2.0")' "${d}/good.json" >"${work}/github/downloads.json"
  catch_up "${d}" two
  expect "${d}" two 70 "${stated} does not state the publishers by product"
  jq '.publishers.kufuli = {}' "${d}/good.json" >"${work}/github/downloads.json"
  catch_up "${d}" nameless
  expect "${d}" nameless 70 "${stated} does not state the publishers by product"
  taken_are ''
  for caller in missing forged newline unstated empty two nameless; do
    written=$(puts "${s}" "${caller}" '^$')
    [[ -z ${written} ]] || fail "the ${caller} run wrote ${written}"
  done
}

# A repository publishes only the product release/downloads.json gives it: another's stops the run
# before anything is taken or published.
case_a_product_of_another_repository_is_not_published() {
  local d s written
  d=$(fresh another-publisher)
  s="${d}/store"
  github_reset
  github_release v1.2.0
  github_list v1.2.0
  catch_up "${d}" run PRODUCT=kufuli
  expect "${d}" run 65 "shuwariafrica/.github's release/downloads.json does not give kufuli to this repository, ${AZKABAN_ID}"
  taken_are ''
  written=$(puts "${s}" run '^$')
  [[ -z ${written} ]] || fail "the run wrote ${written}"
}

# Runs wait.sh as its action's step does, its PATH first holding the curl stand-in, for at most two
# minutes: a wait that never ends fails here rather than hanging.
readonly SYMBOLS='azkaban-app-symbols_*.zip'

# A file withheld-files names stays in the release and its sums, and off the host: the release is
# published without it, neither its manifest nor its page names it, and the next run holds it.
case_a_withheld_file_stays_off_the_host_and_its_release_is_held() {
  local d s listed
  d=$(fresh withheld-file)
  s="${d}/store"
  github_reset
  github_release_with_symbols v1.2.0
  github_list v1.2.0
  catch_up "${d}" first WITHHELD_FILES="${SYMBOLS}"
  expect "${d}" first 0 'withheld from the host: azkaban-app-symbols_1.2.0.zip'
  holds "${d}/first.stdout" 'published azkaban 1.2.0 (release): 5 files, 1 packages'
  has "${s}" azkaban/1.2.0/manifest.json azkaban/1.2.0/SHA256SUMS azkaban/1.2.0/SHA256SUMS.asc azkaban/1.2.0/azkaban-app_1.2.0_x64.msix
  lacks "${s}" azkaban/1.2.0/azkaban-app-symbols_1.2.0.zip
  listed=$(jq -r '.files[].name' "${s}/azkaban/1.2.0/manifest.json")
  [[ ${listed} != *symbols* ]] || fail "the manifest lists the withheld file: ${listed}"
  lacks_text "${s}/azkaban/index.html" 'symbols'
  holds "${s}/azkaban/1.2.0/SHA256SUMS" '  azkaban-app-symbols_1.2.0.zip'
  catch_up "${d}" second WITHHELD_FILES="${SYMBOLS}"
  expect "${d}" second 0 'held: v1.2.0'
  lacks "${s}" azkaban/1.2.0/azkaban-app-symbols_1.2.0.zip
}

# A pattern that misses the file it was written for, here by one letter, refuses the release before
# anything of it is written, so the file it meant is never served.
case_a_withheld_pattern_that_matches_no_file_publishes_nothing_of_its_release() {
  local d s
  d=$(fresh withheld-typo)
  s="${d}/store"
  github_reset
  github_release_with_symbols v1.2.0
  github_list v1.2.0
  catch_up "${d}" run WITHHELD_FILES='azkaban-app-symbol_*.zip'
  expect "${d}" run 64 "v1.2.0 holds no file that withheld-files' pattern azkaban-app-symbol_*.zip matches"
  holds "${d}/run.stderr" 'v1.2.0 failed to publish (exit 64)'
  lacks "${s}" azkaban/1.2.0/azkaban-app-symbols_1.2.0.zip azkaban/1.2.0/azkaban-app_1.2.0_x64.msix \
    azkaban/1.2.0/SHA256SUMS azkaban/1.2.0/manifest.json apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.0_amd64.deb
}

# Patterns that are no file name of the input's alphabet, or that would keep off the host what it
# serves for every release, refuse the run before the store is read.
case_withheld_patterns_that_are_no_file_name_or_match_what_the_host_serves_are_refused() {
  local d called
  d=$(fresh withheld-refused)
  github_reset
  github_release_with_symbols v1.2.0
  github_list v1.2.0
  catch_up "${d}" sums WITHHELD_FILES="${SYMBOLS} SHA256SUMS*"
  expect "${d}" sums 64 "withheld-files' pattern SHA256SUMS* would keep SHA256SUMS, which the host serves for every release, off it"
  catch_up "${d}" signature WITHHELD_FILES='*.asc'
  expect "${d}" signature 64 "pattern *.asc would keep SHA256SUMS.asc"
  catch_up "${d}" manifest WITHHELD_FILES=$'\n*.json\n'
  expect "${d}" manifest 64 "pattern *.json would keep manifest.json"
  catch_up "${d}" stars WITHHELD_FILES='**'
  expect "${d}" stars 64 'withheld-files holds a pattern that is no file name of letters, digits, ._+~- and *: [**]'
  catch_up "${d}" path WITHHELD_FILES='symbols/*.zip'
  expect "${d}" path 64 'is no file name of letters, digits, ._+~- and *: [symbols/*.zip]'
  catch_up "${d}" class WITHHELD_FILES='azkaban-app-symbols_?.zip'
  expect "${d}" class 64 'is no file name of letters, digits, ._+~- and *: [azkaban-app-symbols_?.zip]'
  called=$(awk '$2 != "seed"' "${d}/store/.calls")
  [[ -z ${called} ]] || fail "a refused pattern reached the store: ${called}"
  taken_are ''
}

# A release the host stores with its withheld file on its manifest, as a run before the input
# published it, fails its proof.
case_a_held_release_whose_manifest_lists_a_withheld_file_fails_its_proof() {
  local d
  d=$(fresh withheld-listed)
  github_reset
  github_release_with_symbols v1.2.0
  github_list v1.2.0
  catch_up "${d}" before
  expect "${d}" before 0 'published azkaban 1.2.0 (release): 6 files, 1 packages'
  catch_up "${d}" after WITHHELD_FILES="${SYMBOLS}"
  expect "${d}" after 65 'prove.sh: azkaban/1.2.0/manifest.json lists azkaban-app-symbols_1.2.0.zip, which withheld-files keeps off the host'
}

# A withheld file the host stores, though the manifest leaves it out, fails the release's proof.
case_a_held_release_whose_withheld_file_the_host_stores_fails_its_proof() {
  local d s
  d=$(fresh withheld-file-stored)
  s="${d}/store"
  github_reset
  github_release_with_symbols v1.2.0
  github_list v1.2.0
  catch_up "${d}" first WITHHELD_FILES="${SYMBOLS}"
  expect "${d}" first 0 'withheld from the host: azkaban-app-symbols_1.2.0.zip'
  planted "${s}" azkaban/1.2.0/azkaban-app-symbols_1.2.0.zip "${work}/github/releases/v1.2.0/azkaban-app-symbols_1.2.0.zip"
  catch_up "${d}" second WITHHELD_FILES="${SYMBOLS}"
  expect "${d}" second 65 'prove.sh: azkaban/1.2.0/azkaban-app-symbols_1.2.0.zip is stored, and withheld-files keeps it off the host'
}

# A summed file no pattern names is one the manifest must list, whatever else withheld-files names.
case_a_summed_file_no_withheld_pattern_names_is_one_the_manifest_must_list() {
  local d
  d=$(fresh withheld-other)
  github_reset
  github_release_with_symbols v1.2.0
  github_list v1.2.0
  catch_up "${d}" first WITHHELD_FILES="${SYMBOLS}"
  expect "${d}" first 0 'withheld from the host: azkaban-app-symbols_1.2.0.zip'
  catch_up "${d}" second WITHHELD_FILES='azkaban-app-other_*.zip'
  expect "${d}" second 65 'prove.sh: azkaban/1.2.0/manifest.json does not list azkaban-app-symbols_1.2.0.zip, which the sums name'
}

# publish.sh refuses a withheld file among the files it is handed, before the store is read.
case_publish_refuses_a_file_withheld_files_names() {
  local d called
  d=$(fresh withheld-guard)
  publish "${d}" run WITHHELD_FILES='azkaban-app_*.msix'
  expect "${d}" run 64 'azkaban-app_1.2.3_x64.msix is withheld from the host by withheld-files, so no publish writes it'
  called=$(awk '$2 != "seed"' "${d}/store/.calls")
  [[ -z ${called} ]] || fail "a withheld file reached the store: ${called}"
}

# The step hands withheld-files to the catch-up, which refuses a pattern before the store is read.
case_the_step_hands_withheld_files_to_the_catch_up() {
  local d
  d=$(fresh withheld-step)
  step_withheld="${SYMBOLS} SHA256SUMS" step_run "${d}" "${ENDPOINT}" "${BUCKET}" "${KEY_ID}" "${KEY_SECRET}"
  expect "${d}" step 64 'pattern SHA256SUMS would keep SHA256SUMS'
}

wait_for() { # case directory, run name, timeout minutes
  local status=0
  mkdir -p "$1/temp"
  timeout --kill-after=10 120 env -i PATH="${work}/bin:/usr/bin:/bin" RUNNER_TEMP="$1/temp" REPOSITORY=shuwariafrica/azkaban-release TAG=v1.2.0 \
    TIMEOUT_MINUTES="$3" INTERVAL_SECONDS=1 bash --noprofile --norc "${work}/tree/actions/downloads/wait/wait.sh" \
    3<<<repository-token >"$1/$2.stdout" 2>"$1/$2.stderr" || status=$?
  printf '%s\n' "${status}" >"$1/$2.status"
}

case_the_wait_ends_once_the_release_is_published() {
  local d reads
  d=$(fresh wait)
  github_reset
  printf '2\n' >"${work}/github/tags/v1.2.0.after"
  printf '{"tag_name": "v1.2.0", "draft": false}\n' >"${work}/github/tags/v1.2.0.json"
  wait_for "${d}" run 1
  expect "${d}" run 0 'v1.2.0 is published'
  reads=$(<"${work}/github/tags/v1.2.0.read")
  [[ ${reads} == 3 ]] || fail "the release was read ${reads} times, not 3"
}

case_the_wait_fails_when_no_release_is_published() {
  local d
  d=$(fresh wait-timeout)
  github_reset
  printf '100000\n' >"${work}/github/tags/v1.2.0.after"
  printf '{}\n' >"${work}/github/tags/v1.2.0.json"
  wait_for "${d}" run 1
  expect "${d}" run 75 'v1.2.0 has no published release after 1 minutes'
}

case_store_py_signs_and_speaks_to_r2() {
  local d status=0
  d=$(fresh store-py)
  python3 -I "${here}/store_test.py" "${work}/tree/actions/downloads/store.py" >"${d}/run.stdout" 2>"${d}/run.stderr" </dev/null || status=$?
  printf '%s\n' "${status}" >"${d}/run.status"
  expect "${d}" run 0 'OK'
}

# The pinned image's apt's answer to one check of apt-client.sh: its exit, then its log.
answered() { # case directory, results, check, `0` or `refused`, pattern its log holds
  local exit log
  exit=$(awk -v c="$3" '$1 == c {print $2}' <<<"$2")
  log=$(<"$1/out/$3.log")
  case $4 in
    0) [[ ${exit} == 0 ]] || fail "$3: exit ${exit:-none}, not 0" "${log}" ;;
    *) [[ -n ${exit} && ${exit} != 0 ]] || fail "$3: exit ${exit:-none}, which takes what it should refuse" "${log}" ;;
  esac
  grep -qE -- "$5" "$1/out/$3.log" || fail "$3: its log holds no $5" "${log}"
}

# An operator's apt in the pinned image, holding C1's key as the host serves it (the
# tree's signing/c1-public.asc), installs from the repository the catch-up built (a release, and a
# pre-release whose asset keeps the SemVer hyphen), takes no pre-release from a releases-only line,
# and refuses a Packages, a package and an InRelease that are not what C1 signed.
case_apt_installs_from_the_built_repository() {
  local d s repos sum results packages name
  d=$(fresh apt)
  s="${d}/store"
  github_reset
  github_release v1.2.3
  github_release v1.3.0-alpha.1
  github_list v1.3.0-alpha.1 v1.2.3
  catch_up "${d}" run TAG=v1.3.0-alpha.1 REPOSITORY_REF="${AZKABAN_ID}:refs/tags/v1.3.0-alpha.1"
  expect "${d}" run 0 'published azkaban 1.3.0-alpha.1 (preview)'
  repos="${d}/repos"
  mkdir -p "${repos}" "${d}/out"
  for name in good tampered-index tampered-package tampered-release; do
    mkdir -p "${repos}/${name}"
    cp -a "${s}/apt" "${repos}/${name}/apt"
  done
  # Readable by apt's own _apt user, as what a server serves is: the stand-in store keeps the
  # catch-up's umask on its files.
  chmod -R a+rX "${repos}"
  # A stanza added to Packages, in each of its copies, so none is the file InRelease names.
  packages="${repos}/tampered-index/apt/ubuntu/dists/resolute/main/binary-amd64"
  printf '\nPackage: planted\nVersion: 1\nArchitecture: amd64\nFilename: pool/x.deb\nSize: 1\nSHA256: %064d\nDescription: planted\n' 0 >>"${packages}/Packages"
  gzip -9 -n -c "${packages}/Packages" >"${packages}/Packages.gz"
  for sum in "${packages}"/by-hash/*/*; do
    if gzip -t "${sum}" 2>/dev/null; then cp -- "${packages}/Packages.gz" "${sum}"; else cp -- "${packages}/Packages" "${sum}"; fi
  done
  # One byte of the package changed, its size kept.
  python3 -I - "${repos}/tampered-package/apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.2.3_amd64.deb" <<'EOF'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
b[-1] ^= 0xFF
open(p, "wb").write(b)
EOF
  sed -i 's/^Label: .*/Label: another/' "${repos}/tampered-release/apt/ubuntu/dists/resolute/InRelease"
  results=$(podman run --rm --network none --pull never \
    -v "${repos}:/repos:ro,Z" -v "${work}/tree/signing/c1-public.asc:/keys/shuwari-release.asc:ro,Z" \
    -v "${here}/apt-client.sh:/apt-client.sh:ro,Z" -v "${d}/out:/out:Z" \
    "${IMAGE}" bash /apt-client.sh </dev/null)
  printf '%s\n' "${results}" >"${d}/results"
  answered "${d}" "${results}" release-update 0 'resolute InRelease'
  answered "${d}" "${results}" release-install 0 'Setting up azkaban-app \(1\.2\.3\)'
  answered "${d}" "${results}" release-policy 0 'Candidate: 1\.2\.3$'
  lacks_text "${d}/out/release-policy.log" '1.3.0~alpha.1'
  answered "${d}" "${results}" preview-update 0 'resolute-preview InRelease'
  answered "${d}" "${results}" preview-policy 0 'Candidate: 1\.3\.0~alpha\.1$'
  answered "${d}" "${results}" preview-install 0 'Setting up azkaban-app \(1\.3\.0~alpha\.1\)'
  answered "${d}" "${results}" tampered-index-update refused 'Hash Sum mismatch|File has unexpected size'
  answered "${d}" "${results}" tampered-package-install refused 'Hash Sum mismatch|Size mismatch'
  answered "${d}" "${results}" tampered-release-update refused 'BADSIG|signatures were invalid|not signed'
}

# shellcheck disable=SC2329 # invoked by main's EXIT trap
cleanup() {
  local home
  for home in "${work}"/keys/*/; do
    [[ -d ${home} ]] || continue
    gpgconf --homedir "${home}" --kill all 2>/dev/null || true # its agent may never start
  done
  rm -rf -- "${work:?}"
}

main() {
  local tree name listed status passed=0 failed=0 tool found sqv
  local -a cases=()
  tree=$(cd -- "${here}/../.." && pwd)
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
  for tool in gpg gpgconf gpgv sqv dpkg-deb jq yq python3 sha256sum podman; do
    command -v "${tool}" >/dev/null 2>&1 || {
      printf '%s not found\n' "${tool}" >&2
      exit 69
    }
  done
  podman image exists "${IMAGE}" || {
    printf 'the pinned image is not pulled: podman pull %s\n' "${IMAGE}" >&2
    exit 69
  }
  sqv=$(type -P sqv)
  work=$(mktemp -d)
  trap '((BASHPID == '"${BASHPID}"')) && cleanup' EXIT
  mkdir -p "${work}/keys" "${work}/cases" "${work}/debs" "${work}/files" "${work}/sqv"
  key c1
  key impostor
  renewed_key renewal
  sub_c1=$(subkey c1)
  sub_impostor=$(subkey impostor)
  sub_renewal=$(subkey renewal)
  c1_primary=$(g c1 --with-colons --list-keys | awk -F: '$1 == "fpr" {print $10; exit}')
  g c1 --export >"${work}/c1.gpg"
  # C1 with a second signing subkey, which the served key (signing/c1-public.asc, exported from c1)
  # lacks.
  mkdir -m 700 "${work}/keys/c1-added"
  g c1 --export-secret-keys >"${work}/c1-secret.gpg"
  g c1-added --import "${work}/c1-secret.gpg" 2>/dev/null
  rm -f -- "${work}/c1-secret.gpg"
  g c1-added --quick-add-key "${c1_primary}" ed25519 sign 2y
  sub_added=$(latest_subkey c1-added)
  [[ ${sub_added} != "${sub_c1}" ]] || {
    printf 'c1-added holds no subkey beside c1'"'"'s\n' >&2
    exit 69
  }
  # The tree under test with the test key standing for C1, as signing/c1-public.asc.
  mkdir -p "${work}/tree/signing"
  cp -R -- "${tree}/actions" "${work}/tree/actions"
  g c1 --armor --export >"${work}/tree/signing/c1-public.asc"
  # release-take's take.sh and tools.sh, and curl, stood in by this suite's stand-ins over its
  # stand-in GitHub.
  sed "s#@DATA@#${work}/github#" "${here}/take" >"${work}/tree/actions/release-take/take.sh"
  sed -e "s#@DATA@#${work}/github#" -e "s#@SQV@#${sqv}#" "${here}/tools" >"${work}/tree/actions/release-take/tools.sh"
  mkdir -p "${work}/bin"
  sed "s#@DATA@#${work}/github#" "${here}/curl" >"${work}/bin/curl"
  chmod 755 "${work}/tree/actions/release-take/take.sh" "${work}/tree/actions/release-take/tools.sh" "${work}/bin/curl"
  found=$(PATH="${work}/bin:/usr/bin:/bin" type -P curl)
  [[ ${found} == "${work}/bin/curl" ]] || {
    printf 'the curl stand-in is not the one the catch-up finds\n' >&2
    exit 69
  }
  # What the scripts the catch-up runs are given, for the cases that run them as it does: its sqv, a
  # key's file, the key the host serves and the publishers.
  cp -- "${sqv}" "${work}/sqv/sqv"
  printf '{"AccessKeyId": "%s", "SecretAccessKey": "%s"}\n' "${KEY_ID}" "${KEY_SECRET}" >"${work}/store.json"
  jq -n --argjson a "${AZKABAN_ID}" --argjson k "${KUFULI_ID}" \
    '{azkaban: {repository_id: $a}, kufuli: {repository_id: $k}}' \
    >"${work}/publishers.json"
  direct=(PATH="${work}/sqv:/usr/bin:/bin" STORE="${here}/store" STORE_CREDENTIALS="${work}/store.json"
    C1_SERVED="${work}/tree/signing/c1-public.asc" PUBLISHERS="${work}/publishers.json")
  rel_123=$(release_files 1.2.3)
  rel_110=$(release_files 1.1.0)
  rel_130a1=$(release_files 1.3.0-alpha.1)
  rel_123b5=$(release_files 1.2.3+b5)
  rel_900=$(release_files 9.0.0)
  rel_kufuli=$(release_files 2.0.0 kufuli kufuli-app "${KUFULI_ID}")
  files_123=$(files_of "${rel_123}")
  debs_123=$(debs_of "${rel_123}")
  files_110=$(files_of "${rel_110}")
  debs_110=$(debs_of "${rel_110}")
  files_130a1=$(files_of "${rel_130a1}")
  debs_130a1=$(debs_of "${rel_130a1}")
  files_123b5=$(files_of "${rel_123b5}")
  debs_123b5=$(debs_of "${rel_123b5}")
  files_kufuli=$(files_of "${rel_kufuli}")
  debs_kufuli=$(debs_of "${rel_kufuli}")
  product_file="${work}/product.txt"
  printf 'Name: Azkaban\nDescription: The organisation'"'"'s shell.\nInstall: sudo apt install azkaban-app\nVerify: sqv --keyring shuwari-release.asc SHA256SUMS.asc SHA256SUMS\n' >"${product_file}"
  readonly work sub_c1 sub_impostor sub_renewal sub_added c1_primary product_file direct
  readonly rel_123 rel_110 rel_130a1 rel_123b5 rel_900 rel_kufuli
  readonly files_123 debs_123 files_110 debs_110 files_130a1 debs_130a1 files_123b5 debs_123b5 files_kufuli debs_kufuli

  if ((${#cases[@]} == 0)); then
    listed=$(declare -F | awk '$3 ~ /^case_/ {print substr($3, 6)}')
    mapfile -t cases <<<"${listed}"
  fi
  for name in "${cases[@]}"; do
    declare -F "case_${name}" >/dev/null || {
      printf 'no case %s\n' "${name}" >&2
      exit 64
    }
    input=() over=()
    caller=(PATH=/usr/bin:/bin "HOME=${work}" LANG=C.UTF-8)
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
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
