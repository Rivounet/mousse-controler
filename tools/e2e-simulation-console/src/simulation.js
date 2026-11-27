export const scenarios = [
  ["move_relative_confirmed", "Déplacement relatif avec confirmation"],
  ["press_release", "Appui puis relâchement d’un bouton"],
  ["scroll", "Défilement sur l’axe vertical"],
  ["sequence", "Séquence multi-commandes ordonnée"],
  ["emergency_stop", "Commande stop et remise à zéro"],
].map(([id, detail]) => ({ id, label: id === "press_release" ? "press / release" : id, detail }));

export const scenarioFields = {
  move_relative_confirmed: [["dx","number",-10,"−32768 ≤ dx ≤ 32767"],["dy","number",0,"−32768 ≤ dy ≤ 32767"],["tolerance_px","number",0,"0 ≤ tolérance ≤ 64"],["timeout_seconds","number",3,"0,1 ≤ délai ≤ 30"],["max_step","number",16,"1 ≤ pas ≤ 32767"],["max_iterations","number",16,"1 ≤ itérations ≤ 256"],["max_total_movement","number",64,"1 ≤ mouvement ≤ 262144"]],
  press_release: [["button","select","left","left, right, middle, back ou forward"]],
  scroll: [["delta","number",-3,"−63500 ≤ delta ≤ 63500"],["axis","select","vertical","vertical uniquement pour le descripteur actuel"]],
  sequence: [["dx","number",8,"−32768 ≤ dx ≤ 32767"],["dy","number",4,"−32768 ≤ dy ≤ 32767"],["scroll_delta","number",-2,"−127 ≤ delta ≤ 127"],["button","select","left","bouton pressé puis relâché"]],
  emergency_stop: [],
};

export const initialValues = (scenario) => Object.fromEntries(scenarioFields[scenario].map(([name,,value]) => [name,value]));
const numeric = (values) => Object.fromEntries(Object.entries(values).map(([key,value]) => [key,typeof value === "string" && value.trim() !== "" && Number.isFinite(Number(value)) ? Number(value) : value]));

export function buildRequest(scenario, rawValues, options = {}) {
  const values = numeric(rawValues);
  const commandId = options.commandId ?? crypto.randomUUID();
  const issuedAtMs = options.issuedAtMs ?? Date.now();
  const envelope = (command, parameters) => ({ command, command_id: commandId, issued_at_ms: issuedAtMs, ttl_ms: 5000, arguments: parameters });
  const submit = (action) => envelope("action_submit", { action_id: `${commandId}-action`, action });
  if (scenario === "move_relative_confirmed") return submit({ kind: scenario, ...values });
  if (scenario === "press_release") return submit({ kind: "sequence", actions: [{ kind: "press", button: values.button }, { kind: "release", button: values.button }] });
  if (scenario === "scroll") return submit({ kind: "scroll", delta: values.delta, axis: values.axis });
  if (scenario === "sequence") return submit({ kind: "sequence", actions: [
    { kind: "move_relative", dx: values.dx, dy: values.dy },
    { kind: "scroll", delta: values.scroll_delta, axis: "vertical" },
    { kind: "press", button: values.button }, { kind: "release", button: values.button },
  ] });
  return envelope("stop", {});
}
