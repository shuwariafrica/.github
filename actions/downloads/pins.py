#!/usr/bin/env -S python3 -I
"""Prints release-take's own tool and keyserver pins, NAME=value a line, as its action.yml at this
commit gives them to take.sh for this machine's architecture, so the catch-up runs take.sh with the
very pins its step would: TAKE_GH_URL, TAKE_GH_SHA256, TAKE_SQV_URL, TAKE_SQV_SHA256, TAKE_HKP and
TAKE_VKS. A value is a literal, with `${{ runner.arch == 'ARM64' && '<a>' || '<b>' }}` standing for
<a> on arm64 and <b> on x64; any other expression is refused.
Usage: pins.py <release-take's action.yml>
Exit 65 for a file it cannot read the six from, 64 for usage, 69 for another architecture."""

import os
import re
import sys

NAMES = ("TAKE_GH_URL", "TAKE_GH_SHA256", "TAKE_SQV_URL", "TAKE_SQV_SHA256", "TAKE_HKP", "TAKE_VKS")
ARCH = re.compile(r"\$\{\{ runner\.arch == 'ARM64' && '([^']*)' \|\| '([^']*)' \}\}")
LINE = re.compile(r"^ {8}(TAKE_[A-Z0-9_]+): (.+)$")


def main(argv):
    if len(argv) != 1:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 64
    machine = os.uname().machine
    if machine not in ("x86_64", "aarch64"):
        print(f"pins.py: no pin for {machine}", file=sys.stderr)
        return 69
    arm = machine == "aarch64"
    found = {}
    for line in open(argv[0], encoding="utf-8").read().splitlines():
        match = LINE.match(line)
        if not match or match.group(1) not in NAMES:
            continue
        value = ARCH.sub(lambda m: m.group(1) if arm else m.group(2), match.group(2))
        if "${{" in value or not re.fullmatch(r"[A-Za-z0-9:/._~%+-]+", value):
            print(f"pins.py: {match.group(1)} is no pin this reads: {match.group(2)}", file=sys.stderr)
            return 65
        if match.group(1) in found:
            print(f"pins.py: {match.group(1)} given twice", file=sys.stderr)
            return 65
        found[match.group(1)] = value
    missing = [name for name in NAMES if name not in found]
    if missing:
        print(f"pins.py: {argv[0]} gives no {', '.join(missing)}", file=sys.stderr)
        return 65
    for name in NAMES:
        print(f"{name}={found[name]}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
