#!/usr/bin/env -S python3 -I
"""A product's page on the download host, and each release's manifest.

  page.py check <product file>
  page.py manifest <product> <version> <channel> <product file> <files> <packages>
      prints the release's manifest: <files> holds a line `<name> <sha256> <size>` per directly
      fetched file, <packages> a line `<distribution> <suite> <key> <package> <version> <arch>
      <sha256>` per package
  page.py check-manifest <manifest> <product> <version>
      refuses a manifest not of the shape `manifest` writes for that product and version
  page.py product <product> <directory> <out> <named> [<withheld>]
      writes the product's page, <product>/index.html, from the manifests in <directory>, each
      `<version>.json`, checked again and one that fails left off and named, with the day C1 signed it
      in `<version>.day` beside it where that is known. The page offers one version and names no other:
      the one <named>, or for an empty <named> what `offered` says; it links to the host's own page for C1's key and the apt setup, and states neither
      itself. <withheld> is catch-up.sh's list of the releases it passed over as withheld,
      `[{"tag": ..., "reason": ...}]`: the page names each the host does not carry, with its reason, and
      offers none of them
  page.py each <product> <directory> <out directory>
      writes <version>.html for each release in <directory>, read as `product` reads it: the product's
      page as it is where that version is the one offered, for whoever is sent to the version her own
      office takes
  page.py order
      prints the SemVer versions it reads, one a line, in precedence order, lowest first

A product file is the product's own text, in its release, from its guide: fields `Name` (one line),
`Description`, `Install` and `Verify`, each `Field: text` with continuation lines indented by one
space and ` .` for an empty line, as a Debian control field is. It is shown as text, never as markup.
Exit 65 for a product file refused, 66 for a manifest refused, 67 where <named> is none of the releases
in <directory>, with nothing written, 64 for usage.
"""

import datetime
import html
import json
import os
import re
import sys
import urllib.parse

FIELDS = ("Name", "Description", "Install", "Verify")
LIMIT = 64 * 1024
WINDOWS = (".msix", ".msixbundle", ".appinstaller", ".exe", ".msi")
NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+~-]*$")
HEX = re.compile(r"^[0-9a-f]{64}$")
LOWER = re.compile(r"^[a-z][a-z0-9-]*$")
SEMVER = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$")


class Refused(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def about(path):
    """The product file's fields, refused unless it holds exactly the four, in UTF-8 text."""
    data = open(path, "rb").read()
    if len(data) > LIMIT:
        raise Refused(65, f"{path} is over {LIMIT} bytes")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError as e:
        raise Refused(65, f"{path} is not UTF-8: {e}") from e
    if re.search(r"[\x00-\x08\x0b-\x1f\x7f]", text):
        raise Refused(65, f"{path} holds a control character")
    fields, name = {}, None
    for number, line in enumerate(text.splitlines(), 1):
        if line.startswith(" "):
            if name is None:
                raise Refused(65, f"{path}:{number}: a continuation line before any field")
            fields[name].append("" if line == " ." else line[1:])
        elif line.strip() == "":
            raise Refused(65, f"{path}:{number}: an empty line; write ' .' for one inside a field")
        else:
            match = re.match(r"^([A-Za-z-]+):(.*)$", line)
            if not match or match.group(1) not in FIELDS:
                raise Refused(65, f"{path}:{number}: no field this file takes; it takes {', '.join(FIELDS)}")
            name = match.group(1)
            if name in fields:
                raise Refused(65, f"{path}:{number}: {name} given twice")
            first = match.group(2).strip()
            fields[name] = [first] if first else []
    missing = [f for f in FIELDS if not fields.get(f)]
    if missing:
        raise Refused(65, f"{path} gives no {', '.join(missing)}")
    if len(fields["Name"]) != 1:
        raise Refused(65, f"{path}: Name is one line")
    return {f.lower(): "\n".join(fields[f]) for f in FIELDS}


def manifest(product, version, channel, product_file, files, packages):
    listed = []
    for line in open(files).read().splitlines():
        name, sha256, size = line.split(" ")
        listed.append({"name": name, "sha256": sha256, "size": int(size)})
    held = []
    for line in open(packages).read().splitlines():
        distribution, suite, key, package, pversion, architecture, sha256 = line.split(" ")
        held.append({"distribution": distribution, "suite": suite, "key": key, "package": package,
                     "version": pversion, "architecture": architecture, "sha256": sha256})
    return {
        "product": product,
        "version": version,
        "channel": channel,
        "files": sorted(listed, key=lambda f: f["name"]),
        "packages": sorted(held, key=lambda p: p["key"]),
        "about": about(product_file),
    }


def shaped(m, product, version):
    """The manifest `manifest` writes for this product and version, or Refused: what a stored
    manifest holds reaches the page only once every value is of its type and every file lies in the
    release's own directory."""
    def need(ok, what):
        if not ok:
            raise Refused(66, f"{product}/{version}/manifest.json: {what}")

    need(isinstance(m, dict) and set(m) == {"product", "version", "channel", "files", "packages", "about"}, "not a manifest's fields")
    need(isinstance(m["product"], str) and isinstance(m["version"], str) and isinstance(version, str), "a product or version not text")
    need(m["product"] == product and m["version"] == version and SEMVER.match(version), "another product or version than its key")
    need(m["channel"] == ("preview" if "-" in version.partition("+")[0] else "release"), "a channel its version does not have")
    need(isinstance(m["files"], list) and isinstance(m["packages"], list), "files or packages not a list")
    names = set()
    for f in m["files"]:
        need(isinstance(f, dict) and set(f) == {"name", "sha256", "size"}, "a file not of name, sha256 and size")
        need(isinstance(f["name"], str) and NAME.match(f["name"]) and f["name"] not in ("manifest.json", "index.html"), "a file named outside its directory")
        need(isinstance(f["sha256"], str) and HEX.match(f["sha256"]), "a file's sha256 not 64 hex digits")
        need(type(f["size"]) is int and f["size"] >= 0, "a file's size not a whole number")
        need(f["name"] not in names, "a file listed twice")
        names.add(f["name"])
    for p in m["packages"]:
        need(isinstance(p, dict) and set(p) == {"distribution", "suite", "key", "package", "version", "architecture", "sha256"},
             "a package not of its seven fields")
        need(all(isinstance(p[k], str) for k in p), "a package field not text")
        need(LOWER.match(p["distribution"]) and LOWER.match(p["suite"]) and HEX.match(p["sha256"]), "a package's distribution, suite or sha256 malformed")
        pool = f"apt/{p['distribution']}/pool/{p['suite']}/{product}/"
        need(p["key"].startswith(pool) and NAME.match(p["key"][len(pool):]) and p["key"].endswith(".deb"), "a package outside its product's pool")
        need(re.match(r"^[a-z0-9][a-z0-9+.-]+$", p["package"]) and re.match(r"^[0-9A-Za-z.+~:-]+$", p["version"])
             and LOWER.match(p["architecture"]), "a package's name, version or architecture malformed")
    a = m["about"]
    need(isinstance(a, dict) and set(a) == {"name", "description", "install", "verify"} and all(isinstance(v, str) for v in a.values()),
         "no product text of its four fields")
    return m


def withheld_list(path):
    """catch-up.sh's withheld releases, or Refused unless each is a v-prefixed SemVer tag and a reason."""
    try:
        listed = json.load(open(path, encoding="utf-8"))
    except (ValueError, UnicodeDecodeError) as error:
        raise Refused(64, f"{path} is no JSON: {error}") from error
    if not (isinstance(listed, list) and all(
            isinstance(w, dict) and set(w) == {"tag", "reason"} and isinstance(w["tag"], str) and isinstance(w["reason"], str)
            and w["tag"].startswith("v") and SEMVER.fullmatch(w["tag"][1:]) for w in listed)):
        raise Refused(64, f"{path} is not a list of withheld tags, each with its reason")
    return listed


def precedence(version):
    """SemVer 2.0.0's precedence (item 11): the release triple, then a release above any of its
    pre-releases, whose dot-separated identifiers compare numerically where numeric, below any
    alphanumeric one, and lexically otherwise; build metadata takes no part."""
    core, _, rest = version.partition("+")[0].partition("-")
    triple = tuple(int(n) for n in core.split("."))
    if not rest:
        return (triple, 1, ())
    ids = tuple((0, int(i), "") if i.isdigit() else (1, 0, i) for i in rest.split("."))
    return (triple, 0, ids)


def offered(manifests, named=""):
    """The one version to take: the one named. Where none is, the newest release from 1.0.0 on, and until there is one
    the newest of all, a pre-release among them, since before 1.0.0 nothing older need still work with what stands
    today."""
    if named:
        return next((m for m in manifests if m["version"] == named), None)
    ordered = sorted(manifests, key=lambda m: precedence(m["version"]))
    stable = [m for m in ordered if m["channel"] == "release" and precedence(m["version"])[0][0] > 0]
    return (stable or ordered or [None])[-1]


def e(text):
    return html.escape(text, quote=True)


def href(*segments):
    """A path on the host, each segment percent-encoded, a `+` among them."""
    return "/" + "/".join(urllib.parse.quote(s, safe="") for s in segments)


def file_item(m, f):
    return (f"<li><a href=\"{e(href(m['product'], m['version'], f['name']))}\">{e(f['name'])}</a> ({e(str(int(f['size'])))} bytes)"
            f"<br><small>SHA-256 <code>{e(f['sha256'])}</code></small></li>")


def spoken(day):
    d = datetime.date.fromisoformat(day)
    return f"{d.day} {d:%B} {d.year}"


def taking(m, day):
    """How to take the version: each file for Windows as one press, and the packages by apt."""
    name, version = m["about"]["name"], m["version"]
    windows = [f for f in m["files"] if f["name"].lower().endswith(WINDOWS)]
    parts = []
    for f in windows:
        kind = "" if len(windows) == 1 else f" ({f['name'].rpartition('.')[2]})"
        facts = [f["name"], f"{max(1, round(f['size'] / 1e6))} MB", *([spoken(day)] if day else [])]
        parts.append(f"<p class=\"take\"><a href=\"{e(href(m['product'], version, f['name']))}\">Download {e(name)} {e(version)}{e(kind)}</a></p>\n"
                     f"<p>{e(', '.join(facts))}</p>")
    if not windows:
        parts.append(f"<p class=\"version\">{e(name)} {e(version)}{e(', ' + spoken(day)) if day else ''}</p>")
    by_distribution = {}
    for p in m["packages"]:
        by_distribution.setdefault(p["distribution"], []).append(p)
    for distribution, packages in sorted(by_distribution.items()):
        suites = sorted({p["suite"] for p in packages})
        names = " ".join(sorted({p["package"] for p in packages}))
        parts.append(f"<h2>{e(distribution.capitalize())}, from the host's apt repository</h2>")
        parts.append(f"<p>With the repository set up as <a href=\"/index.html\">the host's page</a> sets it out, its suite "
                     f"<code>{e(' '.join(suites))}</code> among your <code>Suites</code>:</p>")
        parts.append(f"<pre>{e('sudo apt update && sudo apt install ' + names)}</pre>")
        parts.append("<ul>" + "".join(f"<li><code>{e(p['package'])}</code> {e(p['version'])} ({e(p['architecture'])})</li>" for p in packages) + "</ul>")
    return "\n".join(parts)


def withheld_section(withheld):
    items = "".join(f"<li><code>{e(w['tag'])}</code>: {e(w['reason'])}</li>" for w in withheld)
    return f"<h2>Withheld</h2>\n<p>This host does not carry these releases.</p>\n<ul>{items}</ul>"


def product_page(product, manifests, withheld=(), days=None, named=""):
    # A release the host carries is not named as withheld, whatever an entry says of it.
    carried = {m["version"] for m in manifests}
    withheld = sorted((w for w in withheld if w["tag"][1:] not in carried), key=lambda w: precedence(w["tag"][1:]))
    shown = offered(manifests, named)
    if shown is None:
        name = product
        parts = ["<p>Nothing of this product is published yet.</p>"]
    else:
        a = shown["about"]
        name = a["name"]
        parts = [taking(shown, (days or {}).get(shown["version"])),
                 f"<p class=\"text\">{e(a['description'])}</p>",
                 f"<h2>Installing</h2>\n<p class=\"text\">{e(a['install'])}</p>"]
        if shown["files"]:
            parts.append("<h2>Its files</h2>\n<ul>" + "".join(file_item(shown, f) for f in shown["files"]) + "</ul>")
        parts.append(f"<h2>Checking the files</h2>\n<p>The release key and its fingerprint are on <a href=\"/index.html\">the host's page</a>.</p>\n"
                     f"<p class=\"text\">{e(a['verify'])}</p>")
    if withheld:
        parts.append(withheld_section(withheld))
    body = "\n".join(parts)
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{e(name)} - Shuwari Africa downloads</title>
<style>
body {{ font: 16px/1.5 system-ui, sans-serif; margin: 0 auto; max-width: 52rem; padding: 1rem; color: #1b1b1b; background: #fff; }}
pre, code {{ font-family: ui-monospace, monospace; font-size: 0.9em; }}
pre {{ background: #f2f2f2; padding: 0.75rem; overflow-x: auto; }}
.text {{ white-space: pre-wrap; }}
.take {{ margin: 1.5rem 0 0.5rem; }}
.take a {{ background: #0b57d0; border-radius: 0.5rem; color: #fff; display: inline-block; font-size: 1.25rem; font-weight: 600; padding: 0.75rem 1.5rem; text-decoration: none; }}
.version {{ font-size: 1.25rem; font-weight: 600; }}
small code {{ word-break: break-all; }}
@media (prefers-color-scheme: dark) {{ body {{ color: #e8e8e8; background: #121212; }} pre {{ background: #232323; }} a {{ color: #8ab4f8; }} .take a {{ color: #fff; }} }}
</style>
</head>
<body>
<h1>{e(name)}</h1>
{body}
<p><a href="/index.html">All Shuwari Africa downloads</a></p>
</body>
</html>
"""


def releases(product, directory):
    """The manifests in <directory>, each that is not of its shape left off and named, and the day of each release that
    has one."""
    found, days = [], {}
    for name in sorted(n for n in os.listdir(directory) if n.endswith(".json")):
        path = os.path.join(directory, name)
        try:
            m = json.load(open(path, encoding="utf-8"))
            found.append(shaped(m, product, m.get("version") if isinstance(m, dict) else ""))
            if os.path.exists(day := f"{path[:-len('.json')]}.day"):
                days[m["version"]] = open(day).read().strip() or None
        except (ValueError, UnicodeDecodeError, TypeError, Refused) as error:
            print(f"::warning::page.py: {name} is left off {product}'s page: {error}", file=sys.stderr)
    return found, days


def main(argv):
    if argv[:1] == ["check"] and len(argv) == 2:
        about(argv[1])
    elif argv[:1] == ["manifest"] and len(argv) == 7:
        print(json.dumps(manifest(*argv[1:]), indent=2, sort_keys=True))
    elif argv[:1] == ["check-manifest"] and len(argv) == 4:
        try:
            m = json.load(open(argv[1], encoding="utf-8"))
        except (ValueError, UnicodeDecodeError) as error:
            raise Refused(66, f"{argv[2]}/{argv[3]}/manifest.json is no JSON: {error}") from error
        shaped(m, argv[2], argv[3])
    elif argv[:1] == ["order"] and len(argv) == 1:
        versions = [line for line in sys.stdin.read().splitlines() if line]
        for version in sorted(versions, key=precedence):
            print(version)
    elif argv[:1] == ["product"] and len(argv) in (5, 6):
        product, directory, out, named = argv[1:5]
        withheld = withheld_list(argv[5]) if len(argv) == 6 else []
        found, days = releases(product, directory)
        if named and offered(found, named) is None:
            raise Refused(67, f"{product}'s page is to offer {named}, which is no release that stands and proves")
        with open(out, "w") as f:
            f.write(product_page(product, found, withheld, days, named))
    elif argv[:1] == ["each"] and len(argv) == 4:
        product, directory, out = argv[1:4]
        found, days = releases(product, directory)
        for m in found:
            with open(os.path.join(out, f"{m['version']}.html"), "w") as f:
                f.write(product_page(product, [m], days=days, named=m["version"]))
    else:
        raise Refused(64, __doc__.split("\n\n")[1])


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Refused as error:
        print(f"::error::page.py: {error}", file=sys.stderr)
        sys.exit(error.code)
