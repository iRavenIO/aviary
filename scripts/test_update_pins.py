"""Tests of the questions of update-pins.py, against a server on this machine. Run: python3 -I scripts/test_update_pins.py"""
import http.client
import http.server
import importlib.util
import os
import threading
import unittest
import urllib.request
from unittest import mock

PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "update-pins.py")
spec = importlib.util.spec_from_file_location("update_pins", PATH)
pins = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pins)

API = "https://api.github.com/repos/a/b/releases/latest"


class PinServer(http.server.BaseHTTPRequestHandler):
    """Plays every host: `answers` says by address what comes back, and `asked` keeps what was sent."""

    def do_GET(self):
        address = self.headers["Host"] + self.path
        self.server.asked.append((self.headers["Host"], self.headers["Authorization"]))
        status, location = self.server.answers.get(address, (200, None))
        self.send_response(status)
        if location:
            self.send_header("Location", location)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    def log_message(self, *args):
        pass


class Questions(unittest.TestCase):
    def setUp(self):
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), PinServer)
        server.asked, server.answers = [], {}
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.server = server

        def connect(host, timeout):
            return http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=timeout)

        class Here(urllib.request.HTTPSHandler):
            def https_open(self, request):
                return self.do_open(connect, request)

        urllib.request.install_opener(urllib.request.build_opener(urllib.request.ProxyHandler({}), Here))
        self.addCleanup(urllib.request.install_opener, None)

    def token(self, value):
        patch = mock.patch.dict(os.environ, {} if value is None else {"GITHUB_TOKEN": value}, clear=True)
        patch.start()
        self.addCleanup(patch.stop)

    def test_the_token_goes_to_the_api_only(self):
        self.token("t0ken")
        for url in (API, "https://nodejs.org/dist/index.json", "https://github.com/a/b",
                    "https://api.github.com.example.org/x"):
            pins.get(url)
        pins.digest_of(API)
        self.assertEqual([sent for _, sent in self.server.asked], ["Bearer t0ken", None, None, None, None])

    def test_no_token_after_a_redirect(self):
        self.token("t0ken")
        self.server.answers["api.github.com/repos/a/b/releases/latest"] = (302, "https://other.example/x")
        pins.get_json(API)
        self.assertEqual(self.server.asked, [("api.github.com", "Bearer t0ken"), ("other.example", None)])

    def test_without_the_variable_no_token(self):
        self.token(None)
        pins.get(API)
        self.assertEqual(self.server.asked, [("api.github.com", None)])

    def test_a_refusal_is_one_sentence(self):
        self.token("t0ken")
        for status in (403, 429):
            self.server.answers["api.github.com/repos/a/b/releases/latest"] = (status, None)
            for ask in (pins.get, pins.digest_of):
                with self.assertRaises(SystemExit) as stop:
                    ask(API)
                said = str(stop.exception.code)
                self.assertIn(f"api.github.com refused the question ({status})", said)
                self.assertIn("AVIARY_OLD_PINS=1", said)
                self.assertNotIn("\n", said)
                self.assertNotIn("t0ken", said)

    def test_a_broken_token_is_not_printed(self):
        self.token("t0k\nen")
        with self.assertRaises(SystemExit) as stop:
            pins.get(API)
        self.assertNotIn("t0k", str(stop.exception.code))
        self.assertEqual(self.server.asked, [])


if __name__ == "__main__":
    unittest.main()
