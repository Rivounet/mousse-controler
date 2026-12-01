import hashlib
import hmac
from http.client import HTTPConnection
import json
import threading
import time
import unittest
import uuid

from mousse_controler.controller import MouseController, PositionStore
from mousse_controler.position_server import (
    BoundedThreadingHTTPServer,
    PositionReceiver,
    handler_factory,
)
from mousse_controler.remote_input import (
    COMMAND_SCHEMA,
    LEASE_SCHEMA,
    RESULT_SCHEMA,
    SAFETY_EVENT_SCHEMA,
    RemoteInputBroker,
    RemoteInputTransport,
    canonical_command,
    canonical_lease,
)
from mousse_controler.security import HmacVerifier, sign
from mousse_controler.transport import TransportError, TransportTimeoutError
from tests.support.waiting import wait_until


class RemoteInputBrokerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.secret = b"r" * 32
        self.instance_id = str(uuid.uuid4())
        self.broker = RemoteInputBroker(
            "target-agent", self.secret, command_timeout=0.5,
            command_ttl_ms=500, agent_max_age=1.0,
        )
        self.broker.start()
        self.broker.observe_agent("target-agent", 7, self.instance_id, 0)

    def run_command(self, kind: str, **values: int):
        outcome: list[object] = []

        def invoke() -> None:
            try:
                outcome.append(self.broker.execute(kind, **values))
            except BaseException as exc:  # pragma: no cover - asserted by caller
                outcome.append(exc)

        worker = threading.Thread(target=invoke)
        worker.start()
        command = wait_until(
            lambda: self.broker.next_command("target-agent"),
            timeout=0.5,
            description="remote input command delivery",
        )
        return worker, outcome, command

    @staticmethod
    def result(command: dict, status: str = "EXECUTED",
               error_code: str | None = None) -> dict:
        return {
            "schema": RESULT_SCHEMA,
            "command_id": command["command_id"],
            "epoch": command["epoch"],
            "sequence": command["sequence"],
            "agent_instance_id": command["agent_instance_id"],
            "session_id": command["session_id"],
            "status": status,
            "error_code": error_code,
            "executed_at_ms": int(time.time() * 1000),
            "buttons_mask": command["buttons"],
        }

    def test_command_is_signed_and_acknowledged(self) -> None:
        worker, outcome, command = self.run_command("move", dx=3, dy=-4)
        self.assertEqual(COMMAND_SCHEMA, command["schema"])
        expected = hmac.new(
            self.secret, canonical_command(command), hashlib.sha256,
        ).hexdigest()
        self.assertEqual(expected, command["signature"])
        self.assertTrue(self.broker.accept_result(
            "target-agent", self.result(command),
        ))
        worker.join(1)
        self.assertFalse(worker.is_alive())
        self.assertEqual("EXECUTED", outcome[0]["status"])
        self.assertEqual("False", self.broker.status()["pending"])

    def test_same_pending_command_is_redelivered_without_new_identity(self) -> None:
        worker, outcome, command = self.run_command("scroll", wheel=1)
        duplicate = self.broker.next_command("target-agent")
        self.assertEqual(command, duplicate)
        self.broker.accept_result("target-agent", self.result(command))
        worker.join(1)
        self.assertEqual("EXECUTED", outcome[0]["status"])

    def test_confirmed_held_buttons_receive_signed_poll_leases(self) -> None:
        worker, _, command = self.run_command("buttons", buttons=1)
        self.broker.accept_result("target-agent", self.result(command))
        worker.join(1)
        lease = self.broker.next_lease("target-agent")
        self.assertIsNotNone(lease)
        assert lease is not None
        self.assertEqual(LEASE_SCHEMA, lease["schema"])
        self.assertEqual(1, lease["buttons_mask"])
        expected = hmac.new(
            self.secret, canonical_lease(lease), hashlib.sha256,
        ).hexdigest()
        self.assertEqual(expected, lease["signature"])

    def test_target_safety_release_faults_lane_until_explicit_release(self) -> None:
        worker, _, command = self.run_command("buttons", buttons=1)
        self.broker.accept_result("target-agent", self.result(command))
        worker.join(1)
        event = {
            "schema": SAFETY_EVENT_SCHEMA,
            "event_id": str(uuid.uuid4()),
            "epoch": command["epoch"],
            "agent_instance_id": command["agent_instance_id"],
            "session_id": command["session_id"],
            "reason": "LEASE_EXPIRED",
            "released_at_ms": int(time.time() * 1000),
            "previous_buttons_mask": 1,
        }
        self.assertTrue(self.broker.accept_safety_event("target-agent", event))
        self.assertTrue(self.broker.has_safety_fault())
        self.assertIsNone(self.broker.next_lease("target-agent"))
        self.assertTrue(self.broker.accept_safety_event("target-agent", event))

    def test_wrong_agent_cannot_observe_or_acknowledge(self) -> None:
        worker, outcome, command = self.run_command("buttons", buttons=1)
        self.assertIsNone(self.broker.next_command("other-agent"))
        self.assertFalse(self.broker.accept_result(
            "other-agent", self.result(command),
        ))
        self.assertTrue(worker.is_alive())
        self.broker.accept_result("target-agent", self.result(command))
        worker.join(1)

    def test_rejected_result_fails_without_retry(self) -> None:
        worker, outcome, command = self.run_command("move", dx=1, dy=0)
        self.broker.accept_result(
            "target-agent", self.result(command, "REJECTED", "COMMAND_EXPIRED"),
        )
        worker.join(1)
        self.assertIsInstance(outcome[0], TransportError)
        self.assertIn("COMMAND_EXPIRED", str(outcome[0]))
        self.assertIsNone(self.broker.next_command("target-agent"))

    def test_timeout_is_unknown_and_never_redelivered(self) -> None:
        broker = RemoteInputBroker(
            "target-agent", self.secret, command_timeout=0.03,
            command_ttl_ms=100, agent_max_age=1.0,
        )
        broker.start()
        broker.observe_agent("target-agent", 7, str(uuid.uuid4()), 0)
        with self.assertRaisesRegex(TransportTimeoutError, "outcome is unknown"):
            broker.execute("move", dx=1)
        self.assertIsNone(broker.next_command("target-agent"))
        self.assertEqual("UNKNOWN", broker.status()["last_outcome"])

    def test_stop_interrupts_waiting_command(self) -> None:
        worker, outcome, _ = self.run_command("move", dx=1)
        self.broker.stop()
        worker.join(1)
        self.assertIsInstance(outcome[0], TransportError)
        self.assertIn("outcome is unknown", str(outcome[0]))
        self.assertEqual("UNKNOWN", self.broker.status()["last_outcome"])

    def test_restart_requires_a_fresh_agent_observation(self) -> None:
        self.broker.stop()
        self.broker.start()
        with self.assertRaisesRegex(TransportError, "unavailable"):
            self.broker.execute("move", dx=1)

    def test_boolean_command_fields_are_rejected(self) -> None:
        with self.assertRaisesRegex(ValueError, "must be an integer"):
            self.broker.execute("move", dx=True)

    def test_command_shape_is_rejected_before_delivery(self) -> None:
        with self.assertRaisesRegex(ValueError, "do not match"):
            self.broker.execute("release", dx=1)

    def test_stale_agent_and_busy_lane_fail_closed(self) -> None:
        clock = [0.0]
        broker = RemoteInputBroker(
            "target-agent", self.secret, agent_max_age=0.01,
            monotonic=lambda: clock[0],
        )
        broker.start()
        broker.observe_agent("target-agent", 1, str(uuid.uuid4()), 0)
        clock[0] = 0.02
        with self.assertRaisesRegex(TransportError, "unavailable"):
            broker.execute("move", dx=1)

        worker, outcome, command = self.run_command("move", dx=1)
        with self.assertRaisesRegex(TransportError, "busy"):
            self.broker.execute("move", dx=2)
        self.broker.accept_result("target-agent", self.result(command))
        worker.join(1)
        self.assertEqual("EXECUTED", outcome[0]["status"])

    def test_identity_change_cancels_pending_as_unknown(self) -> None:
        worker, outcome, _ = self.run_command("move", dx=1)
        self.broker.observe_agent("target-agent", 8, str(uuid.uuid4()), 0)
        worker.join(1)
        self.assertFalse(worker.is_alive())
        self.assertIsInstance(outcome[0], TransportError)
        self.assertIn("identity changed", str(outcome[0]))
        self.assertEqual("UNKNOWN", self.broker.status()["last_outcome"])

    def test_executed_result_must_confirm_expected_button_mask(self) -> None:
        worker, _, command = self.run_command("buttons", buttons=1)
        result = self.result(command)
        result["buttons_mask"] = 0
        with self.assertRaisesRegex(ValueError, "button mask"):
            self.broker.accept_result("target-agent", result)
        self.broker.stop()
        worker.join(1)

    def test_result_shape_is_strict(self) -> None:
        worker, _, command = self.run_command("release")
        malformed = self.result(command)
        malformed["unexpected"] = True
        with self.assertRaisesRegex(ValueError, "shape"):
            self.broker.accept_result("target-agent", malformed)
        self.broker.stop()
        worker.join(1)


class RemoteInputTransportTests(unittest.TestCase):
    def test_validates_controller_bounds_before_delivery(self) -> None:
        broker = RemoteInputBroker("target-agent", b"s" * 32)
        transport = RemoteInputTransport(broker)
        transport.start()
        with self.assertRaises(ValueError):
            transport.move(32768, 0)
        with self.assertRaises(ValueError):
            transport.buttons(32)
        with self.assertRaises(ValueError):
            transport.scroll(128)
        transport.stop()

    def test_release_is_noop_after_stop(self) -> None:
        broker = RemoteInputBroker("target-agent", b"s" * 32)
        transport = RemoteInputTransport(broker)
        transport.release_all()

    def test_unknown_outcome_quarantines_commands_until_release(self) -> None:
        instance = str(uuid.uuid4())
        broker = RemoteInputBroker(
            "target-agent", b"s" * 32, command_timeout=0.02,
            command_ttl_ms=100, agent_max_age=1.0,
        )
        transport = RemoteInputTransport(broker)
        transport.start()
        broker.observe_agent("target-agent", 7, instance, 0)
        with self.assertRaises(TransportTimeoutError):
            transport.move(1, 0)
        with self.assertRaisesRegex(TransportError, "explicit release"):
            transport.scroll(1)

        outcome: list[object] = []

        def release() -> None:
            try:
                transport.release_all()
                outcome.append("released")
            except BaseException as exc:  # pragma: no cover - asserted below
                outcome.append(exc)

        worker = threading.Thread(target=release)
        worker.start()
        command = wait_until(
            lambda: broker.next_command("target-agent"),
            description="quarantine release",
        )
        self.assertEqual("release", command["kind"])
        broker.accept_result("target-agent", {
            "schema": RESULT_SCHEMA,
            "command_id": command["command_id"],
            "epoch": command["epoch"],
            "sequence": command["sequence"],
            "agent_instance_id": command["agent_instance_id"],
            "session_id": command["session_id"],
            "status": "EXECUTED",
            "error_code": None,
            "executed_at_ms": int(time.time() * 1000),
            "buttons_mask": 0,
        })
        worker.join(1)
        self.assertEqual(["released"], outcome)
        transport.stop()

    def test_startup_handshake_releases_target_state_from_prior_backend(self) -> None:
        instance = str(uuid.uuid4())
        broker = RemoteInputBroker(
            "target-agent", b"s" * 32, command_timeout=0.5,
            command_ttl_ms=500, agent_max_age=1.0,
        )
        transport = RemoteInputTransport(broker)
        transport.start()
        broker.observe_agent("target-agent", 7, instance, 1)
        self.assertTrue(broker.wait_for_agent(0.1))
        self.assertTrue(broker.has_safety_fault())
        with self.assertRaisesRegex(TransportError, "explicit release"):
            transport.move(1, 0)

        outcome: list[object] = []

        def release() -> None:
            try:
                transport.release_all()
                outcome.append("released")
            except BaseException as exc:  # pragma: no cover - asserted below
                outcome.append(exc)

        worker = threading.Thread(target=release)
        worker.start()
        command = wait_until(
            lambda: broker.next_command("target-agent"),
            description="startup release command",
        )
        self.assertEqual("release", command["kind"])
        broker.accept_result("target-agent", {
            "schema": RESULT_SCHEMA,
            "command_id": command["command_id"],
            "epoch": command["epoch"],
            "sequence": command["sequence"],
            "agent_instance_id": command["agent_instance_id"],
            "session_id": command["session_id"],
            "status": "EXECUTED",
            "error_code": None,
            "executed_at_ms": int(time.time() * 1000),
            "buttons_mask": 0,
        })
        worker.join(1)
        self.assertEqual(["released"], outcome)
        self.assertFalse(broker.has_safety_fault())
        transport.stop()

    def test_identity_change_while_button_was_held_faults_the_lane(self) -> None:
        first = str(uuid.uuid4())
        second = str(uuid.uuid4())
        broker = RemoteInputBroker(
            "target-agent", b"s" * 32, command_timeout=0.5,
            command_ttl_ms=500, agent_max_age=1.0,
        )
        broker.start()
        broker.observe_agent("target-agent", 7, first, 0)
        outcome: list[object] = []

        worker = threading.Thread(
            target=lambda: outcome.append(broker.execute("buttons", buttons=1)),
        )
        worker.start()
        command = wait_until(
            lambda: broker.next_command("target-agent"),
            description="held-button identity-change command",
        )
        broker.accept_result("target-agent", {
            "schema": RESULT_SCHEMA,
            "command_id": command["command_id"],
            "epoch": command["epoch"],
            "sequence": command["sequence"],
            "agent_instance_id": command["agent_instance_id"],
            "session_id": command["session_id"],
            "status": "EXECUTED",
            "error_code": None,
            "executed_at_ms": int(time.time() * 1000),
            "buttons_mask": 1,
        })
        worker.join(1)
        self.assertEqual("EXECUTED", outcome[0]["status"])

        broker.observe_agent("target-agent", 7, second, 0)
        self.assertTrue(broker.has_safety_fault())
        broker.stop()

    def test_emergency_stop_preempts_wait_and_delivers_priority_release(self) -> None:
        secret = b"s" * 32
        instance = str(uuid.uuid4())
        broker = RemoteInputBroker(
            "target-agent", secret, command_timeout=0.5,
            command_ttl_ms=500, agent_max_age=1.0,
        )
        controller = MouseController(RemoteInputTransport(broker), PositionStore())
        controller.start()
        broker.observe_agent("target-agent", 7, instance, 0)
        button_outcome: list[object] = []
        stop_outcome: list[object] = []

        def press() -> None:
            try:
                controller.set_buttons(1)
                button_outcome.append("executed")
            except BaseException as exc:  # pragma: no cover - asserted below
                button_outcome.append(exc)

        def stop() -> None:
            try:
                controller.emergency_stop()
                stop_outcome.append("stopped")
            except BaseException as exc:  # pragma: no cover - asserted below
                stop_outcome.append(exc)

        button_worker = threading.Thread(target=press)
        button_worker.start()
        press_command = wait_until(
            lambda: broker.next_command("target-agent"),
            description="pending button press",
        )
        self.assertEqual("buttons", press_command["kind"])

        stop_worker = threading.Thread(target=stop)
        stop_worker.start()

        def pending_release():
            command = broker.next_command("target-agent")
            return command if command is not None and command["kind"] == "release" else None

        release_command = wait_until(
            pending_release,
            description="priority safety release",
        )
        broker.accept_result("target-agent", {
            "schema": RESULT_SCHEMA,
            "command_id": release_command["command_id"],
            "epoch": release_command["epoch"],
            "sequence": release_command["sequence"],
            "agent_instance_id": release_command["agent_instance_id"],
            "session_id": release_command["session_id"],
            "status": "EXECUTED",
            "error_code": None,
            "executed_at_ms": int(time.time() * 1000),
            "buttons_mask": 0,
        })
        button_worker.join(1)
        stop_worker.join(1)
        self.assertFalse(button_worker.is_alive())
        self.assertFalse(stop_worker.is_alive())
        self.assertIsInstance(button_outcome[0], TransportError)
        self.assertEqual(stop_outcome, ["stopped"])


class PositionReceiverRemoteInputTests(unittest.TestCase):
    def setUp(self) -> None:
        self.secret = b"authenticated-position-agent-secret"
        self.instance_id = str(uuid.uuid4())
        self.broker = RemoteInputBroker(
            "target-agent", self.secret, command_timeout=0.5,
            command_ttl_ms=500, agent_max_age=1.0,
        )
        self.broker.start()
        self.receiver = PositionReceiver(
            PositionStore(), HmacVerifier({"target-agent": self.secret}),
            remote_input_broker=self.broker,
        )

    def post(self, sequence: int, payload: dict) -> int:
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        now = int(time.time() * 1000)
        headers = {
            "X-Agent-Key": "target-agent",
            "X-Timestamp": str(now),
            "X-Sequence": str(sequence),
            "X-Signature": sign(
                self.secret, "POST", "/v1/position", now, sequence, body,
            ),
        }
        return self.receiver.accept(headers, body)

    def payload(self, **extra: object) -> dict:
        value = {
            "x": 1,
            "y": 2,
            "session_id": 7,
            "session_active": True,
            "agent_instance_id": self.instance_id,
            "input_state": {
                "schema": "mousse-remote-input-runtime-state-v1",
                "agent_instance_id": self.instance_id,
                "session_id": 7,
                "buttons_mask": 0,
                "phase": "IDLE",
                "safety_quarantined": False,
            },
            "topology_generation": "topology-a",
            "observed_at_unix_ms": int(time.time() * 1000),
            "displays": [{"x": 0, "y": 0, "width": 1920, "height": 1080}],
        }
        value.update(extra)
        return value

    def test_only_a_fully_accepted_position_marks_agent_available(self) -> None:
        malformed = self.payload()
        del malformed["displays"]
        with self.assertRaisesRegex(ValueError, "topology"):
            self.post(1, malformed)
        with self.assertRaisesRegex(TransportError, "unavailable"):
            self.broker.execute("move", dx=1)

        self.assertEqual(2, self.post(2, self.payload()))
        self.assertEqual("True", self.broker.status()["connected"])

    def test_authenticated_position_result_acknowledges_command(self) -> None:
        self.post(1, self.payload())
        outcome: list[object] = []

        def invoke() -> None:
            try:
                outcome.append(self.broker.execute("move", dx=4, dy=-3))
            except BaseException as exc:  # pragma: no cover - asserted below
                outcome.append(exc)

        worker = threading.Thread(target=invoke)
        worker.start()
        command = wait_until(
            lambda: self.receiver.next_input_command("target-agent"),
            timeout=0.5,
            description="receiver input command",
        )
        result = {
            "schema": RESULT_SCHEMA,
            "command_id": command["command_id"],
            "epoch": command["epoch"],
            "sequence": command["sequence"],
            "agent_instance_id": command["agent_instance_id"],
            "session_id": command["session_id"],
            "status": "EXECUTED",
            "error_code": None,
            "executed_at_ms": int(time.time() * 1000),
            "buttons_mask": 0,
        }
        self.post(2, self.payload(input_result=result))
        worker.join(1)
        self.assertFalse(worker.is_alive())
        self.assertEqual("EXECUTED", outcome[0]["status"])

    def test_authenticated_safety_release_event_faults_the_lane(self) -> None:
        self.post(1, self.payload())
        outcome: list[object] = []

        def press() -> None:
            try:
                outcome.append(self.broker.execute("buttons", buttons=1))
            except BaseException as exc:  # pragma: no cover - asserted below
                outcome.append(exc)

        worker = threading.Thread(target=press)
        worker.start()
        command = wait_until(
            lambda: self.receiver.next_input_command("target-agent"),
            description="button command for safety event",
        )
        result = {
            "schema": RESULT_SCHEMA,
            "command_id": command["command_id"],
            "epoch": command["epoch"],
            "sequence": command["sequence"],
            "agent_instance_id": command["agent_instance_id"],
            "session_id": command["session_id"],
            "status": "EXECUTED",
            "error_code": None,
            "executed_at_ms": int(time.time() * 1000),
            "buttons_mask": 1,
        }
        held_state = {
            "schema": "mousse-remote-input-runtime-state-v1",
            "agent_instance_id": self.instance_id,
            "session_id": 7,
            "buttons_mask": 1,
            "phase": "FINAL",
            "safety_quarantined": False,
        }
        self.post(2, self.payload(input_state=held_state, input_result=result))
        worker.join(1)
        self.assertEqual("EXECUTED", outcome[0]["status"])

        released_state = dict(held_state, buttons_mask=0)
        event = {
            "schema": SAFETY_EVENT_SCHEMA,
            "event_id": str(uuid.uuid4()),
            "epoch": command["epoch"],
            "agent_instance_id": self.instance_id,
            "session_id": 7,
            "reason": "LEASE_EXPIRED",
            "released_at_ms": int(time.time() * 1000),
            "previous_buttons_mask": 1,
        }
        self.post(3, self.payload(
            input_state=released_state,
            input_safety_event=event,
        ))
        self.assertTrue(self.broker.has_safety_fault())

    def test_release_result_reconciles_safety_event_in_same_post(self) -> None:
        self.post(1, self.payload())
        press_outcome: list[object] = []
        press_worker = threading.Thread(
            target=lambda: press_outcome.append(
                self.broker.execute("buttons", buttons=1)
            ),
        )
        press_worker.start()
        press = wait_until(
            lambda: self.receiver.next_input_command("target-agent"),
            description="press before combined safety envelope",
        )
        held_state = dict(
            self.payload()["input_state"], buttons_mask=1, phase="FINAL",
        )
        self.post(2, self.payload(input_state=held_state, input_result={
            "schema": RESULT_SCHEMA,
            "command_id": press["command_id"],
            "epoch": press["epoch"],
            "sequence": press["sequence"],
            "agent_instance_id": press["agent_instance_id"],
            "session_id": press["session_id"],
            "status": "EXECUTED",
            "error_code": None,
            "executed_at_ms": int(time.time() * 1000),
            "buttons_mask": 1,
        }))
        press_worker.join(1)
        self.assertEqual("EXECUTED", press_outcome[0]["status"])

        release_outcome: list[object] = []
        release_worker = threading.Thread(
            target=lambda: release_outcome.append(
                self.broker.execute("release", buttons=0)
            ),
        )
        release_worker.start()
        release = wait_until(
            lambda: self.receiver.next_input_command("target-agent"),
            description="release in combined safety envelope",
        )
        event = {
            "schema": SAFETY_EVENT_SCHEMA,
            "event_id": str(uuid.uuid4()),
            "epoch": release["epoch"],
            "agent_instance_id": self.instance_id,
            "session_id": 7,
            "reason": "LEASE_EXPIRED",
            "released_at_ms": int(time.time() * 1000),
            "previous_buttons_mask": 1,
        }
        released_state = dict(
            held_state, buttons_mask=0, safety_quarantined=False,
        )
        self.post(3, self.payload(
            input_state=released_state,
            input_safety_event=event,
            input_result={
                "schema": RESULT_SCHEMA,
                "command_id": release["command_id"],
                "epoch": release["epoch"],
                "sequence": release["sequence"],
                "agent_instance_id": release["agent_instance_id"],
                "session_id": release["session_id"],
                "status": "EXECUTED",
                "error_code": None,
                "executed_at_ms": int(time.time() * 1000),
                "buttons_mask": 0,
            },
        ))
        release_worker.join(1)
        self.assertEqual("EXECUTED", release_outcome[0]["status"])
        self.assertFalse(self.broker.has_safety_fault())


class RemoteInputResponsePriorityTests(unittest.TestCase):
    def test_input_command_preempts_capture_delivery(self) -> None:
        class Receiver:
            capture_reads = 0

            @staticmethod
            def accept(headers, body, path="/v1/position"):
                del headers, body, path
                return 1

            @staticmethod
            def next_input_command(key_id):
                del key_id
                return {"kind": "release"}

            @staticmethod
            def next_input_lease(key_id):
                del key_id
                return None

            def next_capture_request(self):
                self.capture_reads += 1
                return {"capture_id": "must-not-be-delivered"}

        receiver = Receiver()
        server = BoundedThreadingHTTPServer(
            ("127.0.0.1", 0), handler_factory(receiver),
        )
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        connection = HTTPConnection("127.0.0.1", server.server_address[1], timeout=1)
        try:
            connection.request(
                "POST", "/v1/position", body=b"{}",
                headers={"Content-Type": "application/json", "X-Agent-Key": "agent"},
            )
            response = connection.getresponse()
            payload = json.loads(response.read().decode("utf-8"))
            self.assertEqual(202, response.status)
            self.assertEqual({"kind": "release"}, payload["input_command"])
            self.assertIsNone(payload["capture_request"])
            self.assertEqual(0, receiver.capture_reads)
        finally:
            connection.close()
            server.shutdown()
            server.server_close()
            worker.join(1)

    def test_held_button_lease_preempts_capture_delivery(self) -> None:
        class Receiver:
            capture_reads = 0

            @staticmethod
            def accept(headers, body, path="/v1/position"):
                del headers, body, path
                return 1

            @staticmethod
            def next_input_command(key_id):
                del key_id
                return None

            @staticmethod
            def next_input_lease(key_id):
                del key_id
                return {"schema": LEASE_SCHEMA, "buttons_mask": 1}

            def next_capture_request(self):
                self.capture_reads += 1
                return {"capture_id": "must-not-be-delivered"}

        receiver = Receiver()
        server = BoundedThreadingHTTPServer(
            ("127.0.0.1", 0), handler_factory(receiver),
        )
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        connection = HTTPConnection("127.0.0.1", server.server_address[1], timeout=1)
        try:
            connection.request(
                "POST", "/v1/position", body=b"{}",
                headers={"Content-Type": "application/json", "X-Agent-Key": "agent"},
            )
            response = connection.getresponse()
            payload = json.loads(response.read().decode("utf-8"))
            self.assertEqual(202, response.status)
            self.assertEqual(1, payload["input_lease"]["buttons_mask"])
            self.assertIsNone(payload["capture_request"])
            self.assertEqual(0, receiver.capture_reads)
        finally:
            connection.close()
            server.shutdown()
            server.server_close()
            worker.join(1)


if __name__ == "__main__":
    unittest.main()
