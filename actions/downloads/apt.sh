#!/usr/bin/env bash
# Targets: GitHub's Ubuntu runners and the workstation's bash 5.3, with dpkg-deb, dd, gzip, md5sum,
# sha256sum, gpg, gpgv and jq in /usr/bin. Keeps the apt repositories under apt/<distribution>/ in
# Debian's repository format (wiki.debian.org/DebianRepository/Format, read 2026-11-16; "the format"
# below), from the packages the store holds, with no tool that keeps a database between runs:
#   apt.sh stanza <deb> <filename>
#       prints the package's Packages stanza, listing it at <filename>;
#   apt.sh name <deb>
#       prints `<pool name> <package> <version> <architecture>`;
#   apt.sh add <distribution> <suite> <product> <deb>...
#       puts each package at apt/<distribution>/pool/<suite>/<product>/<name>_<version>_<arch>.deb,
#       written once, and prints each path;
#   apt.sh entry <key> <etag> <size> <sha256>
#       prints the stanza of the package stored at <key>, made from its own control member and
#       listing it at the given size and SHA-256; exit 65 for an object that is no Debian package
#       or is not at the pool name its control fields give;
#   apt.sh index <distribution> <suite> [--require <file>]
#       writes the suite's index again from the pool: Packages, Packages.gz, Release, Release.gpg and
#       InRelease, signed by C1's subkey. It lists a package only where its stored SHA-256 is one the
#       sums of a release C1 proves (prove.sh) give that release's files, a release of the product
#       whose pool path holds the package, and of this suite's channel: a pre-release's for
#       <release>-preview alone. Each listed package's stanza is made for this index by entry, so
#       nothing stored beside a package reaches the index. Every other object at a package's key,
#       whatever it holds, is left out and named in an annotation and the step summary, and none
#       stops the index. With --require, every key <file> names under this suite's pool, the
#       packages this run published, must be listed, or the index is refused before it is signed.
# A package is matched to its release by its content alone: the pool names it as Debian does, from
# its own control fields, while its release's asset may be named otherwise.
# Valid-Until is not written: a re-signing on a schedule would need C1's subkey outside a gated
# release run. So a client served an old signed index takes it as current until it reads a newer
# one, which TLS to CloudFront, and the Date no client goes back behind, stand against.
# Environment: STORE; for index, GNUPGHOME and SUBKEY (release-key's outputs), REPOSITORY_REF
# (<repository id>:<ref>), which each signature names, prove.sh's C1_SERVED and PUBLISHERS, and
# GITHUB_STEP_SUMMARY where the job has one. Exit 65 for a package refused, or one this run
# published that its index leaves out; 70 when the signed index does not verify under the key the
# host serves as signed by SUBKEY; 64 for usage; the store's codes otherwise.
# shellcheck disable=SC2154 # STORE, GNUPGHOME, SUBKEY, REPOSITORY_REF and C1_SERVED are the caller's
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH
[[ "${BASH_SOURCE@a}" == *a* ]] || {
  printf '%s: BASH_SOURCE is set by the environment\n' "$0" >&2
  exit 64
}

readonly ORIGIN='Shuwari Africa Ltd'
readonly COMPONENT=main
readonly ARCHITECTURE=amd64
# A stanza's file fields, which the index writes itself and no control file may carry (the format,
# "Packages" Indices).
readonly FILE_FIELDS='^(Filename|Size|MD5sum|SHA1|SHA256|SHA512):'
# How much of a stored package entry reads at a time from its start: a package's control member
# most often ends inside it, so one range read is the usual cost.
readonly RANGE=65536
# The ar members entry reads before control.tar: debian-binary and the `_` members deb(5) lets
# stand between it and control.tar.
readonly MEMBERS=8

# The package's control fields, refused where no index could list it: no valid package name,
# another architecture, or a file field of its own.
control() { # deb (whole, or its bytes up to the end of its control member), its name in a refusal
  local deb=$1 label=$2 fields package architecture
  fields=$(dpkg-deb --field "${deb}") || refuse 65 '%s is no Debian package dpkg-deb reads' "${label}"
  package=$(dpkg-deb --field "${deb}" Package)
  architecture=$(dpkg-deb --field "${deb}" Architecture)
  [[ ${package} =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || refuse 65 '%s names no valid package: %s' "${label}" "${package}"
  # The index is binary-amd64's alone; an Architecture: all package goes in it too, since Release
  # does not name `all` (the format, Architectures).
  [[ ${architecture} == "${ARCHITECTURE}" || ${architecture} == all ]] ||
    refuse 65 '%s is for %s, and this repository serves %s' "${label}" "${architecture}" "${ARCHITECTURE}"
  if grep -q -i -E "${FILE_FIELDS}" <<<"${fields}"; then
    refuse 65 '%s carries a file field of its own' "${label}"
  fi
  printf '%s\n' "${fields}"
}

# The format's "Packages" indices: the control file's fields, Package first, then Filename and Size
# (mandatory) and SHA256, the hash a client must require. Depends, Installed-Size and Multi-Arch
# must match the control file exactly, so every field is copied as dpkg-deb prints it. MD5sum, which
# the format only recommends, is not written: nothing proves a stored package's MD5, since its
# release's sums give SHA-256 alone and no index reads a package whole.
stanza() { # deb, its name in a refusal, filename, size, sha256
  local fields package
  fields=$(control "$1" "$2")
  package=$(dpkg-deb --field "$1" Package)
  printf 'Package: %s\n' "${package}"
  grep -v -i '^Package:' <<<"${fields}"
  printf 'Filename: %s\nSize: %s\nSHA256: %s\n' "$3" "$4" "$5"
}

# Debian's pool name for a package: name, version without its epoch, architecture.
pool_name() { # deb
  local package version architecture
  package=$(dpkg-deb --field "$1" Package)
  version=$(dpkg-deb --field "$1" Version)
  architecture=$(dpkg-deb --field "$1" Architecture)
  [[ ${version} =~ ^([0-9]+:)?[0-9][A-Za-z0-9.+~-]*$ ]] || refuse 65 '%s has no valid version: %s' "$1" "${version}"
  printf '%s_%s_%s.deb' "${package}" "${version#*:}" "${architecture}"
}

name() { # deb
  local pool package version architecture
  pool=$(pool_name "$1")
  package=$(dpkg-deb --field "$1" Package)
  version=$(dpkg-deb --field "$1" Version)
  architecture=$(dpkg-deb --field "$1" Architecture)
  printf '%s %s %s %s\n' "${pool}" "${package}" "${version}" "${architecture}"
}

add() { # distribution, suite, product, deb...
  local distribution=$1 suite=$2 product=$3 deb name filename package_type
  shift 3
  package_type=$(content_type x.deb)
  for deb in "$@"; do
    name=$(pool_name "${deb}")
    filename="pool/${suite}/${product}/${name}"
    control "${deb}" "${deb}" >/dev/null
    put_once "apt/${distribution}/${filename}" "${deb}" "${package_type}" >&2
    printf '%s\n' "apt/${distribution}/${filename}"
  done
}

# A Debian binary package is an ar archive (deb(5)): "!<arch>\n", then members, each a 60-byte header
# (its name in the first 16 bytes, its size in decimal in the 10 from byte 48, "`\n" last) and its
# data, padded to an even length: debian-binary, any member whose name begins with `_`, control.tar
# with its compression's suffix, then data.tar. dpkg-deb reads every control field from the bytes up
# to the end of control.tar's padding alone, and refuses an archive of odd length (executed with
# dpkg-deb 1.23.7, the runners' own, on packages cut there, inside data.tar, and one byte short), so
# entry reads that prefix by range, never the package whole.
entry() { # key, etag, size, sha256
  local key=$1 etag=$2 size=$3 sha256=$4 prefix="${WORK}/prefix.deb" have=0 at=8 count=0 name length end named
  : >"${prefix}"
  ((size >= 8)) || refuse 65 '%s is no ar archive' "${key}"
  held_to 8
  printf '!<arch>\n' >"${WORK}/magic"
  cmp -s -n 8 -- "${prefix}" "${WORK}/magic" || refuse 65 '%s is no ar archive' "${key}"
  while :; do
    count=$((count + 1))
    ((count <= MEMBERS)) || refuse 65 '%s holds no control.tar among its first %d members' "${key}" "${MEMBERS}"
    held_to $((at + 60))
    member "${at}"
    if ((count == 1)); then
      [[ ${name} == debian-binary ]] || refuse 65 '%s begins with %s, not debian-binary' "${key}" "${name}"
    elif [[ ${name} == control.tar || ${name} == control.tar.* ]]; then
      end=$((at + 60 + length + length % 2))
      break
    elif [[ ${name} != _* ]]; then
      refuse 65 '%s holds %s where deb(5) puts control.tar' "${key}" "${name}"
    fi
    at=$((at + 60 + length + length % 2))
  done
  held_to "${end}"
  truncate -s "${end}" -- "${prefix}"
  named=$(pool_name "${prefix}")
  [[ ${named} == "${key##*/}" ]] || refuse 65 '%s is not at the pool name its control fields give, %s' "${key}" "${named}"
  stanza "${prefix}" "${key}" "${key#apt/*/}" "${size}" "${sha256}"
}

# Extends entry's prefix to hold the package's first <n> bytes, reading RANGE at least at a time.
held_to() { # n
  local n=$1 want
  ((n <= size)) || refuse 65 '%s ends at byte %s, inside its ar archive' "${key}" "${size}"
  ((have < n)) || return 0
  want=$((have + RANGE))
  ((want >= n)) || want=${n}
  ((want <= size)) || want=${size}
  "${STORE}" read "${key}" "${etag}" "${have}" "$((want - have))" "${WORK}/range"
  cat -- "${WORK}/range" >>"${prefix}"
  have=${want}
}

# Sets entry's name and length from the ar header at byte <at> of its prefix.
member() { # at
  local header
  header=$(dd if="${prefix}" iflag=skip_bytes,count_bytes skip="$1" count=60 status=none | tr -d '\000' && printf x)
  header=${header%x}
  # shellcheck disable=SC2016 # the header's closing "`\n", not a substitution
  [[ ${#header} == 60 && ${header:58:2} == $'`\n' ]] || refuse 65 '%s has no ar member header at byte %s' "${key}" "$1"
  name=${header:0:16}
  name=${name%"${name##*[! ]}"}
  name=${name%/}
  length=${header:48:10}
  length=${length%"${length##*[! ]}"}
  [[ ${length} =~ ^[0-9]{1,10}$ ]] || refuse 65 '%s gives its member %s no size' "${key}" "${name}"
  length=$((10#${length}))
}

# The index files the Release lists, each with its size and hash, as the format's MD5Sum and SHA256
# fields lay them out.
sums() { # directory, command, file...
  local directory=$1 command=$2 file sum size
  shift 2
  for file in "$@"; do
    sum=$("${command}" <"${directory}/${file}")
    size=$(stat -c %s -- "${directory}/${file}")
    printf ' %s %s %s\n' "${sum%% *}" "${size}" "${file}"
  done
}

# An object at a package's key this index leaves out, in an annotation and the step summary; the
# run's result turns on it only where it is a package this run published (--require).
left_out() { # key, why
  printf '::warning::apt.sh: %s %s, so the index leaves it out\n' "$1" "$2" >&2
  # shellcheck disable=SC2016 # the summary's Markdown code span, not an expansion
  [[ -z ${GITHUB_STEP_SUMMARY:-} ]] || printf -- '- `%s` %s, so the index leaves it out\n' "$1" "$2" >>"${GITHUB_STEP_SUMMARY}"
}

# `<sha256> <version>` for every file a proven release of <product> names, for the releases of
# <suite>'s channel alone.
proven() { # product, suite
  local product=$1 suite=$2 listed key version preview=no status sums
  [[ ${suite} != *-preview ]] || preview=yes
  listed=$("${STORE}" list "${product}/")
  while IFS= read -r key; do
    [[ ${key} =~ ^${product}/([^/]+)/SHA256SUMS\.asc$ ]] || continue
    version=${BASH_REMATCH[1]}
    [[ ${version} =~ ${SEMVER} ]] || continue
    if [[ ${version%%+*} == *-* ]]; then
      [[ ${preview} == yes ]] || continue
    else
      [[ ${preview} == no ]] || continue
    fi
    status=0
    sums=$("${HERE}/prove.sh" sums "${product}" "${version}" 2>>"${WORK}/unproven") || status=$?
    case ${status} in
      0) awk -v v="${version}" '{print $1, v}' <<<"${sums}" ;;
      66 | 67) ;; # its packages are named as each is left out
      *) exit "${status}" ;;
    esac
  done <<<"${listed}"
}

index() { # distribution, suite, [file of the keys it must list]
  local distribution=$1 suite=$2 required=${3:-} pool listed key product status head etag sha size version stanza why dists out
  local -a keys=() debs=() stanzas=()
  local -A products=() indexed=()
  : "${GNUPGHOME:?}" "${SUBKEY:?}" "${REPOSITORY_REF:?}" "${C1_SERVED:?}" "${PUBLISHERS:?}"
  pool="apt/${distribution}/pool/${suite}/"
  listed=$("${STORE}" list "${pool}")
  [[ -z ${listed} ]] || mapfile -t keys <<<"${listed}"
  # Only <pool><product>/<name>.deb: a key deeper or shallower is no package of this suite.
  for key in "${keys[@]}"; do
    [[ ${key#"${pool}"} =~ ^([a-z0-9][a-z0-9-]*)/[^/]+\.deb$ ]] || continue
    debs+=("${key}")
    products[${BASH_REMATCH[1]}]=1
  done
  # Each product's proven files apart, so a package is listed only for a release of the product
  # whose pool path holds it.
  mkdir -p "${WORK}/proven" "${WORK}/index"
  for product in "${!products[@]}"; do
    proven "${product}" "${suite}" >"${WORK}/proven/${product}"
  done
  for key in "${debs[@]}"; do
    product=${key#"${pool}"}
    product=${product%%/*}
    # A key store.py does not read, which list printed as it holds it or percent-encoded, is left
    # out before any request is made of it.
    if [[ ! ${key##*/} =~ ^[A-Za-z0-9._+~-]+$ ]]; then
      left_out "${key}" 'is no key the store reads'
      continue
    fi
    status=0
    head=$("${STORE}" head "${key}") || status=$?
    case ${status} in
      0) ;;
      4)
        left_out "${key}" 'is no longer stored'
        continue
        ;;
      *) exit "${status}" ;;
    esac
    etag=$(jq -r '.etag' <<<"${head}")
    sha=$(jq -r '.sha256 // ""' <<<"${head}")
    size=$(jq -r '.size' <<<"${head}")
    version=''
    [[ -z ${sha} ]] || version=$(awk -v s="${sha}" '$1 == s {print $2; exit}' "${WORK}/proven/${product}")
    if [[ -z ${version} ]]; then
      left_out "${key}" "is no file of a release C1 proves for ${product} in ${suite}"
      continue
    fi
    stanza="${WORK}/index/${#stanzas[@]}.stanza"
    status=0
    "${HERE}/apt.sh" entry "${key}" "${etag}" "${size}" "${sha}" >"${stanza}" 2>"${WORK}/entry.err" || status=$?
    case ${status} in
      0) ;;
      3 | 4 | 65)
        why=$(tail -n 1 "${WORK}/entry.err")
        left_out "${key}" "(a file of ${product} ${version}) is no package this index lists: ${why#::error::}"
        continue
        ;;
      *)
        cat -- "${WORK}/entry.err" >&2
        exit "${status}"
        ;;
    esac
    stanzas+=("${stanza}")
    indexed[${key}]=1
  done
  if [[ -n ${required} ]]; then
    while IFS= read -r key; do
      [[ ${key} == "${pool}"* ]] || continue
      [[ -n ${indexed[${key}]+set} ]] ||
        refuse 65 '%s, which this run published, is left out of the index of %s (the warning above says why), so the run stops before it signs one' "${key}" "${suite}"
    done <"${required}"
  fi

  out="${WORK}/index/dists"
  dists="${COMPONENT}/binary-${ARCHITECTURE}"
  mkdir -p "${out}/${dists}"
  : >"${out}/${dists}/Packages"
  for stanza in "${stanzas[@]}"; do
    [[ ! -s ${out}/${dists}/Packages ]] || printf '\n' >>"${out}/${dists}/Packages"
    cat -- "${stanza}" >>"${out}/${dists}/Packages"
  done
  # No name or time in the gzip header, so the same Packages always compresses to the same bytes.
  gzip -9 -n -c "${out}/${dists}/Packages" >"${out}/${dists}/Packages.gz"

  # The format's "Release" files: Suite and Codename, Architectures, Components, Date in UTC with
  # +0000, MD5Sum and SHA256, each listing the indices relative to the Release file; Acquire-By-Hash,
  # whose copies a client holding a Release this publish replaced still finds.
  local date
  date=$(LC_ALL=C date -u -R)
  {
    printf 'Origin: %s\nLabel: %s\nSuite: %s\nCodename: %s\n' "${ORIGIN}" "${ORIGIN}" "${suite}" "${suite}"
    printf 'Date: %s\n' "${date}"
    printf 'Architectures: %s\nComponents: %s\n' "${ARCHITECTURE}" "${COMPONENT}"
    printf 'Description: %s packages for %s %s\n' "${ORIGIN}" "${distribution}" "${suite}"
    printf 'Acquire-By-Hash: yes\n'
    printf 'MD5Sum:\n'
    sums "${out}" md5sum "${dists}/Packages" "${dists}/Packages.gz"
    printf 'SHA256:\n'
    sums "${out}" sha256sum "${dists}/Packages" "${dists}/Packages.gz"
  } >"${out}/Release"
  sign "${out}"

  # The by-hash copies first, then the canonical names, InRelease last: a client that reads the new
  # InRelease finds every file it names. "The current version must and two or more previous versions
  # of a file should be available" (the format, by-hash), so no copy is removed, and each is written
  # once: the edges cache it a year.
  local file algorithm command sum type
  for file in Packages Packages.gz; do
    type=$(content_type "${file}")
    for algorithm in SHA256 MD5Sum; do
      command=sha256sum
      [[ ${algorithm} == SHA256 ]] || command=md5sum
      sum=$("${command}" <"${out}/${dists}/${file}")
      by_hash "apt/${distribution}/dists/${suite}/${dists}/by-hash/${algorithm}/${sum%% *}" "${out}/${dists}/${file}" "${type}"
    done
  done
  for file in "${dists}/Packages" "${dists}/Packages.gz" Release Release.gpg InRelease; do
    type=$(content_type "${file##*/}")
    "${STORE}" put "apt/${distribution}/dists/${suite}/${file}" "${out}/${file}" "${type}" "${REPLACED}" >/dev/null
  done
  printf 'indexed apt/%s/dists/%s: %d packages\n' "${distribution}" "${suite}" "${#stanzas[@]}"
}

# Puts a by-hash copy where none is. One already there is left as it is where its stored SHA-256 is
# the file's, the one its name gives (a SHA256 copy's name is that SHA-256, an MD5Sum copy's the MD5
# of the same file); otherwise apt would refuse it at every edge for a year, so the run stops,
# naming it for an administrator, whose removal of it the edges keep serving until its path is
# invalidated.
by_hash() { # key, file, content type
  local key=$1 file=$2 type=$3 status=0 head stored here_sum
  "${STORE}" put "${key}" "${file}" "${type}" "${ONCE}" --create >/dev/null || status=$?
  case ${status} in
    0) ;;
    3)
      head=$("${STORE}" head "${key}")
      stored=$(jq -r '.sha256 // ""' <<<"${head}")
      here_sum=$(sha256sum <"${file}")
      [[ ${stored} == "${here_sum%% *}" ]] ||
        refuse 65 '%s holds other bytes than its name gives: an administrator removes it and invalidates /%s at CloudFront, and the run is made again' "${key}" "${key}"
      ;;
    *) exit "${status}" ;;
  esac
}

# Whether gpgv verifies <file> under the key the host serves as signed by SUBKEY, read from its
# status lines (GnuPG's doc/DETAILS): a VALIDSIG naming that subkey, and none of EXPKEYSIG,
# REVKEYSIG, EXPSIG, BADSIG, ERRSIG or NO_PUBKEY. gpgv's exit status alone passes a good signature
# by a subkey the served key holds expired, EXPKEYSIG.
verified() { # what is verified, gpgv argument...
  local what=$1 status
  shift
  status=$(gpgv --status-fd 1 --keyring "${WORK}/c1.gpg" "$@" 2>/dev/null) ||
    refuse 70 '%s does not verify under the key the host serves' "${what}"
  awk -v want="${SUBKEY^^}" '
    $1 == "[GNUPG:]" && $2 == "VALIDSIG" && $3 == want { valid = 1 }
    $1 == "[GNUPG:]" && $2 ~ /^(EXPKEYSIG|REVKEYSIG|EXPSIG|BADSIG|ERRSIG|NO_PUBKEY)$/ { bad = $2 }
    END { exit !(valid && bad == "") }' <<<"${status}" ||
    refuse 70 '%s does not verify under the key the host serves as signed by its live subkey %s' "${what}" "${SUBKEY}"
}

# InRelease clear-signed and Release.gpg detached, by C1's subkey, each naming this run; then each
# verified against the key the host serves, so what is uploaded is what an operator holding it
# accepts.
sign() { # directory holding Release
  local directory=$1 home
  local -a gpg=(gpg --homedir "${GNUPGHOME}" --batch --yes --pinentry-mode loopback --passphrase ''
    --digest-algo SHA512 --sig-notation "repository-ref@shuwari.africa=${REPOSITORY_REF}" --local-user "${SUBKEY}!")
  "${gpg[@]}" --clearsign --output "${directory}/InRelease" "${directory}/Release"
  "${gpg[@]}" --armor --detach-sign --output "${directory}/Release.gpg" "${directory}/Release"
  home=$(mktemp -d -p "${WORK}")
  gpg --homedir "${home}" --batch --quiet --dearmor --output "${WORK}/c1.gpg" "${C1_SERVED}"
  verified Release.gpg "${directory}/Release.gpg" "${directory}/Release"
  verified InRelease --output "${WORK}/signed" "${directory}/InRelease"
  cmp -s -- "${WORK}/signed" "${directory}/Release" || refuse 70 'InRelease signs other text than Release'
  gpgconf --homedir "${home}" --kill all 2>/dev/null || true # its agent may never have started
}

main() {
  local here
  here=$(realpath -- "${BASH_SOURCE[0]}")
  here=$(dirname -- "${here}")
  # shellcheck source=actions/downloads/lib.sh
  . "${here}/lib.sh"
  HERE=${here}
  # Bytes, as an ar header and a control file are read.
  export LC_ALL=C
  for tool in dpkg-deb dd tr truncate gzip md5sum sha256sum gpg gpgv gpgconf jq awk cmp; do
    command -v "${tool}" >/dev/null 2>&1 || refuse 69 '%s not found' "${tool}"
  done
  WORK=$(mktemp -d)
  trap '((BASHPID == '"${BASHPID}"')) && rm -rf -- "${WORK}"' EXIT
  case ${1:-} in
    stanza)
      (($# == 3)) || refuse 64 'usage: apt.sh stanza <deb> <filename>'
      local size sum
      size=$(stat -c %s -- "$2")
      sum=$(sha256sum <"$2")
      stanza "$2" "$2" "$3" "${size}" "${sum%% *}"
      ;;
    name)
      (($# == 2)) || refuse 64 'usage: apt.sh name <deb>'
      name "$2"
      ;;
    add)
      (($# >= 5)) || refuse 64 'usage: apt.sh add <distribution> <suite> <product> <deb>...'
      : "${STORE:?}"
      shift
      add "$@"
      ;;
    entry)
      (($# == 5)) && [[ -n $3 && $4 =~ ^[1-9][0-9]*$ && $5 =~ ^[0-9a-f]{64}$ ]] ||
        refuse 64 'usage: apt.sh entry <key> <etag> <size> <sha256>'
      : "${STORE:?}"
      entry "$2" "$3" "$4" "$5"
      ;;
    index)
      (($# == 3)) || [[ $# == 5 && $4 == --require && -f $5 ]] ||
        refuse 64 'usage: apt.sh index <distribution> <suite> [--require <file>]'
      : "${STORE:?}"
      index "$2" "$3" "${5:-}"
      ;;
    *) refuse 64 'usage: apt.sh stanza|name|add|entry|index ...' ;;
  esac
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
