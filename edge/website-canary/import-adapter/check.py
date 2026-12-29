"""Offline regression checks for the rehearsal's exact-path gzip decoder."""

import gzip
import hashlib
from io import BytesIO
from unittest import TestCase, main
from unittest.mock import Mock, patch

from normalize import LIMIT, PATH, WIRE_LIMIT, application, decode


class Decoder(TestCase):
    def test_limit(self):
        full = b"x" * LIMIT
        self.assertEqual(decode(full[:WIRE_LIMIT], "identity")[0], 200)
        self.assertEqual(decode(full[: WIRE_LIMIT + 1], "identity")[0], 413)
        self.assertEqual(decode(gzip.compress(full), "gzip"), (200, full))
        self.assertEqual(decode(gzip.compress(full + b"x"), "gzip")[0], 413)
        self.assertEqual(decode(full + b"x", "identity")[0], 413)

    def test_invalid(self):
        member = gzip.compress(b"{}")
        for data in [b"", b"bad", member[:-1], member + member, member + b"trailing"]:
            self.assertEqual(decode(data, "gzip"), (400, b""))
        self.assertEqual(decode(member, "br")[0], 415)

    @patch("normalize.http.client.HTTPConnection")
    def test_request(self, connection):
        wire = gzip.compress(b'{"items":[]}')
        env = dict(
            REQUEST_METHOD="POST",
            RAW_URI=PATH,
            CONTENT_TYPE="application/json",
            CONTENT_LENGTH=str(len(wire)),
            HTTP_CONTENT_ENCODING="gzip",
            HTTP_X_CANARY_WAF_PROBE="block",
            HTTP_AUTHORIZATION="synthetic",
            HTTP_HOST="ignored",
            HTTP_COOKIE="discard",
        )

        def call(**overrides):
            result = []
            application(
                {**env, "wsgi.input": BytesIO(wire), **overrides},
                lambda status, headers: result.append(int(status.split()[0])),
            )
            return result[0]

        self.assertEqual(call(RAW_URI=PATH + "?other"), 404)
        self.assertEqual(call(REQUEST_METHOD="GET"), 404)
        self.assertEqual(call(CONTENT_LENGTH=str(LIMIT + 1)), 413)
        self.assertEqual(call(HTTP_TRANSFER_ENCODING="chunked"), 400)
        self.assertEqual(call(CONTENT_TYPE="text/plain"), 415)
        self.assertEqual(call(CONTENT_LENGTH="1"), 400)
        connection.assert_not_called()
        response = connection.return_value.getresponse.return_value
        response.read.return_value = b""
        response.status = 403
        self.assertEqual(call(), 403)
        connection.assert_called_once_with("127.0.0.1", 8082, timeout=12)
        connection.return_value.request.assert_called_once_with(
            "POST",
            PATH,
            b'{"items":[]}',
            {
                "Host": "datatalks.club",
                "Content-Type": "application/json",
                "Authorization": "synthetic",
                "X-Canary-WAF-Probe": "block",
            },
        )
        connection.return_value.close.assert_called_once()

    @patch("normalize.http.client.HTTPConnection")
    def test_only_complete_inspection_can_release_original_bytes(self, connection):
        plain = b"x" * LIMIT
        wire = gzip.compress(plain, mtime=123)
        expected = hashlib.sha256(plain).hexdigest().encode()

        def dispatch(receipt, status=200):
            connection.reset_mock()
            inspect, cache = Mock(), Mock()
            connection.side_effect = [inspect, cache]
            inspect.getresponse.return_value.status = status
            if isinstance(receipt, Exception):
                inspect.getresponse.side_effect = receipt
            else:
                inspect.getresponse.return_value.read.return_value = receipt
            response = cache.getresponse.return_value
            response.status = 200
            response.read.return_value = b"done"
            response.getheaders.return_value = []
            result = []
            env = dict(
                REQUEST_METHOD="POST",
                RAW_URI=PATH,
                CONTENT_TYPE="application/json",
                CONTENT_LENGTH=str(len(wire)),
                HTTP_CONTENT_ENCODING="gzip",
            )
            application(
                {**env, "wsgi.input": BytesIO(wire)},
                lambda status, headers: result.append(int(status.split()[0])),
            )
            inspect.request.assert_called_once_with(
                "POST",
                PATH,
                plain,
                {"Host": "datatalks.club", "Content-Type": "application/json"},
            )
            inspect.close.assert_called_once()
            if result[0] != 200:
                cache.request.assert_not_called()
                self.assertEqual(connection.call_count, 1)
            else:
                self.assertEqual(connection.call_args.args, ("127.0.0.1", 8081))
                cache.request.assert_called_once_with(
                    "POST",
                    PATH,
                    wire,
                    {
                        "Host": "datatalks.club",
                        "Content-Type": "application/json",
                        "Content-Encoding": "gzip",
                    },
                )
                cache.close.assert_called_once()
            return result[0]

        for bad in (b"", expected[:-1], expected + b"x", b"0" * 64, TimeoutError()):
            self.assertEqual(dispatch(bad), 502)
        self.assertEqual(dispatch(expected, 503), 502)
        self.assertEqual(dispatch(expected, 403), 403)
        self.assertEqual(dispatch(expected), 200)


if __name__ == "__main__":
    main()
