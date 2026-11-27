import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { buildRequest, initialValues, scenarios } from "../src/simulation.js";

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
