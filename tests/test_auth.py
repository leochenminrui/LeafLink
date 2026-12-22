"""Run Git's HTTP credential challenge on loopback with a fictitious token."""

from base64 import b64encode
from http.server import BaseHTTPRequestHandler, HTTPServer
import os
from pathlib import Path
import tempfile
from threading import Thread
import unittest
from unittest.mock import patch

from leaflink import LinkError, Project


TOKEN = "DEMO_TEST_LEAFLINK_NOT_A_REAL_TOKEN"
EXPECTED = "Basic " + b64encode(("git:" + TOKEN).encode()).decode()
OID = b"a" * 40


def pkt(data):
    return b"%04x" % (len(data) + 4) + data


class GitChallenge(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path != "/example/info/refs?service=git-upload-pack":
            self.send_error(404)
            return
        auth = self.headers.get("Authorization")
        self.server.attempts.append(auth)
        if auth != EXPECTED:
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="LeafLink local test"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        # Git protocol v0 advertisement. No objects or further requests required.
        refs = (pkt(b"# service=git-upload-pack\n") + b"0000"
                + pkt(OID + b" HEAD\0symref=HEAD:refs/heads/main\n")
                + pkt(OID + b" refs/heads/main\n") + b"0000")
        self.send_response(200)
        self.send_header("Content-Type", "application/x-git-upload-pack-advertisement")
        self.send_header("Content-Length", str(len(refs)))
        self.end_headers()
        self.wfile.write(refs)


class AuthTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="LeafLink HTTP ")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        env = patch.dict(os.environ, {
            "HOME": str(self.home), "NO_PROXY": "*", "no_proxy": "*",
            "ALL_PROXY": "", "HTTPS_PROXY": "", "https_proxy": "",
        })
        env.start()
        self.addCleanup(env.stop)
        folder = self.home / "论文 文件夹"
        folder.mkdir()
        self.project = Project(folder, "0123456789abcdef01234567",
                               self.home / "Application Support", token=TOKEN)
        self.addCleanup(self.project.close)
        server = HTTPServer(("127.0.0.1", 0), GitChallenge)
        self.addCleanup(server.server_close)
        self.attempts = server.attempts = []
        self.url = f"http://git@127.0.0.1:{server.server_port}/example"
        worker = Thread(target=server.serve_forever, args=(0.02,), daemon=True)
        worker.start()
        self.addCleanup(worker.join)
        self.addCleanup(server.shutdown)

    def test_askpass_with_spaces_and_fresh_pipe(self):
        for _ in range(2):
            self.attempts.clear()
            refs = self.project._git("ls-remote", self.url, network=True)
            # Apple Git may try "git:" with an empty password before askpass.
            self.assertIn(None, self.attempts)
            self.assertEqual(self.attempts[-1], EXPECTED)
            self.assertIn(OID + b"\trefs/heads/main\n", refs)
        for path in self.home.rglob("*"):
            if path.is_file():
                self.assertNotIn(TOKEN.encode(), path.read_bytes(), str(path))

    def test_failure_is_redacted(self):
        self.project.token = TOKEN + "_INVALID"
        with self.assertRaises(LinkError) as error:
            self.project._git("ls-remote", self.url, network=True)
        self.assertNotIn(TOKEN, str(error.exception))
        wrong = "Basic " + b64encode(("git:" + self.project.token).encode()).decode()
        self.assertIn(wrong, self.attempts)


if __name__ == "__main__":
    unittest.main()
