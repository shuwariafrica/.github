#!/usr/bin/env -S python3 -I
"""The downloads action's one store interface: the objects of the download host's bucket, over
HTTPS under Signature Version 4, and the role session STS issues for the job's OIDC token.

  store.py get <key> <out>
  store.py read <key> <etag> <offset> <length> <out>
      writes <length> bytes of the object from <offset>, read by range only while its ETag is
      <etag> (If-Match), so from the object head gave
  store.py head <key>
      prints {"etag", "sha256", "size", "last_modified", "date"}: the hex SHA-256 the object was
      put with (null for one put without it), its length, and S3's own times as epoch seconds
  store.py list <prefix>
      prints every key under <prefix>, one a line; a key holding a character no key the store reads
      holds is printed percent-encoded, so it stays one line, which no command takes
  store.py put <key> <file> <content type> <cache control> [--create | --replace <etag>]
      prints the new ETag; --create puts only where no object is (If-None-Match: *), --replace
      only over the object of that ETag (If-Match)
  store.py delete <key> --if-match <etag>
  store.py assume <role arn> <session name> <token file> <credentials out>

Environment: STORE_BUCKET, STORE_REGION and STORE_OWNER (the account that must own the bucket),
and AWS_CREDENTIALS, the file `assume` writes; `assume` reads STORE_REGION alone.
Exit: 0 done; 3 its condition failed (412); 4 no such key (404); 5 a write kept conflicting (409);
64 usage; 70 any other refusal, S3's or STS's code and message on stderr.
"""

import base64
import datetime
import email.utils
import hashlib
import hmac
import http.client
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

S3_NS = "{http://s3.amazonaws.com/doc/2006-03-01/}"
STS_NS = "{https://sts.amazonaws.com/doc/2011-06-15/}"
EMPTY_SHA256 = hashlib.sha256(b"").hexdigest()
# What the action writes: no empty, `.` or `..` segment, and nothing S3 or a URL would read twice.
KEY = re.compile(r"^(?!.*//)(?!/)(?!.*/$)[A-Za-z0-9._+~-]+(/[A-Za-z0-9._+~-]+)*$")
RETRIED = {429, 500, 502, 503, 504}
ATTEMPTS = 5
CHUNK = 1 << 20
# Bounds the connection and each read of an answer: a request that stalls longer is one more failed
# attempt, so no call holds the job, its session or the lock past ATTEMPTS of these.
TIMEOUT = 30


class Refused(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def signing_key(secret, date, region, service):
    key = hmac.new(("AWS4" + secret).encode(), date.encode(), hashlib.sha256).digest()
    for part in (region, service, "aws4_request"):
        key = hmac.new(key, part.encode(), hashlib.sha256).digest()
    return key


def canonical_query(params):
    pairs = sorted((urllib.parse.quote(k, safe="-_.~"), urllib.parse.quote(v, safe="-_.~")) for k, v in params)
    return "&".join(f"{k}={v}" for k, v in pairs)


def authorization(method, path, query, headers, payload, access_key, secret, amz_date, region, service):
    """Signature Version 4's Authorization header over every header given, names lower-case. S3's
    path is signed as sent, never normalised (botocore 1.44.3, auth.py S3SigV4Auth)."""
    names = sorted(headers)
    canonical = "".join(f"{n}:{' '.join(headers[n].split())}\n" for n in names)
    signed = ";".join(names)
    request = "\n".join([method, path, query, canonical, signed, payload])
    scope = f"{amz_date[:8]}/{region}/{service}/aws4_request"
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(request.encode()).hexdigest()])
    signature = hmac.new(signing_key(secret, amz_date[:8], region, service), to_sign.encode(), hashlib.sha256).hexdigest()
    return f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, SignedHeaders={signed}, Signature={signature}"


def file_digests(path):
    sha = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(CHUNK), b""):
            sha.update(chunk)
    return sha.hexdigest(), base64.b64encode(sha.digest()).decode()


class Bucket:
    """One bucket, reached at <base> (https://<bucket>.s3.<region>.amazonaws.com) as <owner>'s."""

    def __init__(self, base, region, owner, credentials, clock=None, sleep=time.sleep, timeout=TIMEOUT):
        self.base = base.rstrip("/")
        self.host = urllib.parse.urlsplit(self.base).netloc
        self.region = region
        self.owner = owner
        self.credentials = credentials
        self.clock = clock or (lambda: datetime.datetime.now(datetime.timezone.utc))
        self.sleep = sleep
        self.timeout = timeout
        self.opener = opener()

    def signed(self, method, key, params=(), headers=None, payload=EMPTY_SHA256, body=None):
        path = "/" + urllib.parse.quote(key, safe="/~")
        query = canonical_query(params)
        amz_date = self.clock().strftime("%Y%m%dT%H%M%SZ")
        h = {k.lower(): v for k, v in (headers or {}).items()}
        h.update({
            "host": self.host,
            "x-amz-date": amz_date,
            "x-amz-content-sha256": payload,
            "x-amz-expected-bucket-owner": self.owner,
            "x-amz-security-token": self.credentials["SessionToken"],
        })
        h["authorization"] = authorization(method, path, query, {k: v for k, v in h.items() if k != "content-length"}, payload,
                                           self.credentials["AccessKeyId"], self.credentials["SecretAccessKey"], amz_date, self.region, "s3")
        url = self.base + path + (f"?{query}" if query else "")
        return urllib.request.Request(url, data=body, method=method, headers=h)

    def send(self, make, read):
        """Sends the request make() builds and returns read(headers, response), the whole answer
        read inside the attempt; again on throttling, a server error, a dropped or stalled
        connection or a conflicting write."""
        for attempt in range(ATTEMPTS):
            request = make()
            try:
                with self.opener.open(request, timeout=self.timeout) as response:
                    return read(response.headers, response)
            except urllib.error.HTTPError as e:
                answer = e.read()
                e.close()
                if (e.code in RETRIED or e.code == 409) and attempt + 1 < ATTEMPTS:
                    self.sleep(2 ** attempt)
                    continue
                if e.code == 409:
                    raise Refused(5, f"{request.get_method()} {request.full_url}: conflicting writes after {ATTEMPTS} attempts") from e
                raise Refused({412: 3, 404: 4}.get(e.code, 70), described(e, answer)) from e
            except (urllib.error.URLError, http.client.HTTPException, OSError) as e:
                if attempt + 1 < ATTEMPTS:
                    self.sleep(2 ** attempt)
                    continue
                raise Refused(70, f"{request.get_method()} {request.full_url}: {getattr(e, 'reason', e)}") from e
            finally:
                if request.data is not None and hasattr(request.data, "close"):
                    request.data.close()
        raise AssertionError("unreachable")

    def get(self, key, out):
        part = out + ".part"

        def read(headers, body):
            sha = hashlib.sha256()
            with open(part, "wb") as f:
                for chunk in iter(lambda: body.read(CHUNK), b""):
                    sha.update(chunk)
                    f.write(chunk)
            return headers.get("x-amz-checksum-sha256"), sha.digest()

        try:
            stored, digest = self.send(lambda: self.signed("GET", key, headers={"x-amz-checksum-mode": "ENABLED"}), read)
        except Refused:
            if os.path.exists(part):
                os.unlink(part)
            raise
        if stored is not None and base64.b64decode(stored) != digest:
            os.unlink(part)
            raise Refused(70, f"{key}: what was read is not what was put")
        os.replace(part, out)

    def read(self, key, etag, offset, length, out):
        """A range answer carries no checksum of the whole object, so what it holds rests on the
        object being written once, and on <etag> being the ETag head gave beside the SHA-256 the
        caller proved: If-Match refuses the range (412) of any other object at <key>."""
        part = out + ".part"
        last = offset + length - 1

        def ranged(headers, body):
            answered = headers.get("Content-Range") or ""
            if body.status != 206 or not answered.startswith(f"bytes {offset}-{last}/"):
                raise Refused(70, f"GET {key} bytes={offset}-{last}: answered {body.status} {answered!r}")
            got = 0
            with open(part, "wb") as f:
                for chunk in iter(lambda: body.read(CHUNK), b""):
                    got += len(chunk)
                    f.write(chunk)
            if got != length:
                raise Refused(70, f"GET {key} bytes={offset}-{last}: {got} bytes answered")

        try:
            self.send(lambda: self.signed("GET", key, headers={"range": f"bytes={offset}-{last}", "if-match": etag}), ranged)
        except Refused:
            if os.path.exists(part):
                os.unlink(part)
            raise
        os.replace(part, out)

    def head(self, key):
        headers = self.send(lambda: self.signed("HEAD", key, headers={"x-amz-checksum-mode": "ENABLED"}), lambda h, _: h)
        stored = headers.get("x-amz-checksum-sha256")
        return {
            "etag": headers["ETag"],
            "sha256": base64.b64decode(stored).hex() if stored else None,
            "size": int(headers["Content-Length"]),
            "last_modified": int(email.utils.parsedate_to_datetime(headers["Last-Modified"]).timestamp()),
            "date": int(email.utils.parsedate_to_datetime(headers["Date"]).timestamp()),
        }

    def list(self, prefix):
        """Every key under <prefix>. They are asked for URL-encoded, since XML 1.0 cannot carry
        every character a key may hold (S3's model, ListObjectsV2's EncodingType), and decoded as
        botocore 1.44.3 decodes them (handlers.py decode_list_object_v2, unquote_plus)."""
        keys, token = [], None
        while True:
            params = [("list-type", "2"), ("prefix", prefix), ("encoding-type", "url")] + ([("continuation-token", token)] if token else [])
            root = self.send(lambda: self.signed("GET", "", params=params), lambda _, body: ET.fromstring(body.read()))
            encoded = root.findtext(f"{S3_NS}EncodingType") == "url"
            for c in root.findall(f"{S3_NS}Contents"):
                key = c.findtext(f"{S3_NS}Key")
                keys.append(urllib.parse.unquote_plus(key) if encoded else key)
            if root.findtext(f"{S3_NS}IsTruncated") != "true":
                return keys
            token = root.findtext(f"{S3_NS}NextContinuationToken")

    def put(self, key, path, content_type, cache_control, condition=None):
        hex_digest, b64_digest = file_digests(path)
        size = os.path.getsize(path)
        headers = {
            "content-type": content_type,
            "cache-control": cache_control,
            "content-length": str(size),
            "x-amz-checksum-sha256": b64_digest,
        }
        if condition:
            headers.update(condition)

        def make():
            return self.signed("PUT", key, headers=headers, payload=hex_digest, body=open(path, "rb"))

        return self.send(make, lambda h, _: h["ETag"])

    def delete(self, key, etag):
        self.send(lambda: self.signed("DELETE", key, headers={"if-match": etag}), lambda h, _: None)


class Unredirected(urllib.request.HTTPRedirectHandler):
    """A redirect is refused, never followed: its target was not what the request was signed for."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def opener():
    return urllib.request.build_opener(Unredirected())


def described(e, body=b""):
    try:
        root = ET.fromstring(body)
        code = root.findtext("Code") or root.findtext(f".//{STS_NS}Code")
        message = root.findtext("Message") or root.findtext(f".//{STS_NS}Message")
    except ET.ParseError:
        code, message = None, None
    return f"{e.code} {code or e.reason}: {message or ''} ({e.url})"


def assume(base, role_arn, session, token, timeout=TIMEOUT, sleep=time.sleep):
    """STS AssumeRoleWithWebIdentity, which is unsigned (its model's smithy.api#auth is empty), over
    the awsQuery protocol: a form POST answered in XML; again, as a store request is, on throttling,
    a server error or a dropped or stalled connection."""
    form = urllib.parse.urlencode({
        "Action": "AssumeRoleWithWebIdentity",
        "Version": "2011-06-15",
        "RoleArn": role_arn,
        "RoleSessionName": session,
        "WebIdentityToken": token,
        "DurationSeconds": "3600",
    }).encode()
    request = urllib.request.Request(base.rstrip("/") + "/", data=form, method="POST",
                                     headers={"content-type": "application/x-www-form-urlencoded; charset=utf-8"})
    for attempt in range(ATTEMPTS):
        try:
            with opener().open(request, timeout=timeout) as response:
                root = ET.fromstring(response.read())
            break
        except urllib.error.HTTPError as e:
            answer = e.read()
            if e.code in RETRIED and attempt + 1 < ATTEMPTS:
                sleep(2 ** attempt)
                continue
            raise Refused(70, described(e, answer)) from e
        except (urllib.error.URLError, http.client.HTTPException, OSError) as e:
            if attempt + 1 < ATTEMPTS:
                sleep(2 ** attempt)
                continue
            raise Refused(70, f"POST {base}: {getattr(e, 'reason', e)}") from e
    found = root.find(f"{STS_NS}AssumeRoleWithWebIdentityResult/{STS_NS}Credentials")
    if found is None:
        raise Refused(70, "STS answered without credentials")
    return {name: found.findtext(f"{STS_NS}{name}") for name in ("AccessKeyId", "SecretAccessKey", "SessionToken", "Expiration")}


def environment(name):
    value = os.environ.get(name, "")
    if not value:
        raise Refused(64, f"{name} is not set")
    return value


def bucket():
    region = environment("STORE_REGION")
    name = environment("STORE_BUCKET")
    with open(environment("AWS_CREDENTIALS")) as f:
        credentials = json.load(f)
    return Bucket(f"https://{name}.s3.{region}.amazonaws.com", region, environment("STORE_OWNER"), credentials)


def checked(key):
    if not KEY.match(key) or any(part in (".", "..") for part in key.split("/")):
        raise Refused(64, f"not a key the store holds: {key!r}")
    return key


def printed(key):
    """A key as `list` prints it: unchanged where its every character is one KEY allows, which
    quote leaves as it is, and otherwise percent-encoded, `%` being no character of KEY."""
    return urllib.parse.quote(key, safe="/+")


def whole(text, least):
    if not re.fullmatch(r"[0-9]{1,15}", text) or int(text) < least:
        raise Refused(64, f"not a whole number from {least}: {text!r}")
    return int(text)


def main(argv):
    usage = Refused(64, __doc__.split("\n\n")[1])
    if not argv:
        raise usage
    op, args = argv[0], argv[1:]
    if op == "get" and len(args) == 2:
        bucket().get(checked(args[0]), args[1])
    elif op == "read" and len(args) == 5 and args[1]:
        bucket().read(checked(args[0]), args[1], whole(args[2], 0), whole(args[3], 1), args[4])
    elif op == "head" and len(args) == 1:
        print(json.dumps(bucket().head(checked(args[0]))))
    elif op == "list" and len(args) == 1:
        for key in bucket().list(args[0]):
            print(printed(key))
    elif op == "put" and len(args) in (4, 5, 6):
        condition = None
        if args[4:] == ["--create"]:
            condition = {"if-none-match": "*"}
        elif len(args) == 6 and args[4] == "--replace":
            condition = {"if-match": args[5]}
        elif len(args) != 4:
            raise usage
        print(bucket().put(checked(args[0]), args[1], args[2], args[3], condition))
    elif op == "delete" and len(args) == 3 and args[1] == "--if-match":
        bucket().delete(checked(args[0]), args[2])
    elif op == "assume" and len(args) == 4:
        role_arn, session, token_file, out = args
        with open(token_file) as f:
            token = f.read().strip()
        credentials = assume(f"https://sts.{environment('STORE_REGION')}.amazonaws.com", role_arn, session, token)
        fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(credentials, f)
    else:
        raise usage


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Refused as e:
        print(f"store.py: {e}", file=sys.stderr)
        sys.exit(e.code)
