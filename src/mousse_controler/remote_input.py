"""Authenticated, at-most-once remote input commands over target polling."""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
import hmac
import math
import threading
import time
import uuid
from typing import Any, Callable

from .transport import HidTransport, TransportError, TransportTimeoutError


COMMAND_SCHEMA = "mousse-remote-input-command-v1"
RESULT_SCHEMA = "mousse-remote-input-result-v1"
LEASE_SCHEMA = "mousse-remote-input-lease-v1"
SAFETY_EVENT_SCHEMA = "mousse-remote-input-safety-event-v1"
COMMAND_KINDS = frozenset(("move", "buttons", "scroll", "release"))
RESULT_STATUSES = frozenset(("EXECUTED", "REJECTED", "UNKNOWN"))


def canonical_command(command: dict[str, Any]) -> bytes:
    """Return the language-neutral bytes authenticated by the target agent."""
    return ("\n".join((
        COMMAND_SCHEMA,
        str(command["epoch"]),
        str(command["sequence"]),
        str(command["command_id"]),
        str(command["agent_instance_id"]),
        str(command["session_id"]),
        str(command["kind"]),
        str(command["issued_at_ms"]),
        str(command["expires_at_ms"]),
        str(command["ttl_ms"]),
        str(command["dx"]),
        str(command["dy"]),
        str(command["buttons"]),
        str(command["wheel"]),
    ))).encode("ascii")


def sign_command(secret: bytes | bytearray, command: dict[str, Any]) -> str:
    return hmac.new(secret, canonical_command(command), hashlib.sha256).hexdigest()


def canonical_lease(lease: dict[str, Any]) -> bytes:
    return ("\n".join((
        LEASE_SCHEMA,
        str(lease["epoch"]),
        str(lease["agent_instance_id"]),
        str(lease["session_id"]),
        str(lease["buttons_mask"]),
        str(lease["issued_at_ms"]),
        str(lease["valid_for_ms"]),
    ))).encode("ascii")


def sign_lease(secret: bytes | bytearray, lease: dict[str, Any]) -> str:
    return hmac.new(secret, canonical_lease(lease), hashlib.sha256).hexdigest()


@dataclass
class _PendingCommand:
    command: dict[str, Any]
    result: dict[str, Any] | None = None
    error: BaseException | None = None


class RemoteInputBroker:
    """Own one authenticated target command lane and correlate its result."""

    def __init__(
        self,
        agent_key_id: str,
        secret: bytes | bytearray,
        *,
        command_timeout: float = 3.0,
        command_ttl_ms: int = 2_000,
        agent_max_age: float = 2.0,
        lease_duration_ms: int = 750,
        wall_time_ms: Callable[[], int] | None = None,
        monotonic: Callable[[], float] = time.monotonic,
    ) -> None:
        if not agent_key_id or len(agent_key_id) > 128:
            raise ValueError("remote input agent key id is invalid")
        if not isinstance(secret, (bytes, bytearray)) or len(secret) < 16:
            raise ValueError("remote input secret must contain at least 16 bytes")
        if not math.isfinite(command_timeout) or not 0 < command_timeout <= 10:
            raise ValueError("remote input command timeout must be in (0, 10]")
        if isinstance(command_ttl_ms, bool) or not 100 <= command_ttl_ms <= 5_000:
            raise ValueError("remote input command TTL must be in [100, 5000]")
        if not math.isfinite(agent_max_age) or not 0 < agent_max_age <= 30:
            raise ValueError("remote input agent max age must be in (0, 30]")
        if isinstance(lease_duration_ms, bool) or not 250 <= lease_duration_ms <= 5_000:
            raise ValueError("remote input lease duration must be in [250, 5000]")
        self._agent_key_id = agent_key_id
        self._secret = secret
        self._command_timeout = float(command_timeout)
        self._command_ttl_ms = int(command_ttl_ms)
        self._agent_max_age = float(agent_max_age)
        self._lease_duration_ms = int(lease_duration_ms)
        self._wall_time_ms = wall_time_ms or (lambda: int(time.time() * 1000))
        self._monotonic = monotonic
        self._condition = threading.Condition()
        self._active = False
        self._epoch: str | None = None
        self._sequence = 0
        self._pending: _PendingCommand | None = None
        self._last_agent_seen: float | None = None
        self._last_session: int | None = None
        self._last_agent_instance: str | None = None
        self._last_outcome = "STOPPED"
        self._orphan_result_count = 0
        self._confirmed_buttons = 0
        self._safety_fault = False
        self._last_safety_event_id: str | None = None
        self._state_observed = False

    def start(self) -> None:
        with self._condition:
            if self._active:
                return
            self._active = True
            self._epoch = str(uuid.uuid4())
            self._sequence = 0
            self._pending = None
            self._last_agent_seen = None
            self._last_session = None
            self._last_agent_instance = None
            self._confirmed_buttons = 0
            self._safety_fault = False
            self._last_safety_event_id = None
            self._state_observed = False
            self._last_outcome = "READY"
            self._condition.notify_all()

    def stop(self) -> None:
        with self._condition:
            interrupted = self._pending is not None
            if self._pending is not None:
                self._pending.error = TransportError(
                    "remote input transport stopped before acknowledgement; "
                    "outcome is unknown"
                )
            self._pending = None
            self._active = False
            self._last_outcome = "UNKNOWN" if interrupted else "STOPPED"
            self._condition.notify_all()

    def observe_agent(
        self, key_id: str, session_id: int, agent_instance_id: str,
        buttons_mask: int, safety_quarantined: bool = False,
    ) -> None:
        if key_id != self._agent_key_id:
            return
        if isinstance(session_id, bool) or not isinstance(session_id, int) or session_id <= 0:
            raise ValueError("remote input agent session is invalid")
        try:
            normalized_instance = str(uuid.UUID(agent_instance_id))
        except (ValueError, AttributeError, TypeError) as exc:
            raise ValueError("remote input agent instance is invalid") from exc
        if type(buttons_mask) is not int or not 0 <= buttons_mask <= 0x1F:
            raise ValueError("remote input agent button state is invalid")
        if type(safety_quarantined) is not bool:
            raise ValueError("remote input agent quarantine state is invalid")
        with self._condition:
            previous_buttons = self._confirmed_buttons
            identity_changed = (
                self._last_agent_instance is not None and
                (self._last_agent_instance != normalized_instance or
                 self._last_session != session_id)
            )
            if identity_changed and self._pending is not None:
                self._pending.error = TransportError(
                    "remote input target identity changed; outcome is unknown"
                )
                self._pending = None
                self._last_outcome = "UNKNOWN"
                self._condition.notify_all()
            if identity_changed and (
                previous_buttons != 0 or buttons_mask != previous_buttons
            ):
                self._safety_fault = True
            self._last_agent_seen = self._monotonic()
            self._last_session = session_id
            self._last_agent_instance = normalized_instance
            self._state_observed = True
            if safety_quarantined:
                self._safety_fault = True
            if buttons_mask != self._confirmed_buttons:
                expected_pending_buttons = (
                    int(self._pending.command["buttons"])
                    if self._pending is not None else None
                )
                self._confirmed_buttons = buttons_mask
                if buttons_mask != 0 and buttons_mask != expected_pending_buttons:
                    self._safety_fault = True
            self._condition.notify_all()

    def wait_for_agent(self, timeout: float) -> bool:
        if not math.isfinite(timeout) or timeout <= 0:
            raise ValueError("remote input startup timeout must be positive")
        deadline = self._monotonic() + timeout
        with self._condition:
            while self._active and not (
                self._state_observed and self._agent_is_fresh_locked()
            ):
                remaining = deadline - self._monotonic()
                if remaining <= 0:
                    return False
                self._condition.wait(remaining)
            return self._active and self._state_observed and self._agent_is_fresh_locked()

    def next_command(self, key_id: str) -> dict[str, Any] | None:
        if key_id != self._agent_key_id:
            return None
        with self._condition:
            if not self._active or self._pending is None:
                return None
            if self._wall_time_ms() > int(self._pending.command["expires_at_ms"]):
                self._pending.error = TransportTimeoutError(
                    "remote input command expired before target acknowledgement"
                )
                self._pending = None
                self._last_outcome = "UNKNOWN"
                self._condition.notify_all()
                return None
            return dict(self._pending.command)

    @staticmethod
    def _validated_result(value: Any) -> dict[str, Any]:
        if not isinstance(value, dict) or set(value) != {
            "schema", "command_id", "epoch", "sequence", "agent_instance_id",
            "session_id", "status", "error_code", "executed_at_ms", "buttons_mask",
        }:
            raise ValueError("remote input result has an invalid shape")
        if value["schema"] != RESULT_SCHEMA:
            raise ValueError("remote input result schema is invalid")
        try:
            uuid.UUID(str(value["command_id"]))
            uuid.UUID(str(value["epoch"]))
            uuid.UUID(str(value["agent_instance_id"]))
        except (ValueError, AttributeError) as exc:
            raise ValueError("remote input result identity is invalid") from exc
        if type(value["sequence"]) is not int or not 1 <= value["sequence"] <= 2**63 - 1:
            raise ValueError("remote input result sequence is invalid")
        if type(value["session_id"]) is not int or not 1 <= value["session_id"] <= 2**32 - 1:
            raise ValueError("remote input result session is invalid")
        if value["status"] not in RESULT_STATUSES:
            raise ValueError("remote input result status is invalid")
        if (value["error_code"] is not None and
                (not isinstance(value["error_code"], str) or
                 not 1 <= len(value["error_code"]) <= 64)):
            raise ValueError("remote input result error code is invalid")
        if (type(value["executed_at_ms"]) is not int or
                not 0 <= value["executed_at_ms"] <= 2**63 - 1):
            raise ValueError("remote input result timestamp is invalid")
        if type(value["buttons_mask"]) is not int or not 0 <= value["buttons_mask"] <= 0x1F:
            raise ValueError("remote input result button mask is invalid")
        if value["status"] == "EXECUTED" and value["error_code"] is not None:
            raise ValueError("executed remote input result cannot contain an error")
        if value["status"] != "EXECUTED" and value["error_code"] is None:
            raise ValueError("failed remote input result must contain an error")
        return dict(value)

    def accept_result(self, key_id: str, value: Any) -> bool:
        if key_id != self._agent_key_id:
            return False
        result = self._validated_result(value)
        with self._condition:
            pending = self._pending
            if pending is None or any((
                result["command_id"] != pending.command["command_id"],
                result["epoch"] != pending.command["epoch"],
                result["sequence"] != pending.command["sequence"],
                result["agent_instance_id"] != pending.command["agent_instance_id"],
                result["session_id"] != pending.command["session_id"],
            )):
                self._orphan_result_count += 1
                return False
            if (result["status"] == "EXECUTED" and
                    result["buttons_mask"] != pending.command["buttons"]):
                raise ValueError("executed remote input result has an unexpected button mask")
            executed_at = int(result["executed_at_ms"])
            if (executed_at < int(pending.command["issued_at_ms"]) - 5_000 or
                    executed_at > self._wall_time_ms() + 5_000):
                raise ValueError("remote input result timestamp is inconsistent")
            pending.result = result
            self._pending = None
            self._last_outcome = str(result["status"])
            if result["status"] == "EXECUTED":
                self._confirmed_buttons = int(result["buttons_mask"])
                if pending.command["kind"] == "release":
                    self._safety_fault = False
            self._condition.notify_all()
            return True

    def next_lease(self, key_id: str) -> dict[str, Any] | None:
        if key_id != self._agent_key_id:
            return None
        with self._condition:
            if (not self._active or self._pending is not None or self._safety_fault or
                    self._confirmed_buttons == 0 or not self._agent_is_fresh_locked() or
                    self._epoch is None or self._last_agent_instance is None or
                    self._last_session is None):
                return None
            lease: dict[str, Any] = {
                "schema": LEASE_SCHEMA,
                "epoch": self._epoch,
                "agent_instance_id": self._last_agent_instance,
                "session_id": self._last_session,
                "buttons_mask": self._confirmed_buttons,
                "issued_at_ms": self._wall_time_ms(),
                "valid_for_ms": self._lease_duration_ms,
            }
            lease["signature"] = sign_lease(self._secret, lease)
            return lease

    def accept_safety_event(self, key_id: str, value: Any) -> bool:
        if key_id != self._agent_key_id:
            return False
        if not isinstance(value, dict) or set(value) != {
            "schema", "event_id", "epoch", "agent_instance_id", "session_id",
            "reason", "released_at_ms", "previous_buttons_mask",
        }:
            raise ValueError("remote input safety event has an invalid shape")
        if value["schema"] != SAFETY_EVENT_SCHEMA:
            raise ValueError("remote input safety event schema is invalid")
        try:
            event_id = str(uuid.UUID(str(value["event_id"])))
            epoch = str(uuid.UUID(str(value["epoch"])))
            instance = str(uuid.UUID(str(value["agent_instance_id"])))
        except (ValueError, AttributeError, TypeError) as exc:
            raise ValueError("remote input safety event identity is invalid") from exc
        if value["event_id"] != event_id or value["epoch"] != epoch or value["agent_instance_id"] != instance:
            raise ValueError("remote input safety event identity is not canonical")
        if type(value["session_id"]) is not int or value["session_id"] <= 0:
            raise ValueError("remote input safety event session is invalid")
        if value["reason"] != "LEASE_EXPIRED":
            raise ValueError("remote input safety event reason is invalid")
        if (type(value["released_at_ms"]) is not int or value["released_at_ms"] < 0 or
                type(value["previous_buttons_mask"]) is not int or
                not 1 <= value["previous_buttons_mask"] <= 0x1F):
            raise ValueError("remote input safety event payload is invalid")
        with self._condition:
            if event_id == self._last_safety_event_id:
                return True
            if (instance != self._last_agent_instance or
                    value["session_id"] != self._last_session or epoch != self._epoch):
                return False
            self._last_safety_event_id = event_id
            self._confirmed_buttons = 0
            self._safety_fault = True
            if (self._pending is not None and
                    self._pending.command["kind"] != "release"):
                self._pending.error = TransportError(
                    "target safety lease expired; outcome is unknown"
                )
                self._pending = None
                self._last_outcome = "UNKNOWN"
            self._condition.notify_all()
            return True

    def has_safety_fault(self) -> bool:
        with self._condition:
            return self._safety_fault

    def _agent_is_fresh_locked(self) -> bool:
        return (self._last_agent_seen is not None and
                self._monotonic() - self._last_agent_seen <= self._agent_max_age)

    def execute(self, kind: str, **values: int) -> dict[str, Any]:
        if kind not in COMMAND_KINDS:
            raise ValueError("remote input command kind is invalid")
        for name in ("dx", "dy", "buttons", "wheel"):
            value = values.get(name, 0)
            if type(value) is not int:
                raise ValueError(f"remote input {name} must be an integer")
        fields = {
            "dx": values.get("dx", 0),
            "dy": values.get("dy", 0),
            "buttons": values.get("buttons", 0),
            "wheel": values.get("wheel", 0),
        }
        if not -32768 <= fields["dx"] <= 32767 or not -32768 <= fields["dy"] <= 32767:
            raise ValueError("movement outside int16 bounds")
        if not 0 <= fields["buttons"] <= 0x1F:
            raise ValueError("button mask outside five-button range")
        if not -127 <= fields["wheel"] <= 127:
            raise ValueError("wheel outside int8 bounds")
        shape_is_valid = (
            kind == "move" and fields["wheel"] == 0 or
            kind == "buttons" and fields["dx"] == 0 and fields["dy"] == 0 and
            fields["wheel"] == 0 or
            kind == "scroll" and fields["dx"] == 0 and fields["dy"] == 0 or
            kind == "release" and fields == {
                "dx": 0, "dy": 0, "buttons": 0, "wheel": 0,
            }
        )
        if not shape_is_valid:
            raise ValueError("remote input command fields do not match its kind")
        with self._condition:
            if not self._active or self._epoch is None:
                raise TransportError("remote input transport is stopped")
            if not self._agent_is_fresh_locked():
                raise TransportError("remote input target agent is unavailable")
            if self._last_agent_instance is None or self._last_session is None:
                raise TransportError("remote input target identity is unavailable")
            if self._pending is not None:
                raise TransportError("remote input command lane is busy")
            self._sequence += 1
            issued_at = self._wall_time_ms()
            command: dict[str, Any] = {
                "schema": COMMAND_SCHEMA,
                "command_id": str(uuid.uuid4()),
                "epoch": self._epoch,
                "sequence": self._sequence,
                "kind": kind,
                "agent_instance_id": self._last_agent_instance,
                "session_id": self._last_session,
                "issued_at_ms": issued_at,
                "expires_at_ms": issued_at + self._command_ttl_ms,
                "ttl_ms": self._command_ttl_ms,
                **fields,
            }
            command["signature"] = sign_command(self._secret, command)
            pending = _PendingCommand(command)
            self._pending = pending
            deadline = self._monotonic() + self._command_timeout
            self._condition.notify_all()
            while pending.result is None and pending.error is None:
                remaining = deadline - self._monotonic()
                if remaining <= 0:
                    if self._pending is pending:
                        self._pending = None
                    self._last_outcome = "UNKNOWN"
                    raise TransportTimeoutError(
                        "remote input acknowledgement timed out; outcome is unknown"
                    )
                self._condition.wait(remaining)
            if pending.error is not None:
                raise pending.error
            assert pending.result is not None
            if pending.result["status"] != "EXECUTED":
                code = pending.result["error_code"] or pending.result["status"]
                raise TransportError(f"remote input command was not executed: {code}")
            return dict(pending.result)

    def cancel_pending(self) -> bool:
        """Preempt a caller waiting for an acknowledgement without stopping the lane."""
        with self._condition:
            if self._pending is None:
                return False
            self._pending.error = TransportError(
                "remote input command cancelled; outcome is unknown"
            )
            self._pending = None
            self._last_outcome = "UNKNOWN"
            self._condition.notify_all()
            return True

    def status(self) -> dict[str, str]:
        with self._condition:
            return {
                "prepared": str(self._active),
                "connected": str(self._active and self._agent_is_fresh_locked()),
                "session": "" if self._last_session is None else str(self._last_session),
                "agent_instance": self._last_agent_instance or "",
                "pending": str(self._pending is not None),
                "last_outcome": self._last_outcome,
                "orphan_result_count": str(self._orphan_result_count),
                "confirmed_buttons": str(self._confirmed_buttons),
                "safety_fault": str(self._safety_fault),
                "state_observed": str(self._state_observed),
            }

    def is_active(self) -> bool:
        with self._condition:
            return self._active


class RemoteInputTransport(HidTransport):
    """Synchronous controller adapter backed by the target polling broker."""

    def __init__(self, broker: RemoteInputBroker):
        self._broker = broker
        self._buttons = 0
        self._uncertain = False

    def start(self) -> None:
        self._broker.start()
        self._buttons = 0
        self._uncertain = False

    def stop(self) -> None:
        self._broker.stop()
        self._buttons = 0
        self._uncertain = False

    def cancel_pending(self) -> None:
        if self._broker.cancel_pending():
            self._uncertain = True

    def _execute(self, kind: str, **values: int) -> dict[str, Any]:
        try:
            result = self._broker.execute(kind, **values)
        except BaseException:
            self._uncertain = True
            raise
        self._uncertain = False
        return result

    def _require_known_state(self) -> None:
        if self._broker.has_safety_fault():
            self._uncertain = True
        if self._uncertain:
            raise TransportError(
                "remote input outcome is uncertain; an explicit release is required"
            )

    def move(self, dx: int, dy: int) -> None:
        if not -32768 <= dx <= 32767 or not -32768 <= dy <= 32767:
            raise ValueError("movement outside int16 bounds")
        self._require_known_state()
        self._execute("move", dx=dx, dy=dy, buttons=self._buttons)

    def buttons(self, mask: int) -> None:
        if not 0 <= mask <= 0x1F:
            raise ValueError("button mask outside five-button range")
        self._require_known_state()
        self._execute("buttons", buttons=mask)
        self._buttons = mask

    def scroll(self, delta: int) -> None:
        if not -127 <= delta <= 127:
            raise ValueError("wheel outside int8 bounds")
        self._require_known_state()
        self._execute("scroll", wheel=delta, buttons=self._buttons)

    def release_all(self) -> None:
        if self._broker.is_active() and (
            self._buttons != 0 or self._uncertain or self._broker.has_safety_fault()
        ):
            self._execute("release", buttons=0)
            self._buttons = 0

    def advertise(self) -> None:
        """Compatibility no-op: LAN input has no discovery phase."""

    def status(self) -> dict[str, str]:
        return self._broker.status()
