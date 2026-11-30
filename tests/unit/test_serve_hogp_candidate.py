import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request


ROOT = Path(__file__).resolve().parents[2]
SERVER = ROOT / "scripts" / "qualification" / "serve_hogp_candidate.py"


class ServeHogpCandidateTests(unittest.TestCase):
    def test_serves_exact_candidate_once_with_bearer_token(self) -> None:
        data = b"qualified-hogp-candidate"
        digest = hashlib.sha256(data).hexdigest()
        token = "ab" * 32
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            candidate = root / "candidate.exe"
            token_file = root / "token.txt"
            candidate.write_bytes(data)
            token_file.write_text(token, encoding="ascii")
            process = subprocess.Popen(
                [
                    sys.executable,
                    "-B",
                    str(SERVER),
                    "--candidate",
                    str(candidate),
                    "--expected-sha256",
                    digest,
                    "--token-file",
                    str(token_file),
                    "--bind",
                    "127.0.0.1",
                    "--port",
                    "0",
                    "--timeout-seconds",
                    "10",
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                ready = process.stdout.readline()
                self.assertIn('"status":"READY"', ready)
                url = ready.split('"url":"', 1)[1].split('"', 1)[0]

                with self.assertRaises(urllib.error.HTTPError) as unauthorized:
                    urllib.request.urlopen(url, timeout=2)
                self.assertEqual(unauthorized.exception.code, 401)

                request = urllib.request.Request(
                    url, headers={"Authorization": f"Bearer {token}"}
                )
                with urllib.request.urlopen(request, timeout=2) as response:
                    self.assertEqual(response.read(), data)
                    self.assertEqual(
                        response.headers["X-Content-SHA256"], digest.upper()
                    )
                self.assertEqual(process.wait(timeout=3), 0)
                remaining_stdout, _ = process.communicate(timeout=3)
                self.assertIn('"status":"SERVED"', remaining_stdout)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=3)
                if process.stdout is not None:
                    process.stdout.close()
                if process.stderr is not None:
                    process.stderr.close()

    def test_refuses_hash_mismatch_before_listening(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            candidate = root / "candidate.exe"
            token_file = root / "token.txt"
            candidate.write_bytes(b"candidate")
            token_file.write_text("ab" * 32, encoding="ascii")
            result = subprocess.run(
                [
                    sys.executable,
                    "-B",
                    str(SERVER),
                    "--candidate",
                    str(candidate),
                    "--expected-sha256",
                    "00" * 32,
                    "--token-file",
                    str(token_file),
                    "--bind",
                    "127.0.0.1",
                    "--port",
                    "0",
                    "--timeout-seconds",
                    "1",
                ],
                capture_output=True,
                text=True,
                timeout=3,
                check=False,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn('"status":"READY"', result.stdout)


if __name__ == "__main__":
    unittest.main()
