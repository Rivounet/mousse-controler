import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { buildRequest, friendlySimulationError, initialValues, recommendedMoveLimits, scenarios, validateScenario } from "../src/simulation.js";
import { buildMirrorCoverage, buildPointerPath } from "../src/mirror.js";

test("every request has the complete gateway envelope", () => {
  for (const scenario of scenarios) {
    const request = buildRequest(scenario.id, initialValues(scenario.id), { commandId: `test-${scenario.id}`, issuedAtMs: 123456 });
    assert.equal(request.command_id, `test-${scenario.id}`);
    assert.equal(request.issued_at_ms, 123456);
    assert.equal(request.ttl_ms, 5000);
    assert.equal(typeof request.arguments, "object");
  }
});

test("press/release and sequence use real nested action contracts", () => {
  const pressRelease = buildRequest("press_release", { button: "right" }, { commandId: "buttons", issuedAtMs: 1 });
  assert.deepEqual(pressRelease.arguments.action.actions.map((item) => item.kind), ["press", "release"]);
  const sequence = buildRequest("sequence", { dx: 8, dy: 4, scroll_delta: -2, button: "left" }, { commandId: "sequence", issuedAtMs: 1 });
  assert.deepEqual(sequence.arguments.action.actions.map((item) => item.kind), ["move_relative", "scroll", "press", "release"]);
});

test("emergency stop uses the command contract rather than action_submit", () => {
  assert.deepEqual(buildRequest("emergency_stop", {}, { commandId: "stop-id", issuedAtMs: 42 }), { command: "stop", command_id: "stop-id", issued_at_ms: 42, ttl_ms: 5000, arguments: {} });
});

test("simulated contracts exist in the generated API catalog", async () => {
  const catalog = JSON.parse(await readFile(new URL("../public/api-catalog.json", import.meta.url), "utf8"));
  const actions = new Set(catalog.action_types.map((item) => item.name));
  for (const name of ["move_relative_confirmed", "sequence", "move_relative", "scroll", "press", "release"]) assert.ok(actions.has(name), name);
  assert.ok(catalog.commands.some((item) => item.name === "stop"));
});

test("confirmed movement detects incompatible safety limits before execution", () => {
  const result = validateScenario("move_relative_confirmed", { dx: -100, dy: 0, tolerance_px: 0, timeout_seconds: 3, max_step: 16, max_iterations: 16, max_total_movement: 64 });
  assert.equal(result.valid, false);
  assert.equal(result.issues[0].field, "max_total_movement");
  assert.match(result.issues[0].message, /100 px/);
});

test("confirmed movement recommends coherent limits", () => {
  const limits = recommendedMoveLimits({ dx: 300, dy: -200, tolerance_px: 0, max_step: 64 });
  assert.ok(limits.max_total_movement >= Math.hypot(300, 200));
  assert.ok(limits.max_iterations >= Math.ceil(Math.hypot(300, 200) / 64));
  assert.equal(validateScenario("move_relative_confirmed", { dx: 300, dy: -200, tolerance_px: 0, timeout_seconds: 3, max_step: 64, ...limits }).valid, true);
});

test("backend movement errors are explained in French", () => {
  const result = friendlySimulationError("positioning cumulative movement limit exceeded", { error_code: "POSITION_MOVEMENT_LIMIT" });
  assert.match(result.message, /limite de déplacement total/);
  assert.equal(result.code, "POSITION_MOVEMENT_LIMIT");
});

test("production mirror accounts for every catalog resource", async () => {
  const catalog = JSON.parse(await readFile(new URL("../public/api-catalog.json", import.meta.url), "utf8"));
  const coverage = buildMirrorCoverage(catalog);
  assert.equal(coverage.counts.total, catalog.commands.length + catalog.action_types.length + catalog.websocket_events.length);
  assert.equal(coverage.counts.total, 47);
  assert.ok(coverage.counts.mirrored > 0);
  assert.ok(coverage.rows.some((row) => row.name === "capture_status" && row.support === "unavailable"));
});

test("virtual pointer follows observed HID reports", () => {
  const path = buildPointerPath([
    { source_event: "move", raw: [0, 0xF0, 0xFF, 0x08, 0x00, 0] },
    { source_event: "buttons", raw: [1, 0, 0, 0, 0, 0] },
    { source_event: "move", raw: [1, 0x04, 0x00, 0xFC, 0xFF, 0] },
  ]);
  assert.deepEqual(path, [{ x: 0, y: 0 }, { x: -16, y: 8 }, { x: -12, y: 4 }]);
});
