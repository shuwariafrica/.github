# shellcheck shell=bash
# Sourced by the downloads action's scripts, each of which runs `"${STORE}"`, the store interface
# (store.py, or a test's stand-in with the same commands and exit codes).

# Each object's caching, set at its upload: a path written once is cached for a year, and one every
# publish replaces for a minute, so no cache need ever be purged.
readonly ONCE='public, max-age=31536000, immutable'
# shellcheck disable=SC2034 # the sourcing scripts' own
readonly REPLACED='public, max-age=60'
# SemVer 2.0.0's grammar, which names every version the host holds.
# shellcheck disable=SC2034 # the sourcing scripts' own
readonly SEMVER='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$'

refuse() { # status, printf format, argument...
  local status=$1 format=$2
  shift 2
  # shellcheck disable=SC2059 # the caller's format
  printf "::error::${format}\n" "$@" >&2
  exit "${status}"
}

# The Content-Type a file is served with, by its name.
content_type() { # name
  case $1 in
    *.deb) printf 'application/vnd.debian.binary-package' ;;
    *.msix | *.msixbundle) printf 'application/msix' ;;
    *.appinstaller) printf 'application/appinstaller' ;;
    *.cer) printf 'application/pkix-cert' ;;
    *.asc | *.gpg) printf 'application/pgp-signature' ;;
    *.json) printf 'application/json' ;;
    *.gz) printf 'application/gzip' ;;
    *.html) printf 'text/html; charset=utf-8' ;;
    *.txt | SHA256SUMS | Packages | Release | InRelease) printf 'text/plain; charset=utf-8' ;;
    *) printf 'application/octet-stream' ;;
  esac
}

# Puts <file> at <key> where nothing is yet, and keeps what is there when it holds the same bytes, so a
# publish run again writes nothing new. Prints `written <key>` or `kept <key>`; exit 65 where the key
# holds other bytes.
put_once() { # key, file, content type
  local key=$1 file=$2 type=$3 status=0 head stored here
  # shellcheck disable=SC2154 # STORE is the sourcing script's caller's
  "${STORE}" put "${key}" "${file}" "${type}" "${ONCE}" --create >/dev/null || status=$?
  case ${status} in
    0) printf 'written %s\n' "${key}" ;;
    3)
      head=$("${STORE}" head "${key}")
      stored=$(jq -r '.sha256 // ""' <<<"${head}")
      here=$(sha256sum <"${file}")
      [[ ${stored} == "${here%% *}" ]] || refuse 65 '%s is published already, with other content' "${key}"
      printf 'kept %s\n' "${key}"
      ;;
    *) exit "${status}" ;;
  esac
}

# The day (UTC, 2026-12-27) on which the detached OpenPGP signature in <file> says it was made; empty where it says none.
# It is worth what the signature is: the caller verified it, or has just had it made.
signed_day() { # file
  local home seconds
  home=$(mktemp -d -p "${WORK:?}")
  seconds=$(gpg --homedir "${home}" --batch --list-packets "$1" 2>/dev/null | awk '!found && match($0, /, created [0-9]+,/) { found = 1; print substr($0, RSTART + 10, RLENGTH - 11) }') || seconds=''
  [[ -z ${seconds} ]] || date -u -d "@${seconds}" +%F
}

# withheld-files' patterns, one a line, from its text as the input gives it, any whitespace between
# them; refuses a pattern that is not a file name with `*` among its characters, one that is `*`
# alone, and one that would withhold SHA256SUMS, its signature or a manifest, which the host serves
# for every release. Exit 64 for a pattern refused.
withheld_patterns() { # text
  local pattern name
  local -a patterns=()
  read -r -d '' -a patterns <<<"$1" || true # read reaches the text's end before any NUL
  for pattern in "${patterns[@]}"; do
    [[ ${pattern} =~ ^[A-Za-z0-9._+~*-]+$ && ${pattern} == *[!*]* ]] ||
      refuse 64 'withheld-files holds a pattern that is no file name of letters, digits, ._+~- and *: [%s]' "${pattern}"
    for name in SHA256SUMS SHA256SUMS.asc manifest.json; do
      # shellcheck disable=SC2053 # the pattern is a glob
      [[ ${name} != ${pattern} ]] || refuse 64 'withheld-files'"'"' pattern %s would keep %s, which the host serves for every release, off it' "${pattern}" "${name}"
    done
    printf '%s\n' "${pattern}"
  done
}

# Whether <name> is a file the host never serves: one WITHHELD_FILES, withheld_patterns' lines, matches.
withheld_file() { # name
  local pattern
  while IFS= read -r pattern; do
    # shellcheck disable=SC2053 # the pattern is a glob
    if [[ -n ${pattern} && $1 == ${pattern} ]]; then
      return 0
    fi
  done <<<"${WITHHELD_FILES:-}"
  return 1
}
