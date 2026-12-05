from __future__ import annotations

import time
import unittest

from scripts.qualification.e2e_simulation_server import execute_simulation


def envelope(command: str, command_id: str, arguments: dict) -> dict:
    return {
        "command": command,
        "command_id": command_id,
        "issued_at_ms": int(time.time() * 1000),
        "ttl_ms": 5000,
        "arguments": arguments,
    }


class E2ESimulationServerTests(unittest.TestCase):
    def test_confirmed_move_traverses_gateway_executor_controller_and_transport(self) -> None:
        result = execute_simulation(envelope("action_submit", "move-command", {
            "action_id": "move-action",
            "action": {"kind": "move_relative_confirmed", "dx": -10, "dy": 2,
                       "tolerance_px": 0, "max_step": 16, "max_iterations": 16,
                       "max_total_movement": 64, "timeout_seconds": 3},
        }))
        self.assertEqual(result["action"]["state"], "CONFIRMED")
        self.assertEqual(result["final_state"]["position"], {"x": -10, "y": 2})
        self.assertGreaterEqual(len(result["hid_reports"]), 1)
        self.assertTrue(all(report["length"] == 6 for report in result["hid_reports"]))
        self.assertEqual(result["bluetooth"]["mode"], "simulated-hogp")
        self.assertFalse(result["bluetooth"]["radio_emission"])
        self.assertEqual(result["bluetooth"]["input_report"]["uuid"], "2A4D")
        self.assertEqual(
            result["bluetooth"]["input_report"]["notifications"],
            len(result["hid_reports"]),
        )
        moves = [event for event in result["transport_events"] if event[0] == "move"]
        self.assertEqual(sum(event[1] for event in moves), -10)
        self.assertEqual(sum(event[2] for event in moves), 2)

    def test_stop_uses_real_gateway_response_and_observed_effects(self) -> None:
        result = execute_simulation(envelope("stop", "stop-command", {}))
        self.assertEqual(result["gateway_response"], {"accepted": True, "command": "stop"})
        self.assertIsNone(result["action"])
        self.assertTrue(result["final_state"]["controller_stopped"])
        self.assertEqual(result["final_state"]["buttons_mask"], 0)

    def test_press_release_scroll_and_sequence_use_real_action_executor(self) -> None:
        cases = {
            "press-release": {"kind": "sequence", "actions": [
                {"kind": "press", "button": "right"},
                {"kind": "release", "button": "right"},
            ]},
            "scroll": {"kind": "scroll", "delta": -300, "axis": "vertical"},
            "sequence": {"kind": "sequence", "actions": [
                {"kind": "move_relative", "dx": 8, "dy": 4},
                {"kind": "scroll", "delta": -2, "axis": "vertical"},
                {"kind": "press", "button": "left"},
                {"kind": "release", "button": "left"},
            ]},
        }
        for name, action in cases.items():
            with self.subTest(name=name):
                result = execute_simulation(envelope("action_submit", f"{name}-command", {
                    "action_id": f"{name}-action", "action": action,
                }))
                self.assertEqual(result["gateway_response"]["command"], "action_submit")
                self.assertEqual(result["action"]["state"], "EXECUTED")
                self.assertEqual(result["final_state"]["buttons_mask"], 0)
                self.assertGreaterEqual(len(result["hid_reports"]), 2)

    def test_incomplete_envelope_is_rejected_by_real_gateway(self) -> None:
        with self.assertRaisesRegex(ValueError, "expired or invalid"):
            execute_simulation({"command": "stop", "command_id": "bad", "arguments": {}})

    def test_terminal_action_failure_never_produces_pass(self) -> None:
        result = execute_simulation(envelope("action_submit", "horizontal-command", {
            "action_id": "horizontal-action",
            "action": {"kind": "scroll", "delta": 1, "axis": "horizontal"},
        }))
        self.assertEqual(result["action"]["state"], "FAILED")
        self.assertEqual(result["verdict"], "FAIL")
        self.assertTrue(result["error"])


if __name__ == "__main__":
    unittest.main()
