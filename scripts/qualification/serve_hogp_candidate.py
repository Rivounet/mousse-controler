"""Serve one qualified HOGP candidate over a short-lived LAN endpoint."""

from __future__ import annotations

import argparse
import hashlib
import hmac
import ipaddress
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import secrets
import sys
import time


MAX_ARTIFACT_BYTES = 64 * 1024 * 1024
TOKEN_BYTES = 32


class CandidateServer(HTTPServer):
    def __init__(self, address, data: bytes, sha256: str, token: str):
        super().__init__(address, CandidateHandler)
        self.candidate_data = data
        self.candidate_sha256 = sha256
        self.expected_authorization = f"Bearer {token}".encode("ascii")
        self.download_completed = False


class CandidateHandler(BaseHTTPRequestHandler):
    server: CandidateServer

    def log_message(self, _format: str, *_args: object) -> None:
        return

    def _send_empty(self, status: int) -> None:
        self.send_response(status)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler contract
        if self.path != "/candidate":
            self._send_empty(404)
            return
        supplied = self.headers.get("Authorization", "").encode(
            "ascii", errors="ignore"
        )
        if not hmac.compare_digest(supplied, self.server.expected_authorization):
            self._send_empty(401)
            return
        if self.server.download_completed:
            self._send_empty(410)
            return

        data = self.server.candidate_data
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-SHA256", self.server.candidate_sha256)
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()
        self.server.download_completed = True

    def do_HEAD(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler contract
        self._send_empty(405)

    def do_POST(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler contract
        self._send_empty(405)


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest().upper()


def _read_candidate(path: Path, expected_sha256: str) -> tuple[bytes, str]:
    if path.is_symlink() or not path.is_file():
        raise ValueError("candidate must be a regular non-symlink file")
    size = path.stat().st_size
    if size < 1 or size > MAX_ARTIFACT_BYTES:
        raise ValueError("candidate size is outside the allowed bounds")
    data = path.read_bytes()
    digest = _sha256(data)
    if not hmac.compare_digest(digest, expected_sha256):
        raise ValueError("candidate SHA-256 does not match the expected value")
    return data, digest


def _read_token(path: Path) -> str:
    if path.is_symlink() or not path.is_file():
        raise ValueError("token file must be a regular non-symlink file")
    token = path.read_text(encoding="ascii").strip()
    if len(token) != TOKEN_BYTES * 2:
        raise ValueError("token must contain exactly 64 hexadecimal characters")
    if len(bytes.fromhex(token)) != TOKEN_BYTES:
        raise ValueError("token must decode to exactly 32 bytes")
    return token


def _parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--expected-sha256", required=True)
    parser.add_argument("--token-file", type=Path, required=True)
    parser.add_argument("--bind", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--timeout-seconds", type=int, default=600)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(sys.argv[1:] if argv is None else argv)
    expected_sha256 = args.expected_sha256.replace(":", "").upper()
    if len(expected_sha256) != 64:
        raise ValueError("expected SHA-256 must contain 64 hexadecimal characters")
    bytes.fromhex(expected_sha256)
    bind_address = ipaddress.ip_address(args.bind)
    if (bind_address.version != 4 or bind_address.is_unspecified or
            bind_address.is_multicast or not
            (bind_address.is_private or bind_address.is_loopback)):
        raise ValueError("bind must be one explicit private or loopback IPv4 address")
    if not 0 <= args.port <= 65535:
        raise ValueError("port is outside the valid range")
    if not 1 <= args.timeout_seconds <= 900:
        raise ValueError("timeout must be between 1 and 900 seconds")

    data, digest = _read_candidate(args.candidate.absolute(), expected_sha256)
    token = _read_token(args.token_file.absolute())
    server = CandidateServer((str(bind_address), args.port), data, digest, token)
    server.timeout = 0.25
    expires_at = time.time() + args.timeout_seconds
    print(
        json.dumps(
            {
                "status": "READY",
                "url": f"http://{bind_address}:{server.server_port}/candidate",
                "sha256": digest,
                "size": len(data),
                "timeout_seconds": args.timeout_seconds,
            },
            separators=(",", ":"),
        ),
        flush=True,
    )
    try:
        while not server.download_completed and time.time() < expires_at:
            server.handle_request()
    finally:
        server.server_close()
    print(
        json.dumps(
            {
                "status": "SERVED" if server.download_completed else "TIMEOUT",
                "sha256": digest,
            },
            separators=(",", ":"),
        ),
        flush=True,
    )
    return 0 if server.download_completed else 2


if __name__ == "__main__":
    raise SystemExit(main())
