"""Loopback-only E2E qualification harness using the real application stack."""

from __future__ import annotations

import argparse
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import sys
import time
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "src"
if str(SRC) not in sys.path:
    sys.path.insert(0, str(SRC))

from mousse_controler.actions import ActionExecutor, ActionRegistry  # noqa: E402
from mousse_controler.command_server import CommandError, CommandGateway  # noqa: E402
from mousse_controler.controller import MouseController, PositionSnapshot, PositionStore  # noqa: E402
from mousse_controler.transport import SimulatedHidTransport  # noqa: E402

TERMINAL = {"EXECUTED", "CONFIRMED", "FAILED", "UNKNOWN", "CANCELLED"}


class ReceiverStub:
    def topology(self):
        raise RuntimeError("trajectory sequences are unavailable in this harness")


class FeedbackTransport(SimulatedHidTransport):
    def __init__(self, positions: PositionStore) -> None:
        super().__init__()
        self.positions = positions
        self.x = 0
        self.y = 0
        self.sequence = 1
        self._publish()

    def _publish(self) -> None:
        self.positions.update(PositionSnapshot(
            self.x, self.y, self.sequence, 1, "simulation-only",
            int(time.time() * 1000), time.monotonic(),
        ))

    def move(self, dx: int, dy: int) -> None:
        super().move(dx, dy)
        self.x += dx
        self.y += dy
        self.sequence += 1
        self._publish()


def _hex_report(event: tuple[Any, ...]) -> dict[str, Any] | None:
    kind = event[0]
    if kind == "move":
        _, dx, dy, buttons = event
        wheel = 0
    elif kind == "buttons":
        _, buttons = event
        dx = dy = wheel = 0
    elif kind == "scroll":
        _, wheel, buttons = event
        dx = dy = 0
    elif kind == "release":
        buttons = dx = dy = wheel = 0
    else:
        return None
    x = dx if dx >= 0 else 0x10000 + dx
    y = dy if dy >= 0 else 0x10000 + dy
    raw = [buttons, x & 0xFF, (x >> 8) & 0xFF, y & 0xFF, (y >> 8) & 0xFF, wheel & 0xFF]
    return {"source_event": kind, "raw": raw, "bytes": " ".join(f"{item:02X}" for item in raw), "length": 6}


def execute_simulation(payload: dict[str, Any], timeout: float = 3.0) -> dict[str, Any]:
    positions = PositionStore()
    transport = FeedbackTransport(positions)
    controller = MouseController(transport, positions)
    controller.start()
    registry = ActionRegistry()
    executor = ActionExecutor(controller, registry)
    gateway = CommandGateway(b"simulation-only", controller, transport, ReceiverStub(), executor)
    started = time.monotonic()
    try:
        response = gateway.execute(payload)
        action = response.get("action")
        if action is not None:
            action_id = str(action["action_id"])
            deadline = time.monotonic() + timeout
            while True:
                action = registry.get(action_id)
                if action["state"] in TERMINAL:
                    break
                if time.monotonic() >= deadline:
                    raise TimeoutError("simulated action did not become terminal")
                time.sleep(0.002)
        events = registry.history(limit=500)
        hid_reports = [report for event in transport.events if (report := _hex_report(event))]
        successful = action is None or action["state"] in {"EXECUTED", "CONFIRMED"}
        return {
            "mode": "simulation-only",
            "request": payload,
            "gateway_response": response,
            "action": action,
            "action_events": events,
            "transport_events": [list(event) for event in transport.events],
            "hid_reports": hid_reports,
            "final_state": {
                "buttons_mask": transport.buttons_mask,
                "position": {"x": transport.x, "y": transport.y},
                "controller_stopped": controller.is_stopped(),
            },
            "duration_ms": round((time.monotonic() - started) * 1000, 3),
            "verdict": "PASS" if successful else "FAIL",
            "error": None if successful else (action.get("error") or "simulated action failed"),
            "reservations": ["Simulation logicielle locale; aucune preuve radio ou matérielle."],
        }
    finally:
        executor.close()


class SimulationHandler(BaseHTTPRequestHandler):
    server_version = "MousseSimulation/1"

    def do_POST(self) -> None:  # noqa: N802
        if self.path != "/api/simulate":
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0 or length > 65_536:
                raise ValueError("invalid body length")
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            result = execute_simulation(payload)
            self._json(HTTPStatus.OK, result)
        except (CommandError, RuntimeError, ValueError, KeyError, TypeError, json.JSONDecodeError, TimeoutError) as exc:
            self._json(HTTPStatus.BAD_REQUEST, {"verdict": "FAIL", "error": str(exc)})

    def _json(self, status: HTTPStatus, value: dict[str, Any]) -> None:
        body = json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object) -> None:
        return


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=4174)
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), SimulationHandler)
    server.daemon_threads = True
    print(json.dumps({"event": "ready", "url": f"http://127.0.0.1:{args.port}", "mode": "simulation-only"}), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
