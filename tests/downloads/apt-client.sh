#!/usr/bin/env bash
# Targets: the pinned Ubuntu 26.04 image's bash, as root, with no network. An operator's apt against
# the repositories the downloads tests built, each mounted under /repos and read through file:, with
# C1's key at /keys/shuwari-release.asc, which it keeps where sources.list(5) has an operator keep a
# keyring she manages, /etc/apt/keyrings. Prints `<check> <exit>` per check, each check's output in
# /out/<check>.log:
#   release-update, release-install, release-policy  - a releases-only line;
#   preview-update, preview-policy, preview-install  - the line with the preview suite added;
#   tampered-index-update                            - a Packages that is not the one InRelease names;
#   tampered-package-install                         - a package that is not the one Packages names;
#   tampered-release-update                          - an InRelease whose text is not what C1 signed.
set -uo pipefail

rm -f /etc/apt/sources.list /etc/apt/sources.list.d/*
install -m 644 /keys/shuwari-release.asc /etc/apt/keyrings/shuwari-release.asc

line() { # repository, suites
  cat >/etc/apt/sources.list.d/shuwari.sources <<EOF
Types: deb
URIs: file:/repos/$1/apt/ubuntu
Suites: $2
Components: main
Signed-By: /etc/apt/keyrings/shuwari-release.asc
EOF
  rm -rf /var/lib/apt/lists/*
}

check() { # name, command...
  local name=$1
  shift
  "$@" >"/out/${name}.log" 2>&1
  printf '%s %s\n' "${name}" "$?"
}

# apt-get update exits 0 with a warning where an index fails its hash; -o APT::Update::Error-Mode=any
# makes any such failure its exit.
update() {
  apt-get -o APT::Update::Error-Mode=any update
}

line good resolute
check release-update update
check release-install apt-get install -y --no-install-recommends azkaban-app
check release-policy apt-cache policy azkaban-app
line good "resolute resolute-preview"
check preview-update update
check preview-policy apt-cache policy azkaban-app
check preview-install apt-get install -y --no-install-recommends azkaban-app
line tampered-index resolute
check tampered-index-update update
line tampered-package resolute
apt-get -o APT::Update::Error-Mode=any update >/out/tampered-package-update.log 2>&1
# The good package is in apt's cache from its install; only a download reads the tampered one.
apt-get remove -y azkaban-app >/dev/null 2>&1
apt-get clean
check tampered-package-install apt-get install -y --no-install-recommends azkaban-app
line tampered-release resolute
check tampered-release-update update
