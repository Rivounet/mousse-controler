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
from mousse_controler.command_client import invoke as invoke_live  # noqa: E402
from mousse_controler.controller import MouseController, PositionSnapshot, PositionStore  # noqa: E402
from mousse_controler.transport import SimulatedHidTransport  # noqa: E402

TERMINAL = {"EXECUTED", "CONFIRMED", "FAILED", "UNKNOWN", "CANCELLED"}


def _try_live(config: Path, command: str, arguments: dict[str, Any] | None = None) -> dict[str, Any] | None:
    try:
        return invoke_live(config, command, arguments or {})
    except Exception:
        return None


def execute_live(config: Path, payload: dict[str, Any], timeout: float = 8.0) -> dict[str, Any]:
    started = time.monotonic()
    before = _try_live(config, "position_status")
    response = invoke_live(config, str(payload["command"]), dict(payload.get("arguments") or {}))
    action = response.get("action")
    if action is not None:
        action_id = str(action["action_id"])
        deadline = time.monotonic() + timeout
        while action["state"] not in TERMINAL:
            if time.monotonic() >= deadline:
                raise TimeoutError("real action did not become terminal")
            time.sleep(0.05)
            action = invoke_live(config, "action_status", {"action_id": action_id})["action"]
    transport = invoke_live(config, "transport_status")["status"]
    after = _try_live(config, "position_status")
    metrics = _try_live(config, "position_metrics")
    successful = action is None or action["state"] in {"EXECUTED", "CONFIRMED"}
    subscribed = str(transport.get("subscribed", "false")).lower() == "true"
    advertising = str(transport.get("advertising", "false")).lower() == "true"
    return {
        "mode": "real-bluetooth",
        "request": payload,
        "gateway_response": response,
        "action": action,
        "action_events": [],
        "transport_events": [],
        "hid_reports": [],
        "bluetooth": {
            "mode": "native-hogp",
            "radio_emission": True,
            "prepared": str(transport.get("prepared", "false")).lower() == "true",
            "advertising": advertising,
            "advertisement_status": transport.get("advertisement_status"),
            "subscribed": subscribed,
            "services": [
                {"uuid": "1812", "name": "Human Interface Device"},
                {"uuid": "180F", "name": "Battery Service"},
            ],
            "input_report": {"uuid": "2A4D", "length": 6, "notifications": None},
        },
        "position": {
            "before": before.get("position") if before else None,
            "after": after.get("position") if after else None,
            "metrics": metrics.get("metrics") if metrics else None,
        },
        "final_state": {
            "buttons_mask": int(str(transport.get("buttons", "0")), 0),
            "position": after.get("position") if after else None,
            "controller_stopped": False,
        },
        "duration_ms": round((time.monotonic() - started) * 1000, 3),
        "verdict": "PASS" if successful and subscribed and advertising else "FAIL",
        "error": None if successful else (action.get("error") or "real action failed"),
        "reservations": ["Émission Bluetooth HOGP réelle; confirmation PositionAgent selon le contrat de l'action."],
    }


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
        bluetooth = {
            "mode": "simulated-hogp",
            "radio_emission": False,
            "prepared": transport.started,
            "advertising": transport.started,
            "subscribed": transport.started,
            "services": [
                {"uuid": "1812", "name": "Human Interface Device"},
                {"uuid": "180F", "name": "Battery Service"},
            ],
            "input_report": {"uuid": "2A4D", "length": 6, "notifications": len(hid_reports)},
            "notifications": [
                {"sequence": index + 1, "characteristic_uuid": "2A4D", **report}
                for index, report in enumerate(hid_reports)
            ],
        }
        successful = action is None or action["state"] in {"EXECUTED", "CONFIRMED"}
        return {
            "mode": "simulation-only",
            "request": payload,
            "gateway_response": response,
            "action": action,
            "action_events": events,
            "transport_events": [list(event) for event in transport.events],
            "hid_reports": hid_reports,
            "bluetooth": bluetooth,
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
        if self.path not in {"/api/simulate", "/api/execute"}:
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0 or length > 65_536:
                raise ValueError("invalid body length")
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            live_config = getattr(self.server, "live_config", None)
            result = execute_live(live_config, payload) if live_config else execute_simulation(payload)
            self._json(HTTPStatus.OK, result)
        except (CommandError, RuntimeError, ValueError, KeyError, TypeError, json.JSONDecodeError, TimeoutError) as exc:
            self._json(HTTPStatus.BAD_REQUEST, {"verdict": "FAIL", "error": str(exc)})

    def do_GET(self) -> None:  # noqa: N802
        if self.path != "/api/status":
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        live_config = getattr(self.server, "live_config", None)
        if live_config is None:
            self._json(HTTPStatus.OK, {"mode": "simulation-only", "ready": True})
            return
        transport = _try_live(live_config, "transport_status")
        position = _try_live(live_config, "position_status")
        self._json(HTTPStatus.OK, {
            "mode": "real-bluetooth",
            "ready": transport is not None and position is not None,
            "transport": transport.get("status") if transport else None,
            "position": position.get("position") if position else None,
        })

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
    parser.add_argument("--live-config", type=Path)
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), SimulationHandler)
    server.live_config = args.live_config
    server.daemon_threads = True
    mode = "real-bluetooth" if args.live_config else "simulation-only"
    print(json.dumps({"event": "ready", "url": f"http://127.0.0.1:{args.port}", "mode": mode}), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
