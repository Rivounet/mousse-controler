import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { buildRequest, initialValues, scenarios, simulateScenario, validateScenario } from "../src/simulation.js";

test("every advertised scenario executes with six-byte reports and released buttons", () => {
  for (const scenario of scenarios) {
    const result = simulateScenario(scenario.id, initialValues(scenario.id));
    assert.equal(result.terminal, scenario.terminal);
    assert.ok(result.reports.length >= 1);
    assert.ok(result.reports.every((report) => report.raw.length === 6));
    assert.equal(result.buttons, 0);
  }
});

test("press/release preserves HID order and final release", () => {
  const result = simulateScenario("press_release", { button: "right" });
  assert.deepEqual(result.reports.map((item) => item.raw[0]), [2, 0]);
  assert.deepEqual(result.contracts, ["sequence", "press", "release"]);
});

test("large scroll is split into signed HID wheel reports", () => {
  const result = simulateScenario("scroll", { delta: -300, axis: "vertical" });
  assert.deepEqual(result.reports.map((item) => item.raw[5]), [129, 129, 210]);
});

test("emergency stop uses the command contract rather than action_submit", () => {
  assert.deepEqual(buildRequest("emergency_stop", {}, "stop-id"), { command: "stop", command_id: "stop-id", arguments: {} });
});

test("out-of-contract values fail closed", () => {
  assert.throws(() => validateScenario("scroll", { delta: 1, axis: "horizontal" }), /axe horizontal/);
  assert.throws(() => validateScenario("press_release", { button: "unknown" }), /bouton hors contrat/);
});

test("simulated contracts exist in the generated API catalog", async () => {
  const catalog = JSON.parse(await readFile(new URL("../public/api-catalog.json", import.meta.url), "utf8"));
  const actions = new Set(catalog.action_types.map((item) => item.name));
  for (const name of ["move_relative_confirmed", "sequence", "move_relative", "scroll", "press", "release"]) assert.ok(actions.has(name), name);
  assert.ok(catalog.commands.some((item) => item.name === "stop"));
});
