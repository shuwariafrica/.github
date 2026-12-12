"""store.py's own cases: its Signature Version 4 against AWS's test suite (aws4/, Apache 2.0, AWS's
NOTICE beside it), and every command against a local HTTP stand-in for S3 and STS that records each
request, signs it again from what arrived, and answers as the case sets.
Usage: python3 -I store_test.py <store.py> [-v]"""

import base64
import hashlib
import http.server
import importlib.util
import json
import os
import pathlib
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse

HERE = pathlib.Path(__file__).resolve().parent
# The action's directory is the repository's: no bytecode is left beside store.py.
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("store", sys.argv.pop(1))
store = importlib.util.module_from_spec(spec)
spec.loader.exec_module(store)

SECRET = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
# How long a stalled answer holds back, ten times the timeout the stalling cases give store.py; the
# case ends the stall at its close.
STALL = 5
CREDENTIALS = {"AccessKeyId": "AKIDEXAMPLE", "SecretAccessKey": SECRET, "SessionToken": "session-token"}


class Vectors(unittest.TestCase):
    def test_signature_version_4_matches_the_aws4_test_suite(self):
        vectors = sorted(p for p in (HERE / "aws4").iterdir() if p.is_dir())
        self.assertGreater(len(vectors), 0)
        for vector in vectors:
            with self.subTest(vector.name):
                raw = (vector / f"{vector.name}.req").read_text().replace("\r", "")
                head, _, body = raw.partition("\n\n")
                lines = head.split("\n")
                method, target, _ = lines[0].split(" ")
                path, _, query = target.partition("?")
                headers = {}
                for line in lines[1:]:
                    name, _, value = line.partition(":")
                    headers[name.lower()] = value.strip()
                creq = (vector / f"{vector.name}.creq").read_text().replace("\r", "")
                for line in creq.split("\n"):
                    if line.startswith("x-amz-security-token:"):
                        headers["x-amz-security-token"] = line.partition(":")[2]
                payload = hashlib.sha256(body.encode()).hexdigest()
                canonical = store.canonical_query(urllib.parse.parse_qsl(query, keep_blank_values=True))
                got = store.authorization(method, path, canonical, headers, payload, "AKIDEXAMPLE", SECRET,
                                          headers["x-amz-date"], "us-east-1", "service")
                self.assertEqual(got, (vector / f"{vector.name}.authz").read_text().strip())


class Recorder(http.server.BaseHTTPRequestHandler):
    """Answers each request with the next of the server's `answers`, and records it. An answer may
    stall: before its status line, or after the first half of its body, until STALL passes or the case
    ends."""

    def handle_one(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        self.server.requests.append({"method": self.command, "path": self.path, "headers": dict(self.headers), "body": body})
        status, headers, answer, stall = self.server.answers.pop(0)
        try:
            if stall == "before":
                self.server.release.wait(STALL)
            self.send_response_only(status)
            for name, value in headers.items():
                self.send_header(name, value)
            self.send_header("Content-Length", str(len(answer)))
            self.end_headers()
            if self.command != "HEAD":
                half = len(answer) // 2
                self.wfile.write(answer[:half])
                if stall == "body":
                    self.wfile.flush()
                    self.server.release.wait(STALL)
                self.wfile.write(answer[half:])
        except (BrokenPipeError, ConnectionResetError):
            pass  # the client gave up on a stalled answer, as it should

    do_GET = do_PUT = do_DELETE = do_HEAD = do_POST = handle_one

    def log_message(self, *args):
        pass


class Against(unittest.TestCase):
    def setUp(self):
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Recorder)
        self.server.requests, self.server.answers = [], []
        self.server.release = threading.Event()
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.server.server_port}"
        self.slept = []
        self.bucket = store.Bucket(self.base, "us-east-2", "503561451143", CREDENTIALS, sleep=self.slept.append)
        self.work = tempfile.TemporaryDirectory()
        self.file = os.path.join(self.work.name, "file")
        pathlib.Path(self.file).write_bytes(b"a release\n")

    def tearDown(self):
        self.server.release.set()
        self.server.shutdown()
        self.server.server_close()
        self.work.cleanup()

    def answer(self, status, headers=None, body=b"", stall=None):
        self.server.answers.append((status, headers or {}, body, stall))

    def resigned(self, request):
        """The Authorization header S3 would compute from the request as it arrived."""
        headers = {k.lower(): v for k, v in request["headers"].items()}
        signed = headers["authorization"].split("SignedHeaders=")[1].split(",")[0].split(";")
        path, _, query = request["path"].partition("?")
        canonical = store.canonical_query(urllib.parse.parse_qsl(query, keep_blank_values=True))
        return store.authorization(request["method"], path, canonical, {n: headers[n] for n in signed},
                                   headers["x-amz-content-sha256"], "AKIDEXAMPLE", SECRET, headers["x-amz-date"], "us-east-2", "s3")

    def test_a_create_puts_only_where_no_object_is_and_signs_what_it_sends(self):
        self.answer(200, {"ETag": '"e1"'})
        etag = self.bucket.put("azkaban/1.2.3/SHA256SUMS", self.file, "text/plain", "public, max-age=60", {"if-none-match": "*"})
        self.assertEqual(etag, '"e1"')
        (r,) = self.server.requests
        h = {k.lower(): v for k, v in r["headers"].items()}
        digest = hashlib.sha256(b"a release\n")
        self.assertEqual((r["method"], r["path"], r["body"]), ("PUT", "/azkaban/1.2.3/SHA256SUMS", b"a release\n"))
        self.assertEqual(h["if-none-match"], "*")
        self.assertEqual(h["x-amz-content-sha256"], digest.hexdigest())
        self.assertEqual(h["x-amz-checksum-sha256"], base64.b64encode(digest.digest()).decode())
        self.assertEqual((h["content-type"], h["cache-control"]), ("text/plain", "public, max-age=60"))
        self.assertEqual((h["x-amz-expected-bucket-owner"], h["x-amz-security-token"]), ("503561451143", "session-token"))
        signed = h["authorization"].split("SignedHeaders=")[1].split(",")[0].split(";")
        for name in ("host", "if-none-match", "x-amz-checksum-sha256", "x-amz-content-sha256", "x-amz-date",
                     "x-amz-expected-bucket-owner", "x-amz-security-token", "content-type", "cache-control"):
            self.assertIn(name, signed)
        self.assertEqual(h["authorization"], self.resigned(r))

    def test_a_key_is_sent_encoded_and_signed_as_sent(self):
        self.answer(200, {"ETag": '"e1"'})
        self.bucket.put("apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.3.0~alpha.1+b2_amd64.deb", self.file, "a", "b")
        (r,) = self.server.requests
        self.assertEqual(r["path"], "/apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.3.0~alpha.1%2Bb2_amd64.deb")
        self.assertEqual({k.lower(): v for k, v in r["headers"].items()}["authorization"], self.resigned(r))

    def test_a_replace_names_the_etag_it_replaces(self):
        self.answer(200, {"ETag": '"e2"'})
        self.bucket.put("locks/publish", self.file, "application/json", "no-store", {"if-match": '"e1"'})
        self.assertEqual({k.lower(): v for k, v in self.server.requests[0]["headers"].items()}["if-match"], '"e1"')

    def test_a_failed_condition_is_three_and_a_missing_key_four(self):
        self.answer(412, body=b"<Error><Code>PreconditionFailed</Code><Message>At least one</Message></Error>")
        with self.assertRaises(store.Refused) as raised:
            self.bucket.put("k", self.file, "a", "b", {"if-none-match": "*"})
        self.assertEqual(raised.exception.code, 3)
        self.assertIn("PreconditionFailed", str(raised.exception))
        self.answer(404)
        with self.assertRaises(store.Refused) as raised:
            self.bucket.head("k")
        self.assertEqual(raised.exception.code, 4)

    def test_a_conflicting_write_is_sent_again_and_is_five_once_it_keeps_conflicting(self):
        self.answer(409)
        self.answer(200, {"ETag": '"e1"'})
        self.assertEqual(self.bucket.put("k", self.file, "a", "b", {"if-none-match": "*"}), '"e1"')
        self.assertEqual(len(self.server.requests), 2)
        self.assertEqual(self.server.requests[1]["body"], b"a release\n")
        for _ in range(store.ATTEMPTS):
            self.answer(409)
        with self.assertRaises(store.Refused) as raised:
            self.bucket.put("k", self.file, "a", "b", {"if-none-match": "*"})
        self.assertEqual(raised.exception.code, 5)

    def test_throttling_is_retried_with_a_growing_wait(self):
        self.answer(503)
        self.answer(503)
        self.answer(200, {"ETag": '"e1"'})
        self.bucket.put("k", self.file, "a", "b")
        self.assertEqual(self.slept, [1, 2])

    def test_any_other_refusal_is_seventy(self):
        self.answer(403, body=b"<Error><Code>AccessDenied</Code><Message>no</Message></Error>")
        with self.assertRaises(store.Refused) as raised:
            self.bucket.put("k", self.file, "a", "b")
        self.assertEqual(raised.exception.code, 70)
        self.assertIn("AccessDenied", str(raised.exception))

    def test_a_redirect_is_refused_not_followed(self):
        # To this server again, which would answer a followed redirect.
        self.answer(307, {"Location": f"{self.base}/elsewhere"})
        self.answer(200, {"ETag": '"e1"', "Last-Modified": "Mon, 16 Nov 2026 08:00:00 GMT", "Date": "Mon, 16 Nov 2026 08:00:00 GMT"})
        with self.assertRaises(store.Refused) as raised:
            self.bucket.head("k")
        self.assertEqual(raised.exception.code, 70)
        self.assertEqual(len(self.server.requests), 1)

    def test_head_gives_the_stored_digest_and_s3s_own_times(self):
        digest = hashlib.sha256(b"a release\n").digest()
        self.answer(200, {"ETag": '"e1"', "x-amz-checksum-sha256": base64.b64encode(digest).decode(),
                          "Last-Modified": "Mon, 16 Nov 2026 08:00:00 GMT", "Date": "Mon, 16 Nov 2026 08:31:00 GMT"})
        self.assertEqual(self.bucket.head("k"), {"etag": '"e1"', "sha256": digest.hex(), "size": 0, "last_modified": 1794816000, "date": 1794817860})
        self.assertEqual({k.lower(): v for k, v in self.server.requests[0]["headers"].items()}["x-amz-checksum-mode"], "ENABLED")

    def test_get_refuses_bytes_that_are_not_what_was_put(self):
        out = os.path.join(self.work.name, "out")
        good = base64.b64encode(hashlib.sha256(b"a release\n").digest()).decode()
        self.answer(200, {"x-amz-checksum-sha256": good}, b"a release\n")
        self.bucket.get("k", out)
        self.assertEqual(pathlib.Path(out).read_bytes(), b"a release\n")
        self.answer(200, {"x-amz-checksum-sha256": good}, b"another\n")
        refused = os.path.join(self.work.name, "refused")
        with self.assertRaises(store.Refused) as raised:
            self.bucket.get("k", refused)
        self.assertEqual(raised.exception.code, 70)
        self.assertFalse(os.path.exists(refused) or os.path.exists(refused + ".part"))

    def test_an_answer_that_stalls_is_one_more_failed_attempt(self):
        bucket = store.Bucket(self.base, "us-east-2", "503561451143", CREDENTIALS, sleep=self.slept.append, timeout=0.5)
        times = {"ETag": '"e1"', "Last-Modified": "Mon, 16 Nov 2026 08:00:00 GMT", "Date": "Mon, 16 Nov 2026 08:00:00 GMT"}
        self.answer(200, dict(times, ETag='"stalled"'), stall="before")
        self.answer(200, times)
        started = time.monotonic()
        self.assertEqual(bucket.head("k")["etag"], '"e1"')
        self.assertLess(time.monotonic() - started, STALL / 2)
        self.assertEqual((len(self.server.requests), self.slept), (2, [1]))

    def test_a_body_that_stalls_is_read_again_whole(self):
        bucket = store.Bucket(self.base, "us-east-2", "503561451143", CREDENTIALS, sleep=self.slept.append, timeout=0.5)
        out = os.path.join(self.work.name, "out")
        good = base64.b64encode(hashlib.sha256(b"a release\n").digest()).decode()
        self.answer(200, {"x-amz-checksum-sha256": good}, b"a release\n", stall="body")
        self.answer(200, {"x-amz-checksum-sha256": good}, b"a release\n")
        started = time.monotonic()
        bucket.get("k", out)
        self.assertLess(time.monotonic() - started, STALL / 2)
        self.assertEqual(pathlib.Path(out).read_bytes(), b"a release\n")
        self.assertFalse(os.path.exists(out + ".part"))
        self.assertEqual(len(self.server.requests), 2)

    def test_list_reads_every_page(self):
        page = '<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">{}<IsTruncated>{}</IsTruncated>{}</ListBucketResult>'
        self.answer(200, body=page.format("<Contents><Key>apt/a</Key></Contents><Contents><Key>apt/b</Key></Contents>", "true",
                                          "<NextContinuationToken>t/2+</NextContinuationToken>").encode())
        self.answer(200, body=page.format("<Contents><Key>apt/c</Key></Contents>", "false", "").encode())
        self.assertEqual(self.bucket.list("apt/"), ["apt/a", "apt/b", "apt/c"])
        first, second = (urllib.parse.parse_qs(urllib.parse.urlsplit(r["path"]).query) for r in self.server.requests)
        self.assertEqual(first, {"list-type": ["2"], "prefix": ["apt/"], "encoding-type": ["url"]})
        self.assertEqual(second, {"list-type": ["2"], "prefix": ["apt/"], "encoding-type": ["url"], "continuation-token": ["t/2+"]})
        for r in self.server.requests:
            self.assertEqual({k.lower(): v for k, v in r["headers"].items()}["authorization"], self.resigned(r))

    def test_list_decodes_the_keys_it_asks_for_encoded(self):
        # A key holding a newline and one holding a space and a plus, as S3 encodes them for
        # encoding-type=url.
        self.answer(200, body=('<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><EncodingType>url</EncodingType>'
                               "<Contents><Key>apt/a%0Ab.deb</Key></Contents><Contents><Key>apt/c+d%2Be.deb</Key></Contents>"
                               "<IsTruncated>false</IsTruncated></ListBucketResult>").encode())
        self.assertEqual(self.bucket.list("apt/"), ["apt/a\nb.deb", "apt/c d+e.deb"])

    def test_read_takes_its_range_of_the_object_head_gave(self):
        out = os.path.join(self.work.name, "out")
        self.answer(206, {"Content-Range": "bytes 8-11/40"}, b"2.0\n")
        self.bucket.read("apt/x.deb", '"e1"', 8, 4, out)
        self.assertEqual(pathlib.Path(out).read_bytes(), b"2.0\n")
        (r,) = self.server.requests
        h = {k.lower(): v for k, v in r["headers"].items()}
        self.assertEqual((r["method"], h["range"], h["if-match"]), ("GET", "bytes=8-11", '"e1"'))
        signed = h["authorization"].split("SignedHeaders=")[1].split(",")[0].split(";")
        self.assertIn("if-match", signed)
        self.assertIn("range", signed)
        self.assertEqual(h["authorization"], self.resigned(r))

    def test_a_range_answered_otherwise_or_of_another_object_is_refused(self):
        for status, headers, body in ((200, {}, b"2.0\n"), (206, {"Content-Range": "bytes 0-3/40"}, b"!<ar")):
            out = os.path.join(self.work.name, f"out-{status}")
            self.answer(status, headers, body)
            with self.subTest(status=status):
                with self.assertRaises(store.Refused) as raised:
                    self.bucket.read("apt/x.deb", '"e1"', 8, 4, out)
                self.assertEqual(raised.exception.code, 70)
                self.assertFalse(os.path.exists(out) or os.path.exists(out + ".part"))
        self.answer(412)
        with self.assertRaises(store.Refused) as raised:
            self.bucket.read("apt/x.deb", '"e1"', 8, 4, os.path.join(self.work.name, "out-412"))
        self.assertEqual(raised.exception.code, 3)

    def test_delete_names_the_etag_it_removes(self):
        self.answer(204)
        self.bucket.delete("locks/publish", '"e1"')
        r = self.server.requests[0]
        self.assertEqual((r["method"], {k.lower(): v for k, v in r["headers"].items()}["if-match"]), ("DELETE", '"e1"'))
        self.answer(412)
        with self.assertRaises(store.Refused) as raised:
            self.bucket.delete("locks/publish", '"e1"')
        self.assertEqual(raised.exception.code, 3)

    def test_assume_sends_the_token_in_the_form_and_reads_the_session(self):
        self.answer(200, body=b'<AssumeRoleWithWebIdentityResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/">'
                    b"<AssumeRoleWithWebIdentityResult><Credentials><AccessKeyId>ASIA1</AccessKeyId>"
                    b"<SecretAccessKey>s3cret</SecretAccessKey><SessionToken>t0ken</SessionToken>"
                    b"<Expiration>2026-11-16T09:00:00Z</Expiration></Credentials></AssumeRoleWithWebIdentityResult>"
                    b"</AssumeRoleWithWebIdentityResponse>")
        got = store.assume(self.base, "arn:aws:iam::503561451143:role/r", "downloads-1-1", "oidc.jwt")
        self.assertEqual(got, {"AccessKeyId": "ASIA1", "SecretAccessKey": "s3cret", "SessionToken": "t0ken", "Expiration": "2026-11-16T09:00:00Z"})
        (r,) = self.server.requests
        self.assertEqual((r["method"], r["path"]), ("POST", "/"))
        self.assertNotIn("oidc.jwt", r["path"])
        self.assertEqual(urllib.parse.parse_qs(r["body"].decode()), {
            "Action": ["AssumeRoleWithWebIdentity"], "Version": ["2011-06-15"], "RoleArn": ["arn:aws:iam::503561451143:role/r"],
            "RoleSessionName": ["downloads-1-1"], "WebIdentityToken": ["oidc.jwt"], "DurationSeconds": ["3600"]})

    def test_assume_sends_again_after_a_stalled_answer(self):
        credentials = (b'<AssumeRoleWithWebIdentityResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/">'
                       b"<AssumeRoleWithWebIdentityResult><Credentials><AccessKeyId>ASIA1</AccessKeyId>"
                       b"<SecretAccessKey>s3cret</SecretAccessKey><SessionToken>t0ken</SessionToken>"
                       b"<Expiration>2026-11-16T09:00:00Z</Expiration></Credentials></AssumeRoleWithWebIdentityResult>"
                       b"</AssumeRoleWithWebIdentityResponse>")
        self.answer(200, body=credentials, stall="before")
        self.answer(200, body=credentials)
        started = time.monotonic()
        got = store.assume(self.base, "arn:aws:iam::503561451143:role/r", "s", "t", timeout=0.5, sleep=self.slept.append)
        self.assertLess(time.monotonic() - started, STALL / 2)
        self.assertEqual((got["SessionToken"], len(self.server.requests), self.slept), ("t0ken", 2, [1]))

    def test_assume_refused_names_stss_code(self):
        self.answer(403, body=b'<ErrorResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/"><Error><Type>Sender</Type>'
                    b"<Code>AccessDenied</Code><Message>Not authorized</Message></Error></ErrorResponse>")
        with self.assertRaises(store.Refused) as raised:
            store.assume(self.base, "arn:aws:iam::503561451143:role/r", "s", "t")
        self.assertEqual(raised.exception.code, 70)
        self.assertIn("AccessDenied", str(raised.exception))


class Keys(unittest.TestCase):
    def test_only_a_plain_key_is_taken(self):
        for key in ("apt/ubuntu/dists/resolute/InRelease", "azkaban/0.1.0-alpha.6/azkaban-app_0.1.0~alpha.6_amd64.deb", "index.html"):
            self.assertEqual(store.checked(key), key)
        for key in ("", "/a", "a/", "a//b", "a/../b", "../a", "a/./b", "a b", "a?b", "a%2Fb"):
            with self.subTest(key=key), self.assertRaises(store.Refused) as raised:
                store.checked(key)
            self.assertEqual(raised.exception.code, 64)

    def test_list_prints_a_key_the_store_reads_as_it_is_and_any_other_on_one_line(self):
        for key in ("apt/ubuntu/pool/resolute/azkaban/azkaban-app_1.3.0~alpha.1+b2_amd64.deb", "index.html"):
            self.assertEqual(store.printed(key), key)
        self.assertEqual(store.printed("apt/a\nb.deb"), "apt/a%0Ab.deb")
        self.assertEqual(store.printed("apt/a b%.deb"), "apt/a%20b%25.deb")


if __name__ == "__main__":
    unittest.main()
