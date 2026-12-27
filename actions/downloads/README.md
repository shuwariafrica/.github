# downloads

Puts a repository's releases onto `https://downloads.shuwari.africa`, from a publishing workflow of
its own that runs beside the release run at the same `v*` tag's push. The release run is untouched,
and a host that fails neither fails nor delays a release: the next tag's run publishes what this one
did not. The host is a Cloudflare R2 bucket. A repository publishes a product once
`release/downloads.json` names it as the product's publisher, and its `release` environment holds the
variables `DOWNLOADS_ENDPOINT`, `DOWNLOADS_BUCKET` and `DOWNLOADS_ACCESS_KEY_ID` and the secret
`DOWNLOADS_SECRET_ACCESS_KEY`: an R2 key that reads and writes that bucket's objects.

`.github/workflows/downloads.yml` (`tests/downloads/gate-fixture.yml`, which the release gate's check
reads as `exit 0, 0 lines`):

```yaml
name: downloads
on:
  push:
    tags: ["v[0-9]+.[0-9]+.[0-9]+*"]
permissions:
  contents: read
jobs:
  wait:
    runs-on: ubuntu-26.04
    timeout-minutes: 340
    permissions:
      contents: read
    defaults:
      run:
        shell: /usr/bin/env -u GITHUB_ENV -u GITHUB_PATH -u GITHUB_ARTIFACTS /usr/bin/bash --noprofile --norc -euo pipefail -O inherit_errexit {0}
    steps:
      - uses: shuwariafrica/.github/actions/downloads/wait@<commit>
        with:
          token: ${{ github.token }}
  publish:
    needs: [wait]
    if: ${{ needs.wait.result == 'success' }}
    runs-on: ubuntu-26.04
    timeout-minutes: 120
    environment: release
    permissions:
      contents: read
      attestations: read
      id-token: write # release-key's, for C1's subkey
    defaults:
      run:
        shell: /usr/bin/env -u GITHUB_ENV -u GITHUB_PATH -u GITHUB_ARTIFACTS /usr/bin/bash --noprofile --norc -euo pipefail -O inherit_errexit {0}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - id: key
        uses: shuwariafrica/.github/actions/release-key@<commit>
        with:
          tenant-id: ${{ vars.AZURE_TENANT_ID }}
          client-id: ${{ vars.RELEASE_SIGNING_CLIENT_ID }}
          vault-url: ${{ vars.RELEASE_SIGNING_VAULT_URL }}
          fingerprint: ${{ vars.C1_FINGERPRINT }}
      - uses: shuwariafrica/.github/actions/downloads@<commit>
        with:
          endpoint: ${{ vars.DOWNLOADS_ENDPOINT }}
          bucket: ${{ vars.DOWNLOADS_BUCKET }}
          access-key-id: ${{ vars.DOWNLOADS_ACCESS_KEY_ID }}
          secret-access-key: ${{ secrets.DOWNLOADS_SECRET_ACCESS_KEY }}
          product: azkaban
          product-file: downloads.txt
          token: ${{ github.token }}
          workflow: .github/workflows/release.yml
          gnupghome: ${{ steps.key.outputs.gnupghome }}
          subkey: ${{ steps.key.outputs.subkey }}
```

The wait job holds no credential: it reads the tag's release until GitHub answers it as published.
The publishing job refuses a run whose own tag names no SemVer version, and, before it publishes
anything, one where the subkey `release-key` signs with is not a live signing subkey of the key the
host serves: C1's subkey was renewed or replaced before that key was, and an administrator puts the
renewed key at the host's `keys/shuwari-release.asc` and in this action's `signing/c1-public.asc`, then
the run is made again. It lists the repository's published releases and counts one as held only where it
proves: its `/<product>/<version>/manifest.json` lists files stored at the SHA-256 its `SHA256SUMS`
gives them, and that `SHA256SUMS` is signed by C1, under the key the host serves, for this repository
(as `release/downloads.json` names it) and tag. A version whose paths hold a manifest that
does not prove stops the run red, naming them: an administrator removes them. Where what keeps it
from proving is the served key, which lacks the key that signed its sums or holds that subkey
expired before it signed, the run says the served key is behind C1's instead. A release whose tag
names no SemVer version is warned of and passed over.

A release that `release/downloads.json` withholds, by its exact tag, is passed over where the host
stores nothing of it, and the releases after it publish: the run's log, its step summary and
the product's page name it with its reason. An entry never covers what the host stores: a held
release stays carried, with a warning; paths that do not prove stop the run as above; and where the
host stores any path of the version without its manifest, under `/<product>/<version>/` or as the
product's pool package of that version, the run stops red, naming them. An entry naming no
published release is warned of. A run whose own tag is withheld publishes nothing of it, and its
outcome rests on the rest.

A file of a release that `withheld-files` names, such as its symbol files, stays in the release,
its `SHA256SUMS` and their attestation, and the host never serves it: the publish leaves it out of
the host's paths and the release's `manifest.json`, and a held release proves only where its
manifest lists none of them and the host stores none of them. The input holds file-name patterns
whose one wildcard is `*`. A pattern that matches no file of a release the run publishes refuses
that release, so a pattern that misses the file it was written for never lets that file be
served; one that would match `SHA256SUMS`, its signature or `manifest.json` refuses the run. The
host's `SHA256SUMS` still names each withheld file and its SHA-256, so it is checked with
`sha256sum --check --ignore-missing`.

The rest it takes in SemVer order, the run's own tag's among them, each proven before anything of it
is written:
- GitHub marks it a pre-release exactly where its version has a pre-release part;
- through `release-take`'s `take.sh` at this commit: its tag is signed by an admitted core key, its
  `SHA256SUMS` is signed by C1 for this repository and tag, and each of its files matches the sums
  and is attested by `workflow`;
- a pre-release's packages give its version as their control `Version`, the pre-release's `-` written
  `~` (`0.2.0-alpha.1` is `0.2.0~alpha.1`), so Debian orders it below its release. Its asset's file
  name may keep the hyphen: the pool names a package as Debian does, from its control fields, and a
  package is tied to its release by its SHA-256 alone.

The first release that fails a proof stops the run red, and none after it is published. A pre-release
goes to the suite `<apt-release>-preview` alone, which a releases-only apt line never reads. Its
`manifest.json` is written last, after its suite's index and its product's page, so a run that stops
before it leaves the release to be published again whole. Every run, whatever it finds missing, then
writes both suites' indexes and its product's page again. An index lists only the packages whose
SHA-256 a proven release names, of the product whose pool path holds them and of their channel, each
under Debian's name for it, and makes each one's entry from the package's own control member, read by
range: nothing stored beside a package reaches an index. Every other object at a package's path is
named in an annotation and the step summary and left out, and none stops the index. A run whose index
leaves out a package it published is red, before that index is signed, and its release is not held. Both jobs run on GitHub's Ubuntu images, whose `/usr/bin`
holds curl, jq, python3, dpkg-deb, gzip, gpg, gpgv, tar and coreutils; the publishing job installs the
sqv `release-take` fixes by digest. Each step runs with `PATH=/usr/bin:/bin` and none of the job's
environment but its step summary.

## The product file

The product's own text for its page, from its guide, in the form of a Debian control file's fields,
shown as text:

```
Name: Azkaban
Description: What it is, in a line or more.
 A continuation line starts with a space, and ` .` stands for an empty line.
Install:
 How to install it, on each platform it ships for.
Verify:
 How to check its files against C1.
```

## The host's paths

- `/index.html`, the host's page: C1's key, its fingerprint, the apt setup and a link to each
  product's page. An administrator puts it there, and no publish writes it;
- `/keys/shuwari-release.asc`, C1's public key: an administrator's, as the page is;
- `/<product>/index.html`, the product's page, from its proven releases. It offers one version, with
  the day C1 signed it, and names no other: the one `/<product>/offered.txt` names. Without that file it
  is the newest release from 1.0.0 on, and until there is one the newest version of all, a pre-release or
  not, since an older one need not work with what stands today. It links to the host's page for C1's
  key, and names what the host withholds;
- `/<product>/offered.txt`, the version for whoever comes to the page, where the newest is not yet for
  everybody: an administrator's, and no publish writes it. Where it names a release that does not stand
  or does not prove, the page is left as it was, with a warning;
- `/<product>/<version>/<file>`, every file of a release and its `manifest.json`, written once;
- `/<product>/<version>/index.html`, the product's page as it is where that version is the one offered:
  where an office sends whoever needs the version it takes;
- `/apt/<distribution>/`, a Debian repository: `dists/<suite>/` and `pool/<suite>/<product>/`;
- `/locks/publish`, while a publish holds the host's lock: who holds it.

`/<product>/<channel>.appinstaller` is kept free for a Windows update channel, which nothing writes.

The host serves every key of the bucket, so nothing is put there that anybody may not read.

## What it accepts

- The publishing job waits for the host's one lock while it holds the bucket's key and C1's subkey:
  one publish at a time needs it, and each publish's work ends inside the lock's lease.
- `Release` and `Release.gpg` are replaced by two puts, so a client reading the pair between them sees
  a bad signature; apt reads `InRelease`, put last, first.
- `take.sh` reads C1's and the core keys' revocations from both keyservers: an outage of either stops
  the run red, and the run is made again.
- One release that fails its proofs keeps every later release off the host until an administrator
  removes what the host stores of it, withholds it in `release/downloads.json`, or both, or the
  owner makes it a draft.
- A release of the lock that met its own resent delete reads it as taken, and the run is red though
  its publish completed; the next run publishes nothing again and recovers the index and the page.
- A publishing job holds a key to the whole bucket, so it can replace or remove anything the host
  serves: any product's files and pages, the host's own page and C1's key. No file so replaced proves,
  none enters a signed index, and a run stops where the served key is not this action's; but a page or
  a directly fetched file stays replaced until a run or an administrator finds it, and only C1's key
  obtained elsewhere shows it to whoever fetches it.
