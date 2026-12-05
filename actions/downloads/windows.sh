#!/usr/bin/env bash
# Targets: GitHub's Ubuntu runners and the workstation's bash 5.3. Puts each directly fetched file of
# a release at <product>/<version>/<name>, the address the release keeps: the installer a person
# fetches, its certificate, SHA256SUMS and C1's signature of it. A name already there with the same
# bytes is kept, so a publish run again writes nothing; with other bytes it is refused.
# Usage: windows.sh <product> <version> <file>...
# Environment: STORE, the store interface. Prints a line per file; exit 65 for a file the store holds
# otherwise, 64 for usage, the store's codes otherwise.
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH
[[ "${BASH_SOURCE@a}" == *a* ]] || {
  printf '%s: BASH_SOURCE is set by the environment\n' "$0" >&2
  exit 64
}

main() {
  local here product version file type
  here=$(realpath -- "${BASH_SOURCE[0]}")
  here=$(dirname -- "${here}")
  # shellcheck source=actions/downloads/lib.sh
  . "${here}/lib.sh"
  (($# >= 3)) || refuse 64 'usage: windows.sh <product> <version> <file>...'
  : "${STORE:?}"
  product=$1 version=$2
  shift 2
  for file in "$@"; do
    type=$(content_type "${file##*/}")
    put_once "${product}/${version}/${file##*/}" "${file}" "${type}"
  done
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
