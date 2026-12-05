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

const limits = {
  dx: [-32768, 32767], dy: [-32768, 32767], tolerance_px: [0, 64],
  timeout_seconds: [0.1, 30], max_step: [1, 32767], max_iterations: [1, 256],
  max_total_movement: [1, 262144], delta: [-63500, 63500], scroll_delta: [-127, 127],
};

export function validateScenario(scenario, rawValues) {
  const values = numeric(rawValues);
  const fieldErrors = {};
  for (const [key, type] of scenarioFields[scenario]) {
    if (type !== "number") continue;
    const value = values[key];
    if (typeof value !== "number" || !Number.isFinite(value)) fieldErrors[key] = "Saisissez un nombre.";
    else if (limits[key] && (value < limits[key][0] || value > limits[key][1])) fieldErrors[key] = `Valeur attendue entre ${limits[key][0]} et ${limits[key][1]}.`;
  }
  const issues = Object.entries(fieldErrors).map(([field, message]) => ({ field, message, kind: "invalid" }));
  if (scenario === "move_relative_confirmed" && !issues.length) {
    const distance = Math.hypot(values.dx, values.dy);
    const usefulDistance = Math.max(0, distance - values.tolerance_px);
    const minimumIterations = Math.ceil(usefulDistance / values.max_step);
    if (values.max_total_movement < usefulDistance) issues.push({
      field: "max_total_movement", kind: "incompatible",
      message: `Capacité insuffisante : le déplacement demande au moins ${Math.ceil(usefulDistance)} px, mais la limite est ${values.max_total_movement} px.`,
    });
    if (values.max_iterations < minimumIterations) issues.push({
      field: "max_iterations", kind: "incompatible",
      message: `Corrections insuffisantes : au moins ${minimumIterations} itération(s) sont nécessaires avec un pas de ${values.max_step} px.`,
    });
  }
  return { valid: issues.length === 0, issues, fieldErrors };
}

export function recommendedMoveLimits(rawValues) {
  const values = numeric(rawValues);
  const distance = Math.max(0, Math.hypot(Number(values.dx) || 0, Number(values.dy) || 0) - (Number(values.tolerance_px) || 0));
  const step = Math.max(1, Number(values.max_step) || 16);
  return {
    max_total_movement: Math.min(262144, Math.max(64, Math.ceil(distance + step * 2))),
    max_iterations: Math.min(256, Math.max(16, Math.ceil(distance / step) + 4)),
  };
}

export function friendlySimulationError(error, action = {}) {
  const code = action.error_code || action.error?.code;
  const source = `${code || ""} ${error || action.error || ""}`;
  const messages = [
    [/POSITION_MOVEMENT_LIMIT|cumulative movement limit/i, "La limite de déplacement total a été atteinte avant la position demandée."],
    [/POSITION_ITERATION_LIMIT|iteration limit/i, "Le nombre maximal de corrections a été atteint avant la position demandée."],
    [/POSITION_DEADLINE|deadline exceeded/i, "Le délai maximal a été atteint avant la confirmation du déplacement."],
    [/POSITION_FEEDBACK/i, "Le retour de position simulé n’a pas permis de confirmer le déplacement."],
    [/invalid positioning limits/i, "Les limites de sécurité du déplacement sont invalides."],
  ];
  const match = messages.find(([pattern]) => pattern.test(source));
  return { message: match?.[1] ?? error ?? "Le scénario simulé a échoué.", code: code || null };
}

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
